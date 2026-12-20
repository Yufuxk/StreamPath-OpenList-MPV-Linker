use std::path::Path;

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

use crate::{
    config_tx::{Document, Edit},
    media_sources,
    protocol::{Error, Result},
    source::{self, MediaKind},
    store::{ROOT_ENABLED, Root},
};

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Target {
    Source(String),
    MediaSource(String),
    Root(i64),
}

#[derive(Serialize, Deserialize)]
pub struct Change {
    target: Target,
    pub before: Value,
    pub after: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Payload<I, P> {
    id: I,
    changes: P,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SourceFields {
    name: Option<String>,
    enabled: Option<bool>,
    path: Option<String>,
    url: Option<String>,
    username: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RootFields {
    name: Option<String>,
    enabled: Option<bool>,
    path: Option<String>,
    #[serde(rename = "type")]
    media_type: Option<MediaKind>,
}

pub fn prepare(root: &Root, db: &Connection, kind: &str, payload: Value) -> Result<Change> {
    let config = root.read_config()?;
    if kind == "source.create" {
        let Payload { id, changes }: Payload<String, Value> = decode(payload)?;
        return prepare_media(root, db, &config, id, changes, true);
    }
    let change = if kind == "source.update" {
        let Payload { id, changes }: Payload<String, Value> = decode(payload.clone())?;
        if media_sources::entries(root)?
            .iter()
            .any(|entry| entry["id"] == id)
        {
            return prepare_media(root, db, &config, id, changes, false);
        }
        let Payload { id, changes }: Payload<String, SourceFields> = decode(payload)?;
        let before = source::find(&config, &id)?;
        let local = before["kind"] == "local";
        if (local && (changes.url.is_some() || changes.username.is_some()))
            || (!local && changes.path.is_some())
        {
            return Err(Error::invalid(
                "changes",
                "The fields do not apply to this source type.",
            ));
        }
        let mut after = before.clone();
        update_common(&mut after, changes.name.as_deref(), changes.enabled)?;
        if let Some(path) = changes.path {
            after["path"] = json!(source::canonical_directory(Path::new(&path))?);
        }
        if let Some(url) = changes.url {
            after["url"] = json!(source::validated_url(&url)?);
        }
        if let Some(username) = changes.username {
            if username.chars().count() > 256 || username.chars().any(char::is_control) {
                return Err(Error::invalid(
                    "username",
                    "Use at most 256 printable characters.",
                ));
            }
            after["username"] = json!(username);
        }
        Change {
            target: Target::Source(id),
            before,
            after,
        }
    } else {
        let Payload { id, changes }: Payload<i64, RootFields> = decode(payload)?;
        let before = root_snapshot(db, id)?;
        let mut after = before.clone();
        update_common(&mut after, changes.name.as_deref(), changes.enabled)?;
        if let Some(path) = changes.path {
            after["path"] = json!(source::logical_path(&path)?);
        }
        if let Some(media_type) = changes.media_type {
            after["kind"] = json!(media_type.key());
        }
        Change {
            target: Target::Root(id),
            before,
            after,
        }
    };
    change.validate(root, db, &config)?;
    Ok(change)
}

pub fn reverse(root: &Root, db: &Connection, recorded: &Value) -> Result<Change> {
    let config = root.read_config()?;
    let old = &recorded["before"];
    let new = &recorded["after"];
    let identity = if new.is_null() { old } else { new };
    let target = if let Some(id) = identity["id"].as_str() {
        if matches!(identity["kind"].as_str(), Some(kind) if media_sources::native_kind(kind) || media_sources::server_kind(kind))
        {
            Target::MediaSource(id.to_owned())
        } else {
            Target::Source(id.to_owned())
        }
    } else if let Some(id) = new["id"].as_i64() {
        Target::Root(id)
    } else {
        return Err(Error::integrity("The recorded edit has no target ID."));
    };
    let before = match &target {
        Target::Source(id) => source::find(&config, id)?,
        Target::MediaSource(id) => {
            let document = media_document(root)?;
            let before = media_snapshot(&document, id)?;
            if old.is_null() || new.is_null() {
                if before != *new {
                    return Err(media_changed());
                }
                let change = Change {
                    target,
                    before,
                    after: old.clone(),
                };
                change.validate_media(db, &config, &document, id_from(identity))?;
                return Ok(change);
            }
            before
        }
        Target::Root(id) => root_snapshot(db, *id)?,
    };
    let mut after = before.clone();
    for (key, value) in new.as_object().expect("An edit has an ID and fields") {
        if old[key] != *value {
            if before[key] != *value {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A field changed after this edit.",
                ));
            }
            after[key] = old[key].clone();
        }
    }
    let change = Change {
        target,
        before,
        after,
    };
    change.validate(root, db, &config)?;
    Ok(change)
}

impl Change {
    pub fn is_source(&self) -> bool {
        !matches!(self.target, Target::Root(_))
    }

