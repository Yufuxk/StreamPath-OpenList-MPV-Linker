use std::{
    fs,
    io::{self, BufRead, IsTerminal, Read, Write},
    time::Duration,
};

use base64::{Engine, engine::general_purpose::STANDARD};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    config_tx::durable_move,
    credentials::credential,
    protocol::{Error, Response, Result, request_id},
    source,
    store::{Root, create_file, read_bounded, revision},
};

const MAX_BLOB: usize = 2560;
const JOURNAL: &str = "credential-recovery.json";
pub const TMDB_SCOPE: &str = "@tmdb";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    version: u8,
    source_id: String,
    root_id: String,
    request_id: String,
    commit_id: String,
    before: Option<String>,
    after: String,
}

pub fn status(root: &Root, id: &str) -> Result<Response> {
    let target = source_target(root, id)?;
    Ok(Response::item(
        json!({"sourceId":id,"exists":credential(&target)?.is_some(),"store":"windowsCredential"}),
    ))
}

pub fn set(
    root: &Root,
    timeout: Duration,
    id: &str,
    request: &str,
    interactive: bool,
) -> Result<Response> {
    writable_target(root, id)?;
    let mut input = read_password(interactive)?;
    let result = edit(root, timeout, id, request, &input);
    #[cfg(windows)]
    let result = crate::gui_bridge::forward(result, root, request, timeout, || {
        Ok(crate::gui_bridge::Action::SetSecret {
            scope: id.to_owned(),
            protected: seal(&input)?,
        })
    });
    input.fill(0);
    result
}

#[cfg(windows)]
pub fn apply_protected(
    root: &Root,
    timeout: Duration,
    scope: &str,
    request: &str,
    protected: &str,
) -> Result<Response> {
    if protected.len() > 4096 {
        return Err(Error::invalid(
            "secret",
            "The protected credential is too large.",
        ));
    }
    let mut secret = unseal(protected)?;
    let result = edit(root, timeout, scope, request, &secret);
    secret.fill(0);
    result
}

pub(crate) fn edit(
    root: &Root,
    timeout: Duration,
    id: &str,
    request: &str,
    secret: &[u8],
) -> Result<Response> {
    validate_input(secret)?;
    let password = std::str::from_utf8(secret)
        .map_err(|_| Error::invalid("secret", "The input must be UTF-8."))?;
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let target = writable_target(root, id)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let before = credential(&target)?;
    let bytes = if id == TMDB_SCOPE {
        let token = password.trim();
        if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(Error::invalid(
                "secret",
                "Supply a TMDB API read access token.",
            ));
        }
        token.as_bytes().to_vec()
    } else {
        let mut profile: Value = before
            .as_deref()
            .map(serde_json::from_slice)
            .transpose()
            .map_err(|_| Error::integrity("The existing WebDAV credential is invalid."))?
            .unwrap_or_else(
                || json!({"openListPassword":"","openListToken":"","openListUserToken":""}),
            );
        let fields = profile
            .as_object_mut()
            .ok_or_else(|| Error::integrity("The existing WebDAV credential is invalid."))?;
        fields.insert("webDavPassword".to_owned(), json!(password));
        serde_json::to_vec(&profile)
            .map_err(|_| Error::integrity("Could not encode the credential."))?
    };
    if bytes.len() > MAX_BLOB {
        return Err(Error::invalid(
            "secret",
            "The credential exceeds the Windows storage limit.",
        ));
    }
    let input_hash = format!(
        "{:x}",
        Sha256::digest(
            json!({"kind":"secret.set","sourceId":id})
                .to_string()
                .as_bytes()
        )
    );
    let recorded: Option<(i64, String, String, String)> = tx
        .query_row(
            "SELECT revision,commit_id,input_hash,result_json FROM cli_commits WHERE request_id=?",
            [request],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()?;
    if let Some((head, commit, original, result)) = recorded {
        if input_hash != original || before.as_ref() != Some(&bytes) {
            return Err(Error::new(
                "IDEMPOTENCY_CONFLICT",
                4,
                "The receipt belongs to another change or the credential has since changed.",
            ));
        }
        let data = serde_json::from_str(&result)
            .map_err(|_| Error::integrity("The credential receipt is invalid."))?;
        return Ok(response(head, commit, data));
    }
    let next = revision(&tx)?
        .and_then(|head| head.checked_add(1))
        .ok_or_else(|| Error::integrity("The catalog has no available revision."))?;
    let commit = request_id(None)?;
    let marker = root.marker()?;
    let intent = Intent {
        version: 1,
        source_id: id.to_owned(),
        root_id: marker["rootId"].as_str().unwrap().to_owned(),
        request_id: request.to_owned(),
        commit_id: commit.clone(),
        before: before.as_deref().map(seal).transpose()?,
        after: seal(&bytes)?,
    };
    let journal = root.control().join(JOURNAL);
    let temp = root.control().join(format!("credential-{commit}.tmp"));
    let protected = serde_json::to_vec(&intent)
        .map_err(|_| Error::integrity("Could not encode the credential recovery intent."))?;
    create_file(&temp, &protected)?;
    durable_move(&temp, &journal)?;
    write(&target, Some(&bytes))?;
    let data = json!({"sourceId":id,"exists":true,"store":"windowsCredential"});
    tx.execute("UPDATE cli_state SET revision=? WHERE id=1", [next])?;
    tx.execute(
        "INSERT INTO cli_commits (revision,commit_id,request_id,input_hash,actor,kind,before_json,after_json,result_json)
         VALUES (?,?,?,?,'cli','secret.set',?,?,?)",
        params![next,commit,request,input_hash,json!({"exists":before.is_some()}).to_string(),data.to_string(),data.to_string()],
    )?;
    tx.commit()?;
    let mut result = response(next, commit, data);
    if fs::remove_file(journal).is_err() {
        result
            .warnings
            .push("The credential was saved. Use recover run to clear the recovery journal.");
    }
    Ok(result)
}

