use std::{
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    protocol::{Error, Response, Result, request_id},
    store::{CONFIG_LIMIT, Root, config_version, create_file, read_bounded, revision},
};

pub(crate) const JOURNAL_LIMIT: u64 = CONFIG_LIMIT * 9;

#[derive(Clone, Copy)]
pub enum Document {
    Main,
    MediaSources,
}

impl Document {
    fn path(self, root: &Root) -> PathBuf {
        match self {
            Self::Main => root.config_path(),
            Self::MediaSources => root.config_path().with_file_name("media_sources.json"),
        }
    }

    pub fn read(self, root: &Root) -> Result<Option<String>> {
        let path = self.path(root);
        if matches!(self, Self::MediaSources) && !path.try_exists()? {
            return Ok(None);
        }
        let bytes = read_bounded(&path, CONFIG_LIMIT)?;
        String::from_utf8(bytes)
            .map(Some)
            .map_err(|_| Error::integrity("The configuration is not UTF-8."))
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Swap {
    pub before: Option<String>,
    pub after: Option<String>,
}

pub struct Edit {
    pub before: Value,
    pub after: Value,
    pub result: Value,
}

pub struct Approval<'a> {
    pub id: &'a str,
    pub revision: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    version: u8,
    root_id: String,
    commit_id: String,
    request_id: String,
    input_hash: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    before: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    after: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    media_sources: Option<Swap>,
}

pub fn edit(
    root: &Root,
    timeout: Duration,
    request: &str,
    kind: &str,
    input: &Value,
    transform: impl FnOnce(&mut Value) -> Result<Edit>,
) -> Result<Response> {
    edit_with_plan(
        root,
        timeout,
        request,
        (Document::Main, kind),
        input,
        None,
        |_, config| transform(config),
    )
}

pub fn edit_with_plan(
    root: &Root,
    timeout: Duration,
    request: &str,
    (file, kind): (Document, &str),
    input: &Value,
    approval: Option<Approval<'_>>,
    transform: impl FnOnce(&Connection, &mut Value) -> Result<Edit>,
) -> Result<Response> {
    let input_hash = hash(&json!({"kind":kind,"input":input}).to_string());
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some((current, commit, recorded_hash, result)) = tx
        .query_row(
            "SELECT revision,commit_id,input_hash,result_json FROM cli_commits WHERE request_id=?",
            [request],
            |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            },
        )
        .optional()?
    {
        if recorded_hash != input_hash {
            return Err(Error::new(
                "IDEMPOTENCY_CONFLICT",
                4,
                "The request ID was used for another operation.",
            ));
        }
        return Ok(receipt(current, commit, parse(&result)?));
    }
    let head = revision(&tx)?.ok_or_else(|| Error::integrity("The root has no revision state."))?;
    if let Some(approval) = &approval {
        let stored: Option<(bool,Option<i64>)> = tx.query_row(
            "SELECT expires_at>unixepoch(),result_revision FROM cli_plans WHERE plan_id=? AND kind=?",
            params![approval.id,kind],|row|Ok((row.get(0)?,row.get(1)?)),
        ).optional()?;
        if let Some((_, Some(revision))) = stored {
            let (id, out): (String, String) = tx.query_row(
                "SELECT commit_id,result_json FROM cli_commits WHERE revision=?",
                [revision],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            return Ok(receipt(revision, id, parse(&out)?));
        }
        if stored != Some((true, None)) || approval.revision != head {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The plan expired or the root revision changed.",
            ));
        }
    }
    let before = file.read(root)?;
    let mut config = match file {
        Document::Main => {
            let config = parse(before.as_deref().expect("The main configuration exists"))?;
            if config_version(&config)? != 6 {
                return Err(Error::new(
                    "INCOMPATIBLE_SCHEMA",
                    8,
                    "This configuration schema is not writable.",
                ));
            }
            if config["credentialStorageMode"] != "windowsCredential" || has_legacy_secrets(&config)
            {
                return Err(Error::new(
                    "READ_ONLY",
                    7,
                    "Move the legacy plaintext credentials to Windows Credential Manager first.",
                ));
            }
            config
        }
        Document::MediaSources => crate::media_sources::decode_document(before.as_deref())?,
    };
    let change = transform(&tx, &mut config)?;
    let mut raw = serde_json::to_string_pretty(&config)
        .map_err(|_| Error::integrity("Could not encode the configuration."))?;
    raw.push('\n');
    if raw.len() as u64 > CONFIG_LIMIT {
        return Err(Error::invalid(
            "config",
            "The updated configuration exceeds the storage limit.",
        ));
    }
    let next = head
        .checked_add(1)
        .ok_or_else(|| Error::integrity("The catalog revision is exhausted."))?;
    let commit = request_id(None)?;
    let swap = Swap {
        before,
        after: Some(raw),
    };
    let (main, media) = match file {
        Document::Main => (Some(swap), None),
        Document::MediaSources => (None, Some(swap)),
    };
    let journal = prepare_swap(root, &commit, request, &input_hash, main, media)?;
    tx.execute("UPDATE cli_state SET revision=? WHERE id=1", [next])?;
    tx.execute(
        "INSERT INTO cli_commits
          (revision,commit_id,request_id,input_hash,actor,kind,before_json,after_json,result_json)
         VALUES (?,?,?,?,'cli',?,?,?,?)",
        params![
            next,
            commit,
            request,
            input_hash,
            kind,
            change.before.to_string(),
            change.after.to_string(),
            change.result.to_string()
        ],
    )?;
    if let Some(approval) = approval {
        tx.execute(
            "UPDATE cli_plans SET result_revision=? WHERE plan_id=?",
            params![next, approval.id],
        )?;
    }
    tx.commit()?;
    let mut response = receipt(next, commit, change.result);
    if fs::remove_file(journal).is_err() {
        response
            .warnings
            .push("The commit is saved. Use recover run to clear its recovery journal.");
    }
    Ok(response)
}