    pub fn document(&self) -> Document {
        match self.target {
            Target::MediaSource(_) => Document::MediaSources,
            _ => Document::Main,
        }
    }

    fn changed(&self, key: &str) -> bool {
        self.before[key] != self.after[key]
    }

    fn requires_offline(&self) -> bool {
        matches!(self.target, Target::MediaSource(_))
            || self.changed("path")
            || self.changed("url")
            || self.changed("username")
            || self.changed("kind")
            || self.changed("enabled")
                && (self.before["kind"] == "webdav" || self.after["enabled"] == false)
    }

    pub fn overview(&self) -> Value {
        json!({"before":self.before,"after":self.after,"requiresOffline":self.requires_offline()})
    }

    fn check_online(&self, offline: bool) -> Result<()> {
        if !offline && self.requires_offline() {
            return Err(Error::busy(
                "Close the GUI before applying this source or root edit.",
            ));
        }
        Ok(())
    }

    fn validate(&self, root: &Root, db: &Connection, config: &Value) -> Result<()> {
        if self.before == self.after {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The requested values already match.",
            ));
        }
        match &self.target {
            Target::Source(id) => self.validate_source(root, db, config, id),
            Target::Root(id) => self.validate_root(root, db, config, *id),
            Target::MediaSource(id) => self.validate_media(db, config, &media_document(root)?, id),
        }
    }

    fn validate_source(
        &self,
        root: &Root,
        db: &Connection,
        config: &Value,
        id: &str,
    ) -> Result<()> {
        if source::find(config, id)? != self.before {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The source changed after the plan was created.",
            ));
        }
        if self.before["kind"] == "webdav"
            && self.changed("enabled")
            && !config["mountedProfileIds"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|value| value == id))
        {
            return Err(Error::new(
                "CONFLICT",
                4,
                "Mount this WebDAV profile in the GUI before enabling it.",
            ));
        }
        if self.changed("path") || self.changed("url") || self.changed("username") {
            let has_roots: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM catalog_roots WHERE source_id=?)",
                [id],
                |row| row.get(0),
            )?;
            if has_roots {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "This source already owns catalog roots. Add a separate source for the new location or account.",
                ));
            }
            if self.before["kind"] == "webdav"
                && crate::secrets::status(root, id)?.data["exists"] == true
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "This WebDAV source has a stored credential. Add a separate source for the new location or account.",
                ));
            }
            if let Some(path) = self.after["path"].as_str()
                && !source::canonical_directory(Path::new(path))?.eq_ignore_ascii_case(path)
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The local directory now resolves to a different location.",
                ));
            }
            let duplicate = source::entries(config)?.iter().any(|entry| {
                entry["id"] != id
                    && entry["kind"] == self.before["kind"]
                    && if let Some(path) = self.after["path"].as_str() {
                        entry["path"]
                            .as_str()
                            .is_some_and(|existing| existing.eq_ignore_ascii_case(path))
                    } else {
                        entry["url"] == self.after["url"]
                            && entry["username"] == self.after["username"]
                    }
            });
            if duplicate {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "Another source uses this location and account.",
                ));
            }
        }
        Ok(())
    }

    fn validate_root(&self, root: &Root, db: &Connection, config: &Value, id: i64) -> Result<()> {
        if root_snapshot(db, id)? != self.before {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The catalog root changed after the plan was created.",
            ));
        }
        let source_id = self.before["sourceId"]
            .as_str()
            .expect("A root has a source ID");
        let configured = source::find_configured(root, config, source_id)?;
        let status: String = db.query_row(
            "SELECT scan_status FROM catalog_roots WHERE id=?",
            [id],
            |row| row.get(0),
        )?;
        if status == "running" {
            return Err(Error::busy("The GUI is scanning this root."));
        }
        if self.changed("kind") || self.changed("path") {
            let pending: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM fast_task_roots WHERE root_id=?1)
                  OR EXISTS(SELECT 1 FROM normal_scrape_jobs WHERE root_id=?1)
                  OR EXISTS(SELECT 1 FROM scan_entries WHERE root_id=?1)",
                [id],
                |row| row.get(0),
            )?;
            let retained: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM resources WHERE root_id=?1)
                  OR EXISTS(SELECT 1 FROM series_bindings WHERE root_id=?1)
                  OR EXISTS(SELECT 1 FROM root_covers WHERE root_id=?1)",
                [id],
                |row| row.get(0),
            )?;
            if pending || retained {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The root has existing resources, bindings, a cover, or scan work. Create a separate root to preserve them.",
                ));
            }
        }
        if self.changed("path") {
            let path = self.after["path"].as_str().expect("A root has a path");
            let key = if self.before["sourceKind"] == "local" {
                source::local_directory(&configured, path)?;
                path.to_lowercase()
            } else {
                path.to_owned()
            };
            let mut others =
                db.prepare("SELECT root_path_key FROM catalog_roots WHERE source_id=? AND id<>?")?;
            for other in others.query_map(params![source_id, id], |row| row.get::<_, String>(0))? {
                let other = other?;
                if source::within(&key, &other) || source::within(&other, &key) {
                    return Err(Error::new(
                        "CONFLICT",
                        4,
                        "The catalog root overlaps another root in this source.",
                    ));
                }
            }
        }
        Ok(())
    }

    fn validate_media(
        &self,
        db: &Connection,
        main: &Value,
        document: &Value,
        id: &str,
    ) -> Result<()> {
        if media_snapshot(document, id)? != self.before {
            return Err(media_changed());
        }
        if source::entries(main)?.iter().any(|entry| entry["id"] == id) {
            return Err(Error::new(
                "CONFLICT",
                4,
                "Another source already uses this ID.",
            ));
        }
        let connection_changed = self.before.is_null()
            || self.after.is_null()
            || [
                "url",
                "username",
                "domain",
                "uid",
                "gid",
                "nfsVersion",
                "passive",
            ]
            .iter()
            .any(|field| self.changed(field));
        if connection_changed {
            let has_roots: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM catalog_roots WHERE source_id=?)",
                [id],
                |row| row.get(0),
            )?;
            if has_roots
                || crate::credentials::credential(&format!("StreamPath/media-source/{id}"))?
                    .is_some()
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "This source owns catalog roots or credentials. Use a separate source for a different connection.",
                ));
            }
        }
        Ok(())
    }

    fn apply_media(
        &self,
        root: &Root,
        db: &Connection,
        document: &mut Value,
        id: &str,
    ) -> Result<Edit> {
        self.validate_media(db, &root.read_config()?, document, id)?;
        let rows = document["sources"]
            .as_array_mut()
            .expect("Validated source list");
        if let Some(index) = rows.iter().position(|row| row["id"] == id) {
            if let Some(after) = self.after.as_object() {
                for (key, value) in after {
                    if self.changed(key) {
                        rows[index][key] = value.clone();
                    }
                }
            } else {
                rows.remove(index);
            }
        } else {
            rows.push(self.after.clone());
        }
        if self.after["kind"]
            .as_str()
            .is_some_and(media_sources::server_kind)
        {
            for (field, key) in [
                ("enabled", "server_enabled"),
                ("includeInMainLibrary", "server_main"),
            ] {
                if self.changed(field) {
                    db.execute(
                        "INSERT INTO catalog_preferences(key,value_json) VALUES(?,?)
                         ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json",
                        params![format!("{key}:{id}"), self.after[field].to_string()],
                    )?;
                }
            }
        }
        if self.after.is_null() {
            db.execute(
                "DELETE FROM catalog_preferences WHERE key IN (?,?)",
                params![format!("server_enabled:{id}"), format!("server_main:{id}")],
            )?;
        }
        Ok(Edit {
            before: self.before.clone(),
            after: self.after.clone(),
            result: if self.after.is_null() {
                json!({"id":id,"removed":true})
            } else {
                self.after.clone()
            },
        })
    }

    pub fn apply_source(
        &self,
        root: &Root,
        db: &Connection,
        config: &mut Value,
        offline: bool,
    ) -> Result<Edit> {
        self.check_online(offline)?;
        if let Target::MediaSource(id) = &self.target {
            return self.apply_media(root, db, config, id);
        }
        let Target::Source(id) = &self.target else {
            unreachable!("Expected a source edit")
        };
        self.validate(root, db, config)?;
        if self.before["kind"] == "local" {
            let raw_id = id
                .strip_prefix("local:")
                .expect("Local source IDs are prefixed");
            let entry = config["localRoots"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|entry| entry["rootId"] == raw_id)
                .unwrap();
            for (field, stored) in [
                ("name", "displayName"),
                ("enabled", "enabled"),
                ("path", "path"),
            ] {
                if self.changed(field) {
                    entry[stored] = self.after[field].clone();
                }
            }
        } else {
            let entry = config["profiles"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|entry| entry["profileId"] == *id)
                .unwrap();
            for (field, stored) in [
                ("name", "name"),
                ("url", "serverUrl"),
                ("username", "username"),
            ] {
                if self.changed(field) {
                    entry[stored] = self.after[field].clone();
                }
            }
            if self.changed("enabled") {
                let disabled = config
                    .as_object_mut()
                    .expect("The configuration is an object")
                    .entry("disabledMountedProfileIds")
                    .or_insert_with(|| json!([]))
                    .as_array_mut()
                    .ok_or_else(|| Error::integrity("The disabled WebDAV registry is invalid."))?;
                disabled.retain(|value| value != id);
                if self.after["enabled"] == false {
                    disabled.push(json!(id));
                }
            }
        }
        Ok(Edit {
            before: self.before.clone(),
            after: self.after.clone(),
            result: self.after.clone(),
        })
    }

    pub fn apply_root(&self, root: &Root, db: &Connection, offline: bool) -> Result<Value> {
        let Target::Root(id) = self.target else {
            unreachable!("Expected a root edit")
        };
        self.check_online(offline)?;
        self.validate(root, db, &root.read_config()?)?;
        if self.changed("path") || self.changed("kind") {
            let path = self.after["path"].as_str().expect("A root has a path");
            let key = if self.before["sourceKind"] == "local" {
                path.to_lowercase()
            } else {
                path.to_owned()
            };
            db.execute(
                "UPDATE catalog_roots SET root_path=?,root_path_key=?,media_type=?,scan_generation=scan_generation+1,
                  scan_status='idle',last_success_at=NULL,last_error=NULL WHERE id=?",
                params![path,key,self.after["kind"].as_str(),id],
            )?;
        }
        if self.changed("name") {
            db.execute(
                "UPDATE catalog_roots SET display_name=? WHERE id=?",
                params![self.after["name"].as_str(), id],
            )?;
        }
        if self.changed("enabled") {
            db.execute(
                "INSERT INTO catalog_preferences (key,value_json) VALUES (?,?)
                  ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json",
                params![
                    format!("library_enabled:{id}"),
                    self.after["enabled"].to_string()
                ],
            )?;
        }
        Ok(self.after.clone())
    }
}

