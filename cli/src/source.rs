use std::{
    fs,
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use clap::ValueEnum;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use url::Url;

use crate::{
    config_tx::{self, Edit},
    protocol::{Error, Response, Result, request_id},
    store::{Root, revision, shown_path},
    webdav::Webdav,
};

const SOURCE_COLUMNS: &[(&str, &str)] = &[
    ("id", "ID"),
    ("name", "Name"),
    ("kind", "Kind"),
    ("enabled", "Enabled"),
];

#[derive(Clone, Copy, ValueEnum, Deserialize, Serialize)]
pub enum SourceKind {
    Local,
    Webdav,
}

impl SourceKind {
    fn key(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Webdav => "webdav",
        }
    }
}

#[derive(Clone, Copy, ValueEnum, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum MediaKind {
    Movie,
    Tv,
    Mixed,
}

impl MediaKind {
    pub fn key(self) -> &'static str {
        match self {
            Self::Movie => "movie",
            Self::Tv => "tv",
            Self::Mixed => "mixed",
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Spec {
    pub kind: SourceKind,
    pub name: String,
    pub path: Option<PathBuf>,
    pub url: Option<String>,
    pub username: Option<String>,
}

pub fn list(root: &Root) -> Result<Response> {
    Ok(Response::rows(
        json!({"items":entries(&root.read_config()?)?}),
        SOURCE_COLUMNS,
    ))
}

pub fn get(root: &Root, id: &str) -> Result<Response> {
    Ok(Response::item(find(&root.read_config()?, id)?))
}

pub fn check(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let config = root.read_config()?;
    let source = find(&config, id)?;
    let kind = source["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The source has no kind."))?;
    let count = if kind == "local" {
        let path = source["path"]
            .as_str()
            .ok_or_else(|| Error::integrity("The local source has no path."))?;
        let _ = fs::read_dir(path)?.next().transpose()?;
        None
    } else {
        Some(webdav(&config, id, timeout)?.list("")?.len())
    };
    Ok(Response::item(
        json!({"id":id,"status":"accessible","kind":kind,"entries":count}),
    ))
}

pub fn webdav(config: &Value, id: &str, timeout: Duration) -> Result<Webdav> {
    let profile = config["profiles"]
        .as_array()
        .and_then(|profiles| profiles.iter().find(|profile| profile["profileId"] == id))
        .ok_or_else(|| Error::not_found("The WebDAV source does not exist."))?;
    let url = profile["serverUrl"]
        .as_str()
        .ok_or_else(|| Error::integrity("The WebDAV source has no base URL."))?;
    Webdav::new(
        url,
        profile["username"].as_str().unwrap_or_default(),
        id,
        timeout,
    )
}

pub fn add(root: &Root, timeout: Duration, spec: Spec, request: &str) -> Result<Response> {
    let name = nonempty(&spec.name, "name")?;
    let kind = spec.kind.key();
    let input = match spec.kind {
        SourceKind::Local => {
            if spec.url.is_some() || spec.username.is_some() {
                return Err(Error::invalid(
                    "type",
                    "A local source takes a path, not an address or account.",
                ));
            }
            let path = spec.path.as_deref().ok_or_else(|| {
                Error::invalid("path", "A local source requires an absolute path.")
            })?;
            json!({"path":canonical_directory(path)?})
        }
        SourceKind::Webdav => {
            if spec.path.is_some() {
                return Err(Error::invalid(
                    "type",
                    "A WebDAV source takes an address and optional account.",
                ));
            }
            let address = spec
                .url
                .as_deref()
                .ok_or_else(|| Error::invalid("url", "WebDAV requires a base URL."))?;
            json!({"url":validated_url(address)?,"username":spec.username.unwrap_or_default()})
        }
    };
    let canonical_input = json!({"type":kind,"name":name,"values":input});
    config_tx::edit(
        root,
        timeout,
        request,
        "source.add",
        &canonical_input,
        |config| {
            let local_id = request_id(None)?;
            let id = if kind == "local" {
                format!("local:{local_id}")
            } else {
                local_id.clone()
            };
            let target = if kind == "local" {
                "localRoots"
            } else {
                "profiles"
            };
            let entries = config[target].as_array_mut().ok_or_else(|| {
                Error::integrity("The source registry is missing from the configuration.")
            })?;
            if kind == "local" {
                let path = input["path"].as_str().expect("Local path validated");
                if entries.iter().any(|entry| {
                    entry["path"]
                        .as_str()
                        .is_some_and(|existing| existing.eq_ignore_ascii_case(path))
                }) {
                    return Err(Error::new(
                        "CONFLICT",
                        4,
                        "This local directory is already a source.",
                    ));
                }
                entries
                    .push(json!({"rootId":local_id,"displayName":name,"path":path,"enabled":true}));
            } else {
                let path = input["url"].as_str().expect("WebDAV address validated");
                let username = &input["username"];
                if entries
                    .iter()
                    .any(|entry| entry["serverUrl"] == path && &entry["username"] == username)
                {
                    return Err(Error::new(
                        "CONFLICT",
                        4,
                        "This WebDAV address and account are already configured.",
                    ));
                }
                entries.push(
                    json!({"profileId":id,"name":name,"serverUrl":path,"username":username,
                                "defaultDirectory":"","openListRecovery":{},"openListIndex":{}}),
                );
                config["mountedProfileIds"]
                    .as_array_mut()
                    .ok_or_else(|| {
                        Error::integrity(
                            "The WebDAV mount registry is missing from the configuration.",
                        )
                    })?
                    .push(json!(id));
                if config["activeProfileId"] == "" {
                    config["activeProfileId"] = json!(id);
                }
            }
            let added = find(config, &id)?;
            Ok(Edit {
                before: Value::Null,
                after: added.clone(),
                result: added,
            })
        },
    )
}

pub fn canonical_directory(path: &std::path::Path) -> Result<String> {
    if !path.is_absolute() {
        return Err(Error::invalid(
            "path",
            "A local source requires an absolute path.",
        ));
    }
    let directory = fs::canonicalize(path)?;
    let _ = fs::read_dir(&directory)?.next().transpose()?;
    Ok(shown_path(&directory))
}

pub fn validated_url(address: &str) -> Result<String> {
    let url = Url::parse(address).map_err(|_| Error::invalid("url", "Invalid WebDAV base URL."))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(Error::invalid(
            "url",
            "Use an HTTP(S) base URL without credentials, query, or fragment.",
        ));
    }
    Ok(url.to_string())
}

