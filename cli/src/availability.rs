use std::{
    collections::HashMap,
    time::{Duration, Instant},
};

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};

use crate::{
    media_server::Account,
    media_sources,
    protocol::{Error, Result},
    source,
    store::{LIBRARY_MEMBERSHIP_ENABLED, ROOT_ENABLED, Root},
};

pub struct Probe<'a> {
    root: &'a Root,
    config: Value,
    deadline: Instant,
    observed: HashMap<i64, Value>,
}

impl<'a> Probe<'a> {
    pub fn new(root: &'a Root, timeout: Duration) -> Result<Self> {
        Ok(Self {
            root,
            config: root.read_config()?,
            deadline: Instant::now() + timeout,
            observed: HashMap::new(),
        })
    }

    pub fn resource(&mut self, db: &Connection, id: i64) -> Result<Value> {
        if let Some(result) = self.observed.get(&id) {
            return Ok(result.clone());
        }
        let row = db
            .query_row(
                &format!(
                    "SELECT c.source_id,c.source_kind,r.relative_path,r.media_kind,
                    ({ROOT_ENABLED}) AND ({LIBRARY_MEMBERSHIP_ENABLED})
             FROM resources r JOIN catalog_roots c ON c.id=r.root_id WHERE r.id=?"
                ),
                [id],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, bool>(4)?,
                    ))
                },
            )
            .optional()?;
        let observed = if let Some((source, kind, path, media, enabled)) = row {
            if enabled {
                match self.check(db, id, (&source, &kind, &path, &media)) {
                    Ok(status) => json!({"status":status}),
                    Err(error) => {
                        json!({"status":if error.code=="NOT_FOUND" {"missing"} else {"unknown"},"code":error.code})
                    }
                }
            } else {
                json!({"status":"disabled"})
            }
        } else {
            json!({"status":"missing"})
        };
        self.observed.insert(id, observed.clone());
        Ok(observed)
    }

    fn check(
        &self,
        db: &Connection,
        id: i64,
        (source_id, kind, path, media): (&str, &str, &str, &str),
    ) -> Result<&'static str> {
        let timeout = self.deadline.saturating_duration_since(Instant::now());
        if timeout.is_zero() {
            return Err(Error::new(
                "TIMEOUT",
                5,
                "The live probe exceeded its time budget.",
            ));
        }
        let source = source::find_configured(self.root, &self.config, source_id).map_err(|e| {
            if e.code == "NOT_FOUND" {
                Error::new("SOURCE_NOT_CONFIGURED", 4, e.message)
            } else {
                e
            }
        })?;
        if source["enabled"] == false {
            return Ok("disabled");
        }
        let present = if media_sources::server_kind(kind) {
            let account = Account::connect(&source, timeout)?;
            let identity: Option<String> = db
                .query_row(
                    "SELECT json_extract(value_json,'$') FROM catalog_preferences WHERE key=?",
                    [format!("server_identity:{source_id}")],
                    |row| row.get(0),
                )
                .optional()?;
            if identity.is_none() || identity != account.identity() {
                return Ok("accountMismatch");
            }
            let item = db.query_row(
                "SELECT item_id,media_source_id FROM server_items WHERE source_id=? AND resource_id=?",
                params![source_id,id], |row| Ok((row.get::<_,String>(0)?,row.get::<_,String>(1)?)),
            ).optional()?;
            let Some((item, version)) = item else {
                return Ok("missing");
            };
            account.verify_item(&item, &version)?;
            true
        } else {
            if source::logical_path(path)? != path {
                return Err(Error::integrity("The saved resource path is invalid."));
            }
            let (parent, name, directory) = if media == "bdmv" {
                (path, "BDMV", true)
            } else {
                let (parent, name) = path.rsplit_once('/').unwrap_or(("", path));
                (parent, name, false)
            };
            if kind == "local" {
                let directory_path = source::local_directory(&source, parent)?;
                let metadata = std::fs::symlink_metadata(directory_path.join(name))?;
                if crate::scan::linked(&metadata) {
                    return Err(Error::new(
                        "UNSUPPORTED",
                        2,
                        "The resource is a symbolic link or reparse point.",
                    ));
                }
                if directory {
                    metadata.is_dir()
                } else {
                    metadata.is_file()
                }
            } else if kind == "webdav" {
                source::webdav(&self.config, source_id, timeout)?
                    .list(parent)?
                    .iter()
                    .any(|entry| {
                        entry.directory == directory
                            && (entry.name == name
                                || directory && entry.name.eq_ignore_ascii_case(name))
                    })
            } else {
                #[cfg(windows)]
                {
                    crate::native_storage::Storage::open(&source)?
                        .list(parent)?
                        .iter()
                        .any(|entry| {
                            entry.directory == directory
                                && (entry.name == name
                                    || (directory || kind == "smb")
                                        && entry.name.eq_ignore_ascii_case(name))
                        })
                }
                #[cfg(not(windows))]
                return Err(Error::new(
                    "UNSUPPORTED",
                    2,
                    "Native storage requires Windows.",
                ));
            }
        };
        Ok(if present { "available" } else { "missing" })
    }
}

