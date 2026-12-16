use std::{collections::BTreeSet, fs, time::Duration};

use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    protocol::{Error, Response, Result},
    source::{self, direct_commit, direct_replay},
    store::{ROOT_ENABLED, Root},
    task::{Lease, Spec},
    webdav::Entry as DirectoryEntry,
};

#[derive(Deserialize, Default)]
struct DirectoryExclusions {
    names: Vec<String>,
    exact: bool,
}

struct Entry {
    path: String,
    parent: String,
    key: String,
    name: String,
    kind: &'static str,
}

pub fn scan(
    root: &Root,
    timeout: Duration,
    id: i64,
    request: &str,
    resume: bool,
    started: impl FnOnce(),
) -> Result<Response> {
    let digest = format!(
        "{:x}",
        Sha256::digest(
            json!({"kind":"library.scan","rootId":id})
                .to_string()
                .as_bytes()
        )
    );
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    if let Some(result) = direct_replay(&db, request, &digest)? {
        return Ok(result);
    }
    let task = Lease::start(
        root,
        &db,
        Spec {
            id: request,
            kind: "library.scan",
            catalog_root: id,
            limit: None,
            resume,
        },
    )?;
    started();
    let result = (|| {
        let (source_id,kind,name,path,generation,status,enabled):(String,String,String,String,i64,String,bool)=db.query_row(
        &format!("SELECT c.source_id,c.source_kind,c.display_name,c.root_path,c.scan_generation,c.scan_status,({ROOT_ENABLED})
        FROM catalog_roots c WHERE c.id=?"),[id],
        |row|Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?,row.get(4)?,row.get(5)?,row.get(6)?))
    ).optional()?.ok_or_else(||Error::not_found("The catalog root does not exist."))?;
        if !matches!(kind.as_str(), "local" | "webdav") {
            return Err(Error::new(
                "UNSUPPORTED",
                2,
                "The independent scanner supports local and WebDAV sources.",
            ));
        }
        if !enabled || status == "running" {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The catalog root is disabled or still has an active GUI scan.",
            ));
        }
        let config = root.read_config()?;
        let configured = source::find(&config, &source_id)?;
        if configured["enabled"] != true {
            return Err(Error::new("CONFLICT", 4, "The media source is disabled."));
        }
        if path.rsplit('/').next().is_some_and(optical_directory) {
            return Err(Error::invalid(
                "root",
                "Choose a root above the disc structure directory.",
            ));
        }
        let preference: Option<String> = db
            .query_row(
                "SELECT value_json FROM catalog_preferences WHERE key='directory_exclusions'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        let exclusions: DirectoryExclusions = preference
            .as_deref()
            .map(serde_json::from_str)
            .transpose()
            .map_err(|_| Error::integrity("The directory exclusion rules are invalid."))?
            .unwrap_or_default();
        let local = kind == "local";
        let (entries, visited) = if local {
            discover(&path, &name, &exclusions, true, |child| {
                task.check()?;
                list_local(&configured, child)
            })?
        } else {
            let dav = source::webdav(&config, &source_id, timeout)?;
            discover(&path, &name, &exclusions, false, |child| {
                task.check()?;
                dav.list(child)
            })?
        };
        task.check()?;
        task.progress(&db, visited, entries.len())?;
        let next = generation
            .checked_add(1)
            .ok_or_else(|| Error::integrity("The scan generation is exhausted."))?;
        let now = source::utc_millis()?;
        #[cfg(windows)]
        let _config_gate = if root.is_gui_owned() {
            let gate = crate::gui_bridge::config_guard()?;
            if source::find(&root.read_config()?, &source_id)? != configured {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The media source changed during discovery.",
                ));
            }
            Some(gate)
        } else {
            None
        };
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let unchanged: bool = tx.query_row(
            &format!("SELECT EXISTS(SELECT 1 FROM catalog_roots c WHERE id=? AND
              source_id=? AND root_path=? AND scan_generation=? AND scan_status=? AND ({ROOT_ENABLED}))"),
            params![id, source_id, path, generation, status],
            |row| row.get(0),
        )?;
        if !unchanged {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The scan root changed during discovery.",
            ));
        }
        tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
        {
            let mut record=tx.prepare(
            "INSERT INTO resources (
             root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,availability,created_at
             ) VALUES (?,?,?,?,?,?,?,'present',?)
             ON CONFLICT(root_id,path_key) DO UPDATE SET
             relative_path=excluded.relative_path,parent_path=excluded.parent_path,name=excluded.name,
             media_kind=excluded.media_kind,last_seen_generation=excluded.last_seen_generation,availability='present'"
        )?;
            for entry in &entries {
                record.execute(params![
                    id,
                    entry.path,
                    entry.key,
                    entry.parent,
                    entry.name,
                    entry.kind,
                    next,
                    now
                ])?;
            }
        }
        task.check()?;
        let missing=tx.execute(
        "UPDATE resources SET availability='missing' WHERE root_id=? AND last_seen_generation<>? AND availability='present'",
        params![id,next],
    )?;
        tx.execute(
        "UPDATE catalog_roots SET scan_generation=?,scan_status='completed',last_success_at=?,last_error=NULL WHERE id=?",
        params![next,now,id],
    )?;
        let data = json!({"jobId":request,"rootId":id,"generation":next,"directories":visited,"files":entries.len(),"newlyMissing":missing,"state":"completed"});
        let result = direct_commit(
            &tx,
            request,
            &digest,
            "library.scan",
            json!({"rootId":id,"generation":generation}),
            &data,
            &data,
        )?;
        task.check()?;
        tx.commit()?;
        Ok(result)
    })();
    task.finish(&db, result)
}

