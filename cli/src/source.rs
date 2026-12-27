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
    media_server::{Account, StateField},
    media_sources,
    protocol::{Error, Response, Result, request_id},
    store::{LIBRARY_MEMBERSHIP_ENABLED, ROOT_ENABLED, Root, revision, shown_path},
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
    let mut sources = entries(&root.read_config()?)?;
    sources.extend(media_sources::entries(root)?);
    Ok(Response::rows(json!({"items":sources}), SOURCE_COLUMNS))
}

pub fn get(root: &Root, id: &str) -> Result<Response> {
    Ok(Response::item(find_configured(
        root,
        &root.read_config()?,
        id,
    )?))
}

pub fn capabilities(root: &Root, id: &str) -> Result<Response> {
    let source = find_configured(root, &root.read_config()?, id)?;
    let kind = source["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The source has no kind."))?;
    let server = media_sources::server_kind(kind);
    Ok(Response::item(json!({
        "sourceId":id,"kind":kind,"enabled":source["enabled"],"test":true,
        "editConnection":true,"listServerLibraries":server,
        "accountState":server, "syncServerCatalog":server,
        "addScanRoot":!server,"scan":!server,"scrape":!server,"editResourceBinding":!server,
    })))
}

pub fn libraries(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let source = find_configured(root, &root.read_config()?, id)?;
    if !source["kind"]
        .as_str()
        .is_some_and(media_sources::server_kind)
    {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Select a Jellyfin or Emby source.",
        ));
    }
    let items = crate::media_server::views(&source, timeout)?;
    Ok(Response::rows(
        json!({"items":items}),
        &[("id", "ID"), ("name", "Name"), ("collectionType", "Type")],
    ))
}

pub fn account_state(
    root: &Root,
    timeout: Duration,
    id: &str,
    resource: i64,
    update: Option<(StateField, bool, bool)>,
) -> Result<Response> {
    account_state_checked(root, timeout, id, resource, update, None)
}

pub(crate) fn account_state_guarded(
    root: &Root,
    timeout: Duration,
    id: &str,
    resource: i64,
    update: (StateField, bool, bool),
    reviewed: &Value,
) -> Result<Response> {
    account_state_checked(root, timeout, id, resource, Some(update), Some(reviewed))
}

