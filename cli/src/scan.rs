use std::{collections::BTreeSet, fs, time::Duration};

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    media_sources,
    protocol::{Error, Response, Result, request_id},
    scan_history::{self, BATCH, BATCH_KIND, Batch, Delta, FileState, KIND, Progress, RootState},
    source::{self, direct_commit, direct_replay},
    store::Root,
    task::{Lease, Spec},
    webdav::Entry as DirectoryEntry,
};

#[derive(Deserialize, Default)]
struct DirectoryExclusions {
    names: Vec<String>,
    exact: bool,
}

#[derive(Serialize)]
struct Entry {
    path: String,
    parent: String,
    key: String,
    name: String,
    kind: &'static str,
}

struct ScanRequest<'a> {
    root_id: i64,
    job_id: &'a str,
    digest: &'a str,
    timeout: Duration,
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
        Sha256::digest(json!({"kind":KIND,"rootId":id}).to_string().as_bytes())
    );
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    if let Some(result) = direct_replay(&db, request, &digest)? {
        return Ok(result);
    }
    if scan_history::is_reverted(&db, request)? {
        return Err(Error::new(
            "CONFLICT",
            4,
            "This scan was reverted. Start a new scan.",
        ));
    }
    let saved = scan_history::latest(&db, request)?;
    let task = Lease::start(
        root,
        &db,
        Spec {
            id: request,
            kind: KIND,
            catalog_root: id,
            limit: None,
            resume,
        },
    )?;
    started();
    let published = saved.as_ref().map_or(0, |(progress, _)| progress.batches);
    let result = run_batches(
        &mut db,
        root,
        &task,
        ScanRequest {
            root_id: id,
            job_id: request,
            digest: &digest,
            timeout,
        },
        saved,
    );
    let result = match result {
        Err(cause) if cause.code != "TASK_CANCELLED" => {
            let progress =
                scan_history::latest(&db, request)?.map_or(0, |(progress, _)| progress.batches);
            if progress > 0
                && (progress > published
                    || !matches!(cause.code.as_ref(), "CONFLICT" | "DATA_BUSY"))
            {
                Err(Error::new(
                    "PARTIAL_FAILURE",
                    10,
                    "The scan stopped with published batches.",
                )
                .with_details(
                    json!({"jobId":request,"publishedBatches":progress,"cause":cause.data()}),
                ))
            } else {
                Err(cause)
            }
        }
        result => result,
    };
    if result.is_err() {
        task.finish(&db, result)
    } else {
        result
    }
}