pub fn prepare_swap(
    root: &Root,
    commit: &str,
    request: &str,
    input_hash: &str,
    main: Option<Swap>,
    media_sources: Option<Swap>,
) -> Result<PathBuf> {
    let (before, after) = main
        .map(|swap| (swap.before, swap.after))
        .unwrap_or_default();
    let intent = Intent {
        version: if media_sources.is_some() { 2 } else { 1 },
        root_id: root_id(root)?,
        commit_id: commit.to_owned(),
        request_id: request.to_owned(),
        input_hash: input_hash.to_owned(),
        before,
        after,
        media_sources,
    };
    let journal = root.control().join("recovery.json");
    let temporary = root.control().join(format!("intent-{commit}.tmp"));
    let encoded = serde_json::to_vec(&intent)
        .map_err(|_| Error::integrity("Could not encode the recovery record."))?;
    if encoded.len() as u64 > JOURNAL_LIMIT {
        return Err(Error::invalid(
            "config",
            "The recovery record exceeds the storage limit.",
        ));
    }
    create_file(&temporary, &encoded)?;
    durable_move(&temporary, &journal)?;
    if let Some(main) = &intent.after {
        install_config(root, commit, Document::Main, Some(main))?;
    }
    if let Some(media) = &intent.media_sources {
        install_config(root, commit, Document::MediaSources, media.after.as_deref())?;
    }
    Ok(journal)
}

fn receipt(revision: i64, commit: String, data: Value) -> Response {
    Response {
        status: "committed",
        revision: Some(revision),
        commit_id: Some(commit),
        gui_sync: "offline",
        ..Response::item(data)
    }
}

fn root_id(root: &Root) -> Result<String> {
    root.marker()?["rootId"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| Error::integrity("The root does not have an instance ID."))
}

fn parse(text: &str) -> Result<Value> {
    serde_json::from_str(text.strip_prefix('\u{feff}').unwrap_or(text))
        .map_err(|_| Error::integrity("The stored configuration or receipt is invalid."))
}

fn hash(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}

pub fn has_legacy_secrets(value: &Value) -> bool {
    match value {
        Value::Object(fields) => fields.iter().any(|(key, entry)| {
            (matches!(
                key.as_str(),
                "password"
                    | "token"
                    | "userToken"
                    | "openListPassword"
                    | "openListToken"
                    | "openListUserToken"
                    | "webDavPassword"
            ) && entry.as_str().is_some_and(|value| !value.is_empty()))
                || has_legacy_secrets(entry)
        }),
        Value::Array(values) => values.iter().any(has_legacy_secrets),
        _ => false,
    }
}

fn install_config(root: &Root, id: &str, file: Document, content: Option<&str>) -> Result<()> {
    let target = file.path(root);
    let Some(content) = content else {
        return match fs::remove_file(&target) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        };
    };
    let scratch = target.with_extension(format!("{id}.tmp"));
    if scratch.exists() {
        fs::remove_file(&scratch)?;
    }
    create_file(&scratch, content.as_bytes())?;
    durable_move(&scratch, &target)
}