pub fn recover(root: &Root, timeout: Duration, run: bool) -> Result<Response> {
    let (_lock, db) = if run {
        let (lock, db) = root.locked_catalog(timeout, true)?;
        (Some(lock), db)
    } else {
        (None, root.catalog(timeout)?)
    };
    let journal = root.control().join(JOURNAL);
    let intent: Intent = serde_json::from_slice(&read_bounded(&journal, 64 * 1024)?)
        .map_err(|_| Error::integrity("The credential recovery journal is invalid."))?;
    if intent.version != 1 || root.marker()?["rootId"] != intent.root_id {
        return Err(Error::integrity(
            "The credential recovery journal belongs to another root.",
        ));
    }
    let config = root.config_path();
    let parsed: Value = serde_json::from_slice(&read_bounded(&config, crate::store::CONFIG_LIMIT)?)
        .map_err(|_| {
            Error::integrity("The configuration could not be validated for credential recovery.")
        })?;
    let target = target(&parsed, &intent.source_id)?;
    let before = intent.before.as_deref().map(unseal).transpose()?;
    let after = Some(unseal(&intent.after)?);
    let state = credential(&target)?;
    if state != before && state != after {
        return Err(Error::new(
            "RECOVERY_REQUIRED",
            9,
            "The credential changed outside the interrupted operation.",
        ));
    }
    let commit: Option<String> = db
        .query_row(
            "SELECT commit_id FROM cli_commits WHERE request_id=? AND kind='secret.set'",
            [&intent.request_id],
            |row| row.get(0),
        )
        .optional()?;
    let (wanted, action) = match commit {
        Some(commit) if commit == intent.commit_id => (after, "commit"),
        None => (before, "rollback"),
        Some(_) => {
            return Err(Error::integrity(
                "The credential recovery receipt does not match.",
            ));
        }
    };
    if run {
        if state != wanted {
            write(&target, wanted.as_deref())?;
        }
        fs::remove_file(journal)?;
    }
    Ok(Response::item(
        json!({"state":if run {"clean"}else{"recovery_required"},"action":action,"requestId":intent.request_id}),
    ))
}

fn target(config: &Value, id: &str) -> Result<String> {
    if id == TMDB_SCOPE {
        return Ok("StreamPath/tmdb".to_owned());
    }
    let source = source::find(config, id)?;
    if source["kind"] != "webdav"
        || id.len() > 128
        || id.is_empty()
        || !id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'))
    {
        return Err(Error::invalid(
            "source",
            "A stored WebDAV source is required.",
        ));
    }
    Ok(format!("StreamPath/server-profile/{id}"))
}

fn source_target(root: &Root, id: &str) -> Result<String> {
    target(&root.read_config()?, id)
}

pub(crate) fn writable_target(root: &Root, id: &str) -> Result<String> {
    let config = root.read_config()?;
    if config["credentialStorageMode"] != "windowsCredential" {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "Migrate portable plaintext credentials before using CLI credential writes.",
        ));
    }
    target(&config, id)
}

fn response(head: i64, id: String, data: Value) -> Response {
    Response {
        status: "committed",
        revision: Some(head),
        commit_id: Some(id),
        gui_sync: "offline",
        ..Response::item(data)
    }
}

fn read_password(interactive: bool) -> Result<Vec<u8>> {
    let mut input = Vec::new();
    if interactive {
        if !io::stdin().is_terminal() {
            return Err(Error::invalid(
                "interactive",
                "Interactive input requires a terminal.",
            ));
        }
        let _echo = disabled_echo()?;
        eprint!("Secret: ");
        io::stderr().flush()?;
        let read = io::stdin()
            .lock()
            .take(MAX_BLOB as u64 + 3)
            .read_until(b'\n', &mut input);
        eprintln!();
        read?;
    } else {
        io::stdin()
            .lock()
            .take(MAX_BLOB as u64 + 3)
            .read_to_end(&mut input)?;
    }
    if input.last() == Some(&b'\n') {
        input.pop();
    }
    if input.last() == Some(&b'\r') {
        input.pop();
    }
    if let Err(error) = validate_input(&input) {
        input.fill(0);
        return Err(error);
    }
    Ok(input)
}