fn account_state_checked(
    root: &Root,
    timeout: Duration,
    id: &str,
    resource: i64,
    update: Option<(StateField, bool, bool)>,
    reviewed: Option<&Value>,
) -> Result<Response> {
    let source = find_configured(root, &root.read_config()?, id)?;
    if !source["kind"]
        .as_str()
        .is_some_and(media_sources::server_kind)
    {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Select a Jellyfin or Emby source.",
        ));
    }
    if source["enabled"] == false {
        return Err(Error::new(
            "SOURCE_DISABLED",
            4,
            "The media server source is disabled.",
        ));
    }
    let account = Account::connect(&source, timeout)?;
    let item = {
        let mut db = root.catalog(timeout)?;
        let db = db.transaction()?;
        let identity = db
            .query_row(
                "SELECT json_extract(value_json,'$') FROM catalog_preferences WHERE key=?",
                [format!("server_identity:{id}")],
                |row| row.get::<_, String>(0),
            )
            .optional()?;
        if identity.is_none() || identity != account.identity() {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The current account does not match the synced media server catalog.",
            ));
        }
        let mut query = db.prepare(&format!(
            "SELECT DISTINCT si.item_id FROM server_items si
             JOIN resources r ON r.id=si.resource_id JOIN catalog_roots c ON c.id=r.root_id
             WHERE r.id=? AND c.source_id=? AND si.source_id=c.source_id
             AND r.availability='present' AND {ROOT_ENABLED}
             AND {LIBRARY_MEMBERSHIP_ENABLED}
             ORDER BY si.item_id LIMIT 2",
        ))?;
        let items = query
            .query_map(params![resource, id], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let item = match items.as_slice() {
            [item] => item.clone(),
            [] => {
                return Err(Error::not_found(
                    "The resource is unavailable in this media server catalog.",
                ));
            }
            _ => {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The resource resolves to multiple server items.",
                ));
            }
        };
        if let Some((field, _, false)) = update {
            let path = match field {
                StateField::Watched => "$.watched",
                StateField::Favorite => "$.favorite",
            };
            let pending: bool = db.query_row(
                "SELECT EXISTS (SELECT 1 FROM server_sync_pending
                 WHERE source_id=? AND account=? AND item_id=?
                 AND json_type(state_json, ?) IS NOT NULL)",
                params![id, identity, item, path],
                |row| row.get(0),
            )?;
            if pending {
                return Err(Error::busy(
                    "The desktop has a queued update for this account item.",
                ));
            }
        }
        item
    };
    let before = account.state(&item)?;
    if let Some(reviewed) = reviewed
        && (reviewed["state"] != before.report()
            || find_configured(root, &root.read_config()?, id)? != source)
    {
        return Err(Error::new(
            "MCP_REVIEW_CHANGED",
            4,
            "The remote account state or source changed after review.",
        ));
    }
    let mut report = json!({
        "sourceId":id, "resourceId":resource, "state":before.report()
    });
    if let Some((field, value, dry_run)) = update {
        let changed = before.get(field) != value;
        report["wouldChange"] = json!(changed);
        report["dryRun"] = json!(dry_run);
        if changed && !dry_run {
            let unknown = |error: Error| {
                Error::new(
                    "REMOTE_STATE_UNKNOWN",
                    6,
                    "Read the current account state to verify the outcome of the server write.",
                )
                .with_details(json!({"sourceId":id,"resourceId":resource,"cause":error.code}))
            };
            account.set_state(&item, field, value).map_err(|error| {
                if error.code == "NETWORK_ERROR" {
                    unknown(error)
                } else {
                    error
                }
            })?;
            let after = account.state(&item).map_err(unknown)?;
            if after.get(field) != value {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The server did not report the requested account state.",
                )
                .with_details(
                    json!({"sourceId":id,"resourceId":resource,"state":after.report()}),
                ));
            }
            report["previous"] = before.report();
            report["state"] = after.report();
        }
    }
    Ok(Response::item(report))
}

pub fn check(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let config = root.read_config()?;
    let source = find_configured(root, &config, id)?;
    let kind = source["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The source has no kind."))?;
    let count = if kind == "local" {
        let path = source["path"]
            .as_str()
            .ok_or_else(|| Error::integrity("The local source has no path."))?;
        let _ = fs::read_dir(path)?.next().transpose()?;
        None
    } else if kind == "webdav" {
        Some(webdav(&config, id, timeout)?.list("")?.len())
    } else if media_sources::server_kind(kind) {
        Some(crate::media_server::views(&source, timeout)?.len())
    } else {
        #[cfg(windows)]
        {
            Some(
                crate::native_storage::Storage::open(&source)?
                    .list("")?
                    .len(),
            )
        }
        #[cfg(not(windows))]
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Native storage is available on Windows only.",
        ));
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
    let source = find_configured(root, &config, id)?;
    if source["enabled"] != true {
        return Err(Error::new("CONFLICT", 4, "The source is disabled."));
    }
    let source_kind = source["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The source has no kind."))?;
    if media_sources::server_kind(source_kind) {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Use the media server's library views instead of a file scan root.",
        ));
    }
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

pub fn find_configured(root: &Root, config: &Value, id: &str) -> Result<Value> {
    match find(config, id) {
        Ok(source) => Ok(source),
        Err(error) if error.code == "NOT_FOUND" => media_sources::entries(root)?
            .into_iter()
            .find(|source| source["id"] == id)
            .ok_or(error),
        Err(error) => Err(error),
    }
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