pub fn durable_move(from: &Path, to: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        use std::{io, os::windows::ffi::OsStrExt};
        use windows_sys::Win32::Storage::FileSystem::{
            MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
        };
        let wide = |path: &Path| {
            path.as_os_str()
                .encode_wide()
                .chain(std::iter::once(0))
                .collect::<Vec<_>>()
        };
        let src = wide(from);
        let target = wide(to);
        // 两个路径在同一数据卷，写入日志先于替换。
        if unsafe {
            MoveFileExW(
                src.as_ptr(),
                target.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        } == 0
        {
            return Err(io::Error::last_os_error().into());
        }
    }
    #[cfg(not(windows))]
    fs::rename(from, to)?;
    Ok(())
}

pub fn recovery(root: &Root, timeout: Duration, run: bool) -> Result<Response> {
    recovery_checked(root, timeout, run, false)
}

pub(crate) fn recovery_checked(
    root: &Root,
    timeout: Duration,
    run: bool,
    guarded: bool,
) -> Result<Response> {
    let path = root.control().join("recovery.json");
    let incomplete = root.control().join("init.pending");
    if incomplete.exists() {
        return Ok(Response::item(json!({
            "state":"initialization_incomplete",
            "recoverable":false,
            "path":root.display(),
        })));
    }
    if !path.exists() {
        return Ok(Response::item(json!({"state":"clean"})));
    }
    if run {
        let (_lock, db) = root.locked_catalog(timeout, true)?;
        complete_recovery(root, &db, &path, true, guarded)
    } else {
        let db = root.catalog(timeout)?;
        complete_recovery(root, &db, &path, false, guarded)
    }
}

fn complete_recovery(
    root: &Root,
    db: &Connection,
    path: &Path,
    run: bool,
    guarded: bool,
) -> Result<Response> {
    let intent: Intent = serde_json::from_slice(&read_bounded(path, JOURNAL_LIMIT)?)
        .map_err(|_| Error::integrity("The configuration recovery journal is invalid."))?;
    let valid_id = request_id(Some(&intent.commit_id))?;
    if !matches!(intent.version, 1 | 2)
        || (intent.version == 1) != intent.media_sources.is_none()
        || intent.before.is_some() != intent.after.is_some()
        || (intent.before.is_none() && intent.media_sources.is_none())
        || intent.root_id != root_id(root)?
        || valid_id != intent.commit_id
    {
        return Err(Error::integrity(
            "The recovery record belongs to a different protocol or data root.",
        ));
    }
    let main = intent.before.map(|before| Swap {
        before: Some(before),
        after: intent.after,
    });
    let documents = [
        (Document::Main, main),
        (Document::MediaSources, intent.media_sources),
    ];
    if guarded && let Some(swap) = &documents[0].1 {
        let policy = |raw: Option<&str>| -> Result<Value> {
            let config: Value =
                serde_json::from_str(raw.ok_or_else(|| {
                    Error::integrity("Missing configuration in recovery record.")
                })?)
                .map_err(|_| Error::integrity("Invalid configuration in recovery record."))?;
            Ok(config["mcp"].clone())
        };
        if policy(swap.before.as_deref())? != policy(swap.after.as_deref())? {
            return Err(Error::new(
                "MCP_POLICY_MANUAL_ONLY",
                7,
                "This interrupted change affects the MCP policy. Use direct recovery.",
            ));
        }
    }
    let mut pending = Vec::new();
    for (file, swap) in documents {
        if let Some(swap) = swap {
            let current = file.read(root)?;
            if current != swap.before && current != swap.after {
                return Err(Error::new(
                    "RECOVERY_REQUIRED",
                    9,
                    "The configuration was modified outside this interrupted transaction.",
                ));
            }
            pending.push((file, current, swap));
        }
    }
    let record: Option<(String, String)> = db
        .query_row(
            "SELECT commit_id,input_hash FROM cli_commits WHERE request_id=?",
            [&intent.request_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let committed = if let Some((id, input_hash)) = record {
        if id != intent.commit_id || input_hash != intent.input_hash {
            return Err(Error::integrity(
                "The recovery record does not match the recorded commit.",
            ));
        }
        true
    } else {
        false
    };
    let outcome = if committed { "commit" } else { "rollback" };
    if run {
        for (file, current, swap) in pending {
            let wanted = if committed { swap.after } else { swap.before };
            if current != wanted {
                install_config(root, &intent.commit_id, file, wanted.as_deref())?;
            }
        }
        fs::remove_file(path)?;
    }
    Ok(Response::item(
        json!({"state":if run {"clean"} else {"recovery_required"},"action":outcome,
                            "requestId":intent.request_id}),
    ))
}