fn validate_input(input: &[u8]) -> Result<()> {
    if input.len() > MAX_BLOB || input.iter().any(|byte| matches!(byte, 0 | b'\n' | b'\r')) {
        return Err(Error::invalid(
            "secret",
            "Provide one UTF-8 password within the Windows storage limit.",
        ));
    }
    Ok(())
}

#[cfg(windows)]
struct ConsoleEcho(windows_sys::Win32::Foundation::HANDLE, u32);
#[cfg(windows)]
impl Drop for ConsoleEcho {
    fn drop(&mut self) {
        unsafe {
            windows_sys::Win32::System::Console::SetConsoleMode(self.0, self.1);
        }
    }
}
#[cfg(windows)]
fn disabled_echo() -> Result<ConsoleEcho> {
    use windows_sys::Win32::System::Console::{
        ENABLE_ECHO_INPUT, GetConsoleMode, GetStdHandle, STD_INPUT_HANDLE, SetConsoleMode,
    };
    let mut previous = 0;
    let input = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
    if unsafe { GetConsoleMode(input, &mut previous) } == 0
        || unsafe { SetConsoleMode(input, previous & !ENABLE_ECHO_INPUT) } == 0
    {
        return Err(Error::invalid(
            "interactive",
            "Could not disable echo on this terminal.",
        ));
    }
    Ok(ConsoleEcho(input, previous))
}

pub(crate) fn seal(bytes: &[u8]) -> Result<String> {
    Ok(STANDARD.encode(crypt(bytes, false)?))
}
fn unseal(encoded: &str) -> Result<Vec<u8>> {
    let bytes = STANDARD
        .decode(encoded)
        .map_err(|_| Error::integrity("Invalid protected credential recovery data."))?;
    crypt(&bytes, true)
}

#[cfg(windows)]
fn crypt(bytes: &[u8], decrypt: bool) -> Result<Vec<u8>> {
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{
            CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData,
        },
    };
    let data = CRYPT_INTEGER_BLOB {
        cbData: bytes.len() as u32,
        pbData: bytes.as_ptr().cast_mut(),
    };
    let mut result = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: null_mut(),
    };
    let ok = unsafe {
        if decrypt {
            CryptUnprotectData(
                &data,
                null_mut(),
                null(),
                null(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut result,
            )
        } else {
            CryptProtectData(
                &data,
                null(),
                null(),
                null(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut result,
            )
        }
    };
    if ok == 0 {
        return Err(Error::new(
            "PERMISSION_DENIED",
            7,
            "Windows could not protect or recover this credential.",
        ));
    }
    let output = unsafe {
        let buffer = std::slice::from_raw_parts_mut(result.pbData, result.cbData as usize);
        let output = buffer.to_vec();
        if decrypt {
            buffer.fill(0);
        }
        LocalFree(result.pbData.cast());
        output
    };
    Ok(output)
}

#[cfg(windows)]
fn write(target: &str, blob: Option<&[u8]>) -> Result<()> {
    use windows_sys::Win32::{
        Foundation::{ERROR_NOT_FOUND, GetLastError},
        Security::Credentials::{
            CRED_PERSIST_LOCAL_MACHINE, CRED_TYPE_GENERIC, CREDENTIALW, CredDeleteW, CredWriteW,
        },
    };
    let mut name: Vec<u16> = target.encode_utf16().chain(std::iter::once(0)).collect();
    let mut account: Vec<u16> = "StreamPath"
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    let success = unsafe {
        match blob {
            Some(blob) => {
                let record = CREDENTIALW {
                    Type: CRED_TYPE_GENERIC,
                    TargetName: name.as_mut_ptr(),
                    UserName: account.as_mut_ptr(),
                    Persist: CRED_PERSIST_LOCAL_MACHINE,
                    CredentialBlob: blob.as_ptr().cast_mut(),
                    CredentialBlobSize: blob.len() as u32,
                    ..CREDENTIALW::default()
                };
                CredWriteW(&record, 0) != 0
            }
            None => {
                CredDeleteW(name.as_ptr(), CRED_TYPE_GENERIC, 0) != 0
                    || GetLastError() == ERROR_NOT_FOUND
            }
        }
    };
    if !success {
        return Err(Error::new(
            "PERMISSION_DENIED",
            7,
            "Windows Credential Manager could not update the credential.",
        ));
    }
    Ok(())
}

#[cfg(not(windows))]
fn disabled_echo() -> Result<()> {
    Err(Error::new(
        "UNSUPPORTED",
        2,
        "Windows console input is required.",
    ))
}
#[cfg(not(windows))]
fn crypt(_: &[u8], _: bool) -> Result<Vec<u8>> {
    Err(Error::new("UNSUPPORTED", 2, "Windows DPAPI is required."))
}
#[cfg(not(windows))]
fn write(_: &str, _: Option<&[u8]>) -> Result<()> {
    Err(Error::new(
        "UNSUPPORTED",
        2,
        "Windows Credential Manager is required.",
    ))
}