fn discover(
    root_path: &str,
    root_name: &str,
    exclusions: &DirectoryExclusions,
    local: bool,
    list: impl Fn(&str) -> Result<Vec<DirectoryEntry>>,
) -> Result<(Vec<Entry>, usize)> {
    let mut queue = vec![root_path.to_owned()];
    let mut entries = Vec::new();
    let mut keys = BTreeSet::new();
    let mut visited = 0;
    while let Some(path) = queue.pop() {
        if path.split('/').any(|part| excludes(part, exclusions)) {
            continue;
        }
        let mut children = list(&path)?;
        visited += 1;
        if children
            .iter()
            .any(|entry| entry.directory && entry.name.eq_ignore_ascii_case("video_ts"))
        {
            if path == root_path {
                return Err(Error::invalid(
                    "root",
                    "Select a directory above the DVD folder.",
                ));
            }
            continue;
        }
        if children
            .iter()
            .any(|entry| entry.directory && entry.name.eq_ignore_ascii_case("bdmv"))
        {
            let (parent, name) = path
                .rsplit_once('/')
                .unwrap_or(("", if path.is_empty() { root_name } else { &path }));
            push_entry(&mut entries, &mut keys, &path, parent, name, "bdmv", local)?;
            continue;
        }
        children.sort_by(|first, second| first.name.cmp(&second.name));
        for DirectoryEntry {
            name,
            directory: dir,
        } in children
        {
            if dir && (optical_directory(&name) || excludes(&name, exclusions)) {
                continue;
            }
            let child = if path.is_empty() {
                name.clone()
            } else {
                format!("{path}/{name}")
            };
            source::logical_path(&child)?;
            if dir {
                queue.push(child);
            } else if let Some(kind) = media_kind(&name, local) {
                push_entry(&mut entries, &mut keys, &child, &path, &name, kind, local)?;
            }
        }
    }
    Ok((entries, visited))
}