fn media_document(root: &Root) -> Result<Value> {
    media_sources::decode_document(Document::MediaSources.read(root)?.as_deref())
}

fn media_snapshot(document: &Value, id: &str) -> Result<Value> {
    media_sources::source_rows(document)
        .iter()
        .find(|row| row["id"] == id)
        .map(media_sources::record)
        .transpose()
        .map(|entry| entry.unwrap_or(Value::Null))
}

fn id_from(identity: &Value) -> &str {
    identity["id"]
        .as_str()
        .expect("The source snapshot includes its ID")
}

fn media_changed() -> Error {
    Error::new(
        "CONFLICT",
        4,
        "The media source changed after this operation was prepared.",
    )
}

fn prepare_media(
    root: &Root,
    db: &Connection,
    main: &Value,
    id: String,
    changes: Value,
    create: bool,
) -> Result<Change> {
    let document = media_document(root)?;
    let before = media_snapshot(&document, &id)?;
    if create != before.is_null() {
        return Err(media_changed());
    }
    let fields = changes
        .as_object()
        .ok_or_else(|| Error::invalid("changes", "Expected media source fields."))?;
    let mut after = if create {
        json!({"id":id})
    } else {
        before.clone()
    };
    for (key, value) in fields {
        if !(matches!(
            key.as_str(),
            "name"
                | "url"
                | "username"
                | "domain"
                | "uid"
                | "gid"
                | "nfsVersion"
                | "passive"
                | "enabled"
                | "readOnly"
                | "writeBack"
                | "localMetadata"
                | "includeInMainLibrary"
        ) || create && key == "kind")
        {
            return Err(Error::invalid(
                "changes",
                "The media source field cannot be edited.",
            ));
        }
        after[key] = value.clone();
    }
    let after = media_sources::record(&after)
        .map_err(|_| Error::invalid("changes", "The media source fields are invalid."))?;
    let change = Change {
        target: Target::MediaSource(id.clone()),
        before,
        after,
    };
    if change.before == change.after {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The requested values already match.",
        ));
    }
    change.validate_media(db, main, &document, &id)?;
    Ok(change)
}