fn run_batches(
    db: &mut Connection,
    root: &Root,
    task: &Lease<'_>,
    request: ScanRequest<'_>,
    saved: Option<(Progress, Batch)>,
) -> Result<Response> {
    let ScanRequest {
        root_id: id,
        job_id: request,
        digest,
        timeout,
    } = request;
    let mut live = RootState::read(db, id)?;
    if !matches!(live.kind.as_str(), "local" | "webdav") && !media_sources::native_kind(&live.kind)
    {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Select a file-based catalog root. Media server libraries use their directory sync.",
        ));
    }
    if !live.enabled || live.status == "running" {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The catalog root is disabled or still has an active GUI scan.",
        ));
    }
    if live.path.rsplit('/').next().is_some_and(optical_directory) {
        return Err(Error::invalid(
            "root",
            "Choose a root above the disc structure directory.",
        ));
    }
    let config = root.read_config()?;
    let configured = source::find_configured(root, &config, &live.source)?;
    if configured["enabled"] != true {
        return Err(Error::new("CONFLICT", 4, "The media source is disabled."));
    }
    let preference = exclusions_json(db)?;
    let exclusions: DirectoryExclusions = preference
        .as_deref()
        .map(serde_json::from_str)
        .transpose()
        .map_err(|_| Error::integrity("The directory exclusion rules are invalid."))?
        .unwrap_or_default();
    let (prior, mut progress) = match saved {
        Some((progress, batch)) => {
            if live != batch.root {
                return Err(stale_scan());
            }
            (batch.prior_root, progress)
        }
        None => (
            live.clone(),
            Progress {
                job_id: request.to_owned(),
                root_id: id,
                generation: live.next_generation()?,
                state: "running".to_owned(),
                ..Progress::default()
            },
        ),
    };

    let local = live.kind == "local";
    let (entries, visited) = if local {
        discover(&live.path, &live.name, &exclusions, true, |child| {
            task.check()?;
            list_local(&configured, child)
        })?
    } else if live.kind == "webdav" {
        let dav = source::webdav(&config, &live.source, timeout)?;
        discover(&live.path, &live.name, &exclusions, false, |child| {
            task.check()?;
            dav.list(child)
        })?
    } else {
        #[cfg(windows)]
        {
            let storage = crate::native_storage::Storage::open(&configured)?;
            discover(&live.path, &live.name, &exclusions, false, |child| {
                task.check()?;
                storage.list(child)
            })?
        }
        #[cfg(not(windows))]
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Native storage is available on Windows only.",
        ));
    };
    let mut inventory = Sha256::new();
    inventory.update(
        json!({"source":configured,"exclusions":preference,"directories":visited}).to_string(),
    );
    for entry in &entries {
        inventory.update(serde_json::to_vec(entry).expect("Inventory entries are serializable"));
    }
    let inventory = format!("{:x}", inventory.finalize());
    if progress.batches > 0 && progress.inventory != inventory {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The inventory changed after a batch was published.",
        )
        .with_hint("Revert the published group or start a fresh scan."));
    }
    progress.inventory = inventory;
    progress.directories = visited;
    progress.files = entries.len();
    task.check()?;
    task.progress(db, visited, entries.len())?;
    loop {
        task.check()?;
        #[cfg(windows)]
        let _config_gate = root
            .is_gui_owned()
            .then(crate::gui_bridge::config_guard)
            .transpose()?;
        if source::find_configured(root, &root.read_config()?, &live.source)? != configured {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The media source changed during discovery or publication.",
            ));
        }
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if RootState::read(&tx, id)? != live
            || exclusions_json(&tx)? != preference
            || scan_history::is_reverted(&tx, request)?
        {
            return Err(stale_scan());
        }
        tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
        let now = source::utc_millis()?;
        let mut changes = Vec::with_capacity(BATCH);
        let end = (progress.published_files + BATCH).min(entries.len());
        for entry in &entries[progress.published_files..end] {
            changes.push(publish_file(&tx, id, progress.generation, entry, now)?);
        }
        progress.published_files = end;
        let complete = if end == entries.len() {
            let remaining = BATCH - changes.len();
            let unseen = FileState::unseen(&tx, id, progress.generation, remaining + 1)?;
            let complete = unseen.len() <= remaining;
            for before in unseen.into_iter().take(remaining) {
                tx.execute(
                    "UPDATE resources SET availability='missing' WHERE id=?",
                    [before.id],
                )?;
                let after = FileState {
                    availability: "missing".to_owned(),
                    ..before.clone()
                };
                changes.push(Delta {
                    before: Some(before),
                    after,
                });
                progress.newly_missing += 1;
            }
            complete
        } else {
            false
        };
        live.generation = progress.generation;
        if complete {
            live.status = "completed".to_owned();
            live.last_success = Some(now);
            live.last_error = None;
            progress.state = "completed".to_owned();
        }
        live.write_scan_state(&tx, id)?;
        progress.batches += 1;
        let journal = serde_json::to_value(Batch {
            prior_root: prior.clone(),
            root: live.clone(),
            files: changes,
        })
        .map_err(|_| Error::integrity("Could not encode the scan batch."))?;
        let data = serde_json::to_value(&progress)
            .map_err(|_| Error::integrity("Could not encode scan progress."))?;
        let batch_request = if complete {
            request.to_owned()
        } else {
            request_id(None)?
        };
        let result = direct_commit(
            &tx,
            &batch_request,
            digest,
            if complete { KIND } else { BATCH_KIND },
            journal,
            &data,
            &data,
        )?;
        tx.execute(
            "UPDATE cli_jobs SET state=?,result_json=?,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=?",
            params![progress.state,data.to_string(),request],
        )?;
        task.check()?;
        tx.commit()?;
        #[cfg(windows)]
        if root.is_gui_owned()
            && let Some(revision) = result.revision
        {
            crate::gui_bridge::publish_catalog_revision(revision);
        }
        if complete {
            return Ok(result);
        }
    }
}

fn publish_file(
    db: &Connection,
    root_id: i64,
    generation: i64,
    entry: &Entry,
    now: i64,
) -> Result<Delta> {
    let before = FileState::at_key(db, root_id, &entry.key)?;
    let id = db.prepare_cached(
        "INSERT INTO resources (root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,availability,created_at)
         VALUES (?,?,?,?,?,?,?,'present',?)
         ON CONFLICT(root_id,path_key) DO UPDATE SET relative_path=excluded.relative_path,parent_path=excluded.parent_path,
         name=excluded.name,media_kind=excluded.media_kind,last_seen_generation=excluded.last_seen_generation,availability='present'
         RETURNING id",
    )?.query_row(
        params![root_id,entry.path,entry.key,entry.parent,entry.name,entry.kind,generation,now], |row| row.get(0),
    )?;
    let after = FileState {
        id,
        path: entry.path.clone(),
        key: entry.key.clone(),
        parent: entry.parent.clone(),
        name: entry.name.clone(),
        kind: entry.kind.to_owned(),
        generation,
        availability: "present".to_owned(),
    };
    Ok(Delta { before, after })
}

fn exclusions_json(db: &Connection) -> Result<Option<String>> {
    Ok(db
        .query_row(
            "SELECT value_json FROM catalog_preferences WHERE key='directory_exclusions'",
            [],
            |row| row.get(0),
        )
        .optional()?)
}

fn stale_scan() -> Error {
    Error::new(
        "CONFLICT",
        4,
        "The scan root or exclusion rules changed during discovery or publication.",
    )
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

pub(crate) fn linked(metadata: &fs::Metadata) -> bool {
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