pub fn add_root(
    root: &Root,
    timeout: Duration,
    id: &str,
    path: &str,
    name: &str,
    kind: MediaKind,
    request: &str,
) -> Result<Response> {
    let name = nonempty(name, "name")?;
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let config = root.read_config()?;
    let source = find(&config, id)?;
    if source["enabled"] != true {
        return Err(Error::new("CONFLICT", 4, "The source is disabled."));
    }
    let source_kind = source["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The source has no kind."))?;
    let path = logical_path(path)?;
    let key = if source_kind == "local" {
        path.to_lowercase()
    } else {
        path.clone()
    };
    if source_kind == "local" {
        local_directory(&source, &path)?;
    }
    let input = json!({"sourceId":id,"path":path,"name":name,"kind":kind.key()});
    let digest = format!(
        "{:x}",
        Sha256::digest(
            json!({"kind":"root.add","input":input})
                .to_string()
                .as_bytes()
        )
    );
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some(reply) = direct_replay(&tx, request, &digest)? {
        return Ok(reply);
    }
    let mut check = tx.prepare("SELECT root_path_key FROM catalog_roots WHERE source_id=?")?;
    let existing = check
        .query_map([id], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    drop(check);
    if existing
        .iter()
        .any(|entry| within(&key, entry) || within(entry, &key))
    {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The catalog root overlaps another root in this source.",
        ));
    }
    let created = utc_millis()?;
    tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
    tx.execute(
        "INSERT INTO catalog_roots (source_id,source_kind,root_path,root_path_key,media_type,display_name,created_at)
         VALUES (?,?,?,?,?,?,?)",
        params![id,source_kind,path,key,kind.key(),name,created],
    )?;
    let data = json!({
        "id":tx.last_insert_rowid(),"sourceId":id,"path":path,"name":name,"kind":kind.key(),"enabled":true
    });
    let response = direct_commit(&tx, request, &digest, "root.add", Value::Null, &data, &data)?;
    tx.commit()?;
    Ok(response)
}

pub fn direct_replay(tx: &Connection, request: &str, digest: &str) -> Result<Option<Response>> {
    let row = tx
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
        .optional()?;
    let Some((next, commit, original, result)) = row else {
        return Ok(None);
    };
    if original != digest {
        return Err(Error::new(
            "IDEMPOTENCY_CONFLICT",
            4,
            "The request ID was used for another operation.",
        ));
    }
    let data = serde_json::from_str(&result)
        .map_err(|_| Error::integrity("The stored receipt is invalid."))?;
    Ok(Some(Response {
        revision: Some(next),
        commit_id: Some(commit),
        status: "committed",
        gui_sync: "offline",
        ..Response::item(data)
    }))
}

