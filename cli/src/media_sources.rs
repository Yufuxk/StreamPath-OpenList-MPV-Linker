use std::collections::HashSet;

use serde_json::{Value, json};
use url::Url;

use crate::{
    config_tx::{Document, has_legacy_secrets},
    credentials,
    protocol::{Error, Result},
    store::Root,
};

pub fn native_kind(kind: &str) -> bool {
    matches!(kind, "smb" | "ftp" | "nfs")
}

pub fn server_kind(kind: &str) -> bool {
    matches!(kind, "jellyfin" | "emby")
}

pub fn entries(root: &Root) -> Result<Vec<Value>> {
    let raw = decode_document(Document::MediaSources.read(root)?.as_deref())?;
    source_rows(&raw).iter().map(record).collect()
}

pub fn decode_document(text: Option<&str>) -> Result<Value> {
    let Some(text) = text else {
        return Ok(json!({"version":1,"sources":[]}));
    };
    let raw: Value = serde_json::from_str(text.strip_prefix('\u{feff}').unwrap_or(text))
        .map_err(|_| Error::integrity("The media source configuration is invalid."))?;
    if raw["version"] != 1 {
        return Err(Error::new(
            "INCOMPATIBLE_SCHEMA",
            8,
            "The media source configuration version is not supported.",
        ));
    }
    if has_legacy_secrets(&raw) {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "Media source credentials must be stored in Windows Credential Manager.",
        ));
    }
    let rows = raw["sources"]
        .as_array()
        .ok_or_else(|| Error::integrity("The media source configuration has no source list."))?;
    let mut ids = HashSet::new();
    for row in rows {
        record(row)?;
        if !ids.insert(row["id"].as_str().expect("Validated source ID")) {
            return Err(Error::integrity(
                "The media source configuration contains duplicate IDs.",
            ));
        }
    }
    Ok(raw)
}

pub fn source_rows(document: &Value) -> &[Value] {
    document["sources"]
        .as_array()
        .expect("Validated source list")
}

pub fn record(value: &Value) -> Result<Value> {
    let bad_config = || Error::integrity("A media source has invalid connection settings.");
    let id = value["id"].as_str().ok_or_else(bad_config)?;
    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b":._-".contains(&b))
    {
        return Err(bad_config());
    }
    let kind = value["kind"].as_str().ok_or_else(bad_config)?;
    let url =
        Url::parse(value["url"].as_str().ok_or_else(bad_config)?).map_err(|_| bad_config())?;
    let scheme = url.scheme();
    if !(native_kind(kind) || server_kind(kind))
        || !(native_kind(kind) && (scheme == kind || kind == "ftp" && scheme == "ftps")
            || server_kind(kind) && matches!(scheme, "http" | "https"))
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(bad_config());
    }
    let name = value["name"].as_str().ok_or_else(bad_config)?;
    if name.trim().is_empty()
        || ["username", "domain"]
            .iter()
            .any(|key| value.get(key).is_some_and(|v| !v.is_string()))
        || ["uid", "gid"].iter().any(|key| {
            value
                .get(key)
                .is_some_and(|v| v.as_u64().is_none_or(|id| id > u32::MAX as u64))
        })
        || value
            .get("nfsVersion")
            .is_some_and(|v| !matches!(v.as_u64(), Some(3 | 4)))
        || [
            "enabled",
            "passive",
            "readOnly",
            "writeBack",
            "localMetadata",
            "includeInMainLibrary",
        ]
        .iter()
        .any(|key| value.get(key).is_some_and(|v| !v.is_boolean()))
        || url.path_segments().into_iter().flatten().any(|part| {
            percent_encoding::percent_decode_str(part).any(|b| matches!(b, 0 | b'/' | b'\\'))
        })
    {
        return Err(bad_config());
    }
    Ok(json!({
        "id":id,"name":name,"kind":kind,"url":url.as_str(),"enabled":value["enabled"]!=false,
        "username":value["username"].as_str().unwrap_or_default(),
        "domain":value["domain"].as_str().unwrap_or_default(),"uid":value["uid"].as_i64().unwrap_or(65534),
        "gid":value["gid"].as_i64().unwrap_or(65534),"nfsVersion":value["nfsVersion"].as_i64().unwrap_or(3),
        "passive":value["passive"]!=false,"readOnly":value["readOnly"]==true,
        "writeBack":value["writeBack"]==true,"localMetadata":value["localMetadata"]==true,
        "includeInMainLibrary":value["includeInMainLibrary"]==true,
    }))
}

pub fn secret(id: &str) -> Result<Value> {
    credentials::credential(&format!("StreamPath/media-source/{id}"))?
        .map(|bytes| {
            serde_json::from_slice(&bytes)
                .map_err(|_| Error::integrity("The saved media source credential is invalid."))
        })
        .transpose()
        .map(|value| value.unwrap_or(Value::Null))
}