pub fn playlist_entry(
    db: &Connection,
    probe: &mut Probe<'_>,
    playlist: &str,
    entry: &Value,
) -> Result<Value> {
    let id = entry["entryId"].as_str().expect("Playlist row has an ID");
    let mut query = db.prepare(
        "SELECT r.id FROM film_playlist_items i JOIN film_playlists p ON p.id=i.playlist_id
         JOIN resources r ON 1=1 JOIN catalog_roots c ON c.id=r.root_id
         WHERE i.playlist_id=?1 AND i.id=?2
           AND c.source_id=COALESCE(json_extract(i.display_json,'$.crossSource.id'),p.source_id)
           AND CASE
             WHEN json_extract(i.display_json,'$.crossSource.pinnedResourceId') IS NOT NULL
             THEN r.id=json_extract(i.display_json,'$.crossSource.pinnedResourceId')
               AND r.root_id=json_extract(i.display_json,'$.crossSource.pinnedRootId')
             WHEN i.pinned_path IS NOT NULL THEN r.relative_path=i.pinned_path
             WHEN i.server_item_id IS NOT NULL THEN EXISTS(SELECT 1 FROM server_items si
                  WHERE si.source_id=c.source_id AND si.item_id=i.server_item_id AND si.resource_id=r.id)
             ELSE r.work_id=i.work_id AND r.season_number IS i.season_number
                 AND r.episode_number IS i.episode_number AND r.extra_status<>'extra'
           END
         ORDER BY r.availability='present' DESC,r.id",
    )?;
    let (source_id, expected): (String, Option<String>) = db.query_row(
        "SELECT COALESCE(json_extract(i.display_json,'$.crossSource.id'),p.source_id),
                COALESCE(json_extract(i.display_json,'$.crossSource.serverIdentity'),p.server_identity)
         FROM film_playlist_items i JOIN film_playlists p ON p.id=i.playlist_id WHERE i.playlist_id=? AND i.id=?",
        params![playlist,id], |row| Ok((row.get(0)?,row.get(1)?)),
    )?;
    if let Some(expected) = expected {
        let current: Option<String> = db
            .query_row(
                "SELECT json_extract(value_json,'$') FROM catalog_preferences WHERE key=?",
                [format!("server_identity:{source_id}")],
                |row| row.get(0),
            )
            .optional()?;
        if current.as_deref() != Some(&expected) {
            return Ok(json!({"status":"accountMismatch"}));
        }
    }
    let mut best = json!({"status":"missing"});
    for resource in query.query_map(params![playlist, id], |row| row.get::<_, i64>(0))? {
        let resource = resource?;
        let mut result = probe.resource(db, resource)?;
        result["resourceId"] = json!(resource);
        match result["status"].as_str().expect("Probe returns a status") {
            "available" => return Ok(result),
            "unknown" | "accountMismatch" => best = result,
            _ if best["status"] == "missing" => best = result,
            _ => {}
        }
    }
    Ok(best)
}
