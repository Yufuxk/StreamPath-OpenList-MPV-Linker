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

const JOURNAL_LIMIT: u64 = CONFIG_LIMIT * 3;
const CONFIG_RELATIVE: &str = "config/stream_path_config.json";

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
    before: String,
    after: String,
}

pub fn edit(
    root: &Root,
    timeout: Duration,
    request: &str,
    kind: &str,
    input: &Value,
    transform: impl FnOnce(&mut Value) -> Result<Edit>,
) -> Result<Response> {
    edit_with_plan(root, timeout, request, kind, input, None, |_, config| {
        transform(config)
    })
}

pub fn edit_with_plan(
    root: &Root,
    timeout: Duration,
    request: &str,
    kind: &str,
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
    let mut raw = document(root)?;
    let before = raw.clone();
    let mut config = parse(&raw)?;
    if config_version(&config)? != 6 {
        return Err(Error::new(
            "INCOMPATIBLE_SCHEMA",
            8,
            "This configuration schema is not writable.",
        ));
    }
    if config["credentialStorageMode"] != "windowsCredential" || has_legacy_secrets(&config) {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "Move the legacy plaintext credentials to Windows Credential Manager first.",
        ));
    }
    let change = transform(&tx, &mut config)?;
    raw = serde_json::to_string_pretty(&config)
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
    let journal = prepare_swap(root, &commit, request, &input_hash, before, raw)?;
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
    before: String,
    after: String,
) -> Result<PathBuf> {
    let intent = Intent {
        version: 1,
        root_id: root_id(root)?,
        commit_id: commit.to_owned(),
        request_id: request.to_owned(),
        input_hash: input_hash.to_owned(),
        before,
        after,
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
    install_config(root, commit, &intent.after)?;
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

fn document(root: &Root) -> Result<String> {
    let path = root.path.join(CONFIG_RELATIVE);
    let bytes = read_bounded(&path, CONFIG_LIMIT)?;
    String::from_utf8(bytes).map_err(|_| Error::integrity("The configuration is not UTF-8."))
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

fn install_config(root: &Root, id: &str, configuration: &str) -> Result<()> {
    let scratch = root
        .path
        .join("config")
        .join(format!(".stream-path-{id}.tmp"));
    if scratch.exists() {
        fs::remove_file(&scratch)?;
    }
    create_file(&scratch, configuration.as_bytes())?;
    durable_move(&scratch, &root.path.join(CONFIG_RELATIVE))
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
        complete_recovery(root, &db, &path, true)
    } else {
        let db = root.catalog(timeout)?;
        complete_recovery(root, &db, &path, false)
    }
}

fn complete_recovery(root: &Root, db: &Connection, path: &Path, run: bool) -> Result<Response> {
    let intent: Intent = serde_json::from_slice(&read_bounded(path, JOURNAL_LIMIT)?)
        .map_err(|_| Error::integrity("The configuration recovery journal is invalid."))?;
    let valid_id = request_id(Some(&intent.commit_id))?;
    if intent.version != 1 || intent.root_id != root_id(root)? || valid_id != intent.commit_id {
        return Err(Error::integrity(
            "The recovery record belongs to a different protocol or data root.",
        ));
    }
    let current = document(root)?;
    if current != intent.before && current != intent.after {
        return Err(Error::new(
            "RECOVERY_REQUIRED",
            9,
            "The configuration was modified outside this interrupted transaction.",
        ));
    }
    let record: Option<(String, String)> = db
        .query_row(
            "SELECT commit_id,input_hash FROM cli_commits WHERE request_id=?",
            [&intent.request_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let wanted = if let Some((id, input_hash)) = record {
        if id != intent.commit_id || input_hash != intent.input_hash {
            return Err(Error::integrity(
                "The recovery record does not match the recorded commit.",
            ));
        }
        &intent.after
    } else {
        &intent.before
    };
    let outcome = if wanted == &intent.after {
        "commit"
    } else {
        "rollback"
    };
    if run {
        if &current != wanted {
            install_config(root, &intent.commit_id, wanted)?;
        }
        fs::remove_file(path)?;
    }
    Ok(Response::item(
        json!({"state":if run {"clean"} else {"recovery_required"},"action":outcome,
                            "requestId":intent.request_id}),
    ))
}