pub fn direct_commit(
    tx: &Connection,
    request: &str,
    digest: &str,
    kind: &str,
    before: Value,
    after: &Value,
    data: &Value,
) -> Result<Response> {
    let next = revision(tx)?
        .and_then(|current| current.checked_add(1))
        .ok_or_else(|| Error::integrity("The catalog has no available revision."))?;
    let commit = request_id(None)?;
    tx.execute(
        "UPDATE cli_state SET revision=?,observe_external=1 WHERE id=1",
        [next],
    )?;
    tx.execute(
        "INSERT INTO cli_commits (revision,commit_id,request_id,input_hash,actor,kind,before_json,after_json,result_json)
         VALUES (?,?,?,?,'cli',?,?,?,?)",
        params![next,commit,request,digest,kind,before.to_string(),after.to_string(),data.to_string()],
    )?;
    Ok(Response {
        revision: Some(next),
        commit_id: Some(commit),
        status: "committed",
        gui_sync: "offline",
        ..Response::item(data.clone())
    })
}

pub fn local_directory(source: &Value, path: &str) -> Result<PathBuf> {
    let base = source["path"]
        .as_str()
        .ok_or_else(|| Error::integrity("The local source has no directory."))?;
    let base = fs::canonicalize(base)?;
    let directory = fs::canonicalize(base.join(path))?;
    if !directory.starts_with(&base) {
        return Err(Error::invalid(
            "path",
            "The directory resolves outside the selected source.",
        ));
    }
    let _ = fs::read_dir(&directory)?.next().transpose()?;
    Ok(directory)
}

pub fn logical_path(path: &str) -> Result<String> {
    let path = path.trim();
    let relative = path.strip_prefix('/').unwrap_or(path);
    if relative.contains(['\\', '\0', ':'])
        || (!relative.is_empty()
            && relative
                .split('/')
                .any(|part| matches!(part, "" | "." | "..")))
    {
        return Err(Error::invalid(
            "path",
            "Use a source-relative directory path without dot segments.",
        ));
    }
    Ok(relative.to_owned())
}

pub fn within(path: &str, parent: &str) -> bool {
    parent.is_empty()
        || path == parent
        || path
            .strip_prefix(parent)
            .is_some_and(|rest| rest.starts_with('/'))
}

pub fn entries(config: &Value) -> Result<Vec<Value>> {
    let mut values = Vec::new();
    if let Some(locals) = config["localRoots"].as_array() {
        for local in locals {
            let id = local["rootId"]
                .as_str()
                .ok_or_else(|| Error::integrity("A local source is missing its stable ID."))?;
            values.push(json!({
                "id":format!("local:{id}"),"name":local["displayName"],"path":local["path"],
                "kind":"local","enabled":local["enabled"]!=false,
            }));
        }
    }
    if let Some(profiles) = config["profiles"].as_array() {
        for profile in profiles {
            let id = profile["profileId"]
                .as_str()
                .ok_or_else(|| Error::integrity("A WebDAV source is missing its stable ID."))?;
            let disabled = config["disabledMountedProfileIds"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|value| value == id));
            let mounted = config["mountedProfileIds"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|value| value == id));
            let url = profile["serverUrl"]
                .as_str()
                .and_then(|value| Url::parse(value).ok())
                .map(|mut url| {
                    let _ = url.set_username("");
                    let _ = url.set_password(None);
                    url.set_query(None);
                    url.set_fragment(None);
                    url.to_string()
                });
            values.push(json!({
                "id":id,"name":profile["name"],"url":url,"username":profile["username"],
                "kind":"webdav","enabled":mounted&&!disabled,
            }));
        }
    }
    Ok(values)
}

pub fn find(config: &Value, id: &str) -> Result<Value> {
    entries(config)?
        .into_iter()
        .find(|source| source["id"] == id)
        .ok_or_else(|| Error::not_found("The source does not exist."))
}

pub fn utc_millis() -> Result<i64> {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::new("INTERNAL_ERROR", 1, "The system clock is out of range."))?
        .as_millis();
    i64::try_from(seconds)
        .map_err(|_| Error::new("INTERNAL_ERROR", 1, "The system clock is out of range."))
}

pub fn nonempty<'a>(value: &'a str, field: &'static str) -> Result<&'a str> {
    let value = value.trim();
    if value.is_empty() || value.chars().count() > 256 || value.chars().any(char::is_control) {
        return Err(Error::invalid(
            field,
            "The name must have 1–256 printable characters.",
        ));
    }
    Ok(value)
}