fn list_local(source: &Value, path: &str) -> Result<Vec<DirectoryEntry>> {
    let physical = source::local_directory(source, path)?;
    let mut children = Vec::new();
    for child in fs::read_dir(&physical)? {
        let child = child?;
        let name = child
            .file_name()
            .into_string()
            .map_err(|_| Error::integrity("A media filename is not valid Unicode."))?;
        let metadata = fs::symlink_metadata(child.path())?;
        if linked(&metadata) {
            return Err(Error::new(
                "UNSUPPORTED",
                2,
                "The source contains a symbolic link or reparse point.",
            )
            .with_details(json!({"sourceRelativeDirectory":path,"entry":name})));
        }
        if metadata.is_dir() || metadata.is_file() {
            children.push(DirectoryEntry {
                name,
                directory: metadata.is_dir(),
            });
        }
    }
    Ok(children)
}

fn push_entry(
    entries: &mut Vec<Entry>,
    keys: &mut BTreeSet<String>,
    path: &str,
    parent: &str,
    name: &str,
    kind: &'static str,
    local: bool,
) -> Result<()> {
    let key = if local {
        path.to_lowercase()
    } else {
        path.to_owned()
    };
    if !keys.insert(key.clone()) {
        return Err(
            Error::integrity("Two paths have the same catalog identity.")
                .with_details(json!({"path":path})),
        );
    }
    entries.push(Entry {
        path: path.to_owned(),
        parent: parent.to_owned(),
        key,
        name: name.to_owned(),
        kind,
    });
    Ok(())
}

fn media_kind(name: &str, local: bool) -> Option<&'static str> {
    let extension = name.rsplit_once('.')?.1.to_ascii_lowercase();
    match extension.as_str() {
        "iso" => Some("iso"),
        "strm" if !local => Some("strm"),
        "mp4" | "mkv" | "avi" | "mov" | "wmv" | "flv" | "webm" | "ts" | "m2ts" | "rmvb" | "mpg"
        | "mpeg" | "3gp" => Some("video"),
        _ => None,
    }
}

fn optical_directory(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "bdmv" | "certificate" | "video_ts"
    )
}

fn excludes(name: &str, exclusions: &DirectoryExclusions) -> bool {
    if exclusions.names.iter().any(|value| {
        if exclusions.exact {
            name == value
        } else {
            name.contains(value)
        }
    }) {
        return true;
    }
    let normalized: String = name
        .chars()
        .map(|ch| match ch {
            '\u{3000}' => ' ',
            '\u{ff01}'..='\u{ff5e}' => char::from_u32(ch as u32 - 0xfee0).unwrap(),
            _ => ch,
        })
        .collect();
    let name =
        normalized.trim_matches(|ch: char| ch.is_whitespace() || "《》[](){}「」『』".contains(ch));
    matches!(
        name.to_ascii_lowercase().as_str(),
        "scan" | "scans" | "cd" | "cds"
    )
}

fn linked(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        metadata.file_attributes() & 0x400 != 0
    }
    #[cfg(not(windows))]
    {
        metadata.file_type().is_symlink()
    }
}

pub fn stats(root: &Root, timeout: Duration) -> Result<Response> {
    let db = root.catalog(timeout)?;
    let (roots,resources,present,matched,pending)=db.query_row(
        "SELECT (SELECT count(*) FROM catalog_roots),count(*),
         count(CASE WHEN availability='present' THEN 1 END),
         count(CASE WHEN availability='present' AND work_id IS NOT NULL THEN 1 END),
         count(CASE WHEN availability='present' AND (work_id IS NULL OR review_required=1) THEN 1 END)
         FROM resources",
        [],
        |row|Ok((row.get::<_,i64>(0)?,row.get::<_,i64>(1)?,row.get::<_,i64>(2)?,row.get::<_,i64>(3)?,row.get::<_,i64>(4)?))
    )?;
    Ok(Response {
        revision: crate::store::revision(&db)?,
        ..Response::item(json!({
            "roots":roots,"resources":resources,"available":present,"missing":resources-present,
            "matched":matched,"pending":pending,
        }))
    })
}