fn root_snapshot(db: &Connection, id: i64) -> Result<Value> {
    let row = db.query_row(
        &format!("SELECT c.source_id,c.source_kind,c.root_path,c.media_type,c.display_name,({ROOT_ENABLED})
          FROM catalog_roots c WHERE c.id=?"),
        [id], |row| Ok(json!({"id":id,"sourceId":row.get::<_,String>(0)?,"sourceKind":row.get::<_,String>(1)?,
            "path":row.get::<_,String>(2)?,"kind":row.get::<_,String>(3)?,"name":row.get::<_,String>(4)?,
            "enabled":row.get::<_,bool>(5)?})),
    ).optional()?.ok_or_else(|| Error::not_found("The catalog root does not exist."))?;
    if !row["sourceKind"].as_str().is_some_and(|kind| {
        matches!(kind, "local" | "webdav") || crate::media_sources::native_kind(kind)
    }) {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "This command supports file-based scan roots.",
        ));
    }
    Ok(row)
}

fn update_common(after: &mut Value, name: Option<&str>, enabled: Option<bool>) -> Result<()> {
    if let Some(name) = name {
        after["name"] = json!(source::nonempty(name, "name")?);
    }
    if let Some(enabled) = enabled {
        after["enabled"] = json!(enabled);
    }
    Ok(())
}

fn decode<T: DeserializeOwned>(payload: Value) -> Result<T> {
    serde_json::from_value(payload)
        .map_err(|_| Error::invalid("payload", "The edit payload contains invalid fields."))
}
