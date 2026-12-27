use std::{
    fs,
    io::{self, BufReader, Read, Write},
    path::{Path, PathBuf},
    time::Duration,
};

use rusqlite::{Connection, OpenFlags, OptionalExtension, backup::Backup, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use zip::{CompressionMethod, ZipArchive, ZipWriter, write::SimpleFileOptions};

use crate::{
    config_tx::{Document, Swap, has_legacy_secrets, prepare_swap},
    protocol::{Error, Response, Result, request_id},
    store::{CONFIG_LIMIT, Root, catalog_version, config_version, read_bounded, revision},
};

const CATALOG_LIMIT: u64 = 16 * 1024 * 1024 * 1024;
const MANIFEST_LIMIT: u64 = 64 * 1024;
const CATALOG: &str = "catalog.db";
const CONFIG: &str = "config.json";
const MEDIA: &str = "media_sources.json";
const ARCHIVE_LIMIT: u64 = CATALOG_LIMIT + 2 * CONFIG_LIMIT + MANIFEST_LIMIT + 65536;
const MANIFEST: &str = "manifest.json";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Manifest {
    format_version: u32,
    root_id: String,
    revision: i64,
    catalog_version: i64,
    config_version: i64,
    catalog: Member,
    configuration: Member,
    #[serde(skip_serializing_if = "Option::is_none")]
    media_sources: Option<Member>,
}

fn scope(has_media_snapshot: bool) -> &'static [&'static str] {
    if has_media_snapshot {
        &["filmCatalog", "mainConfig", "mediaSources"]
    } else {
        &["filmCatalog", "mainConfig"]
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Member {
    bytes: u64,
    sha256: String,
}

struct Scratch(PathBuf);

impl Scratch {
    fn beside(path: &Path) -> Result<Self> {
        let path = std::path::absolute(path)?;
        let parent = path
            .parent()
            .ok_or_else(|| Error::invalid("file", "The backup path has no parent directory."))?;
        let dir = parent.join(format!(".streampath-backup-{}", request_id(None)?));
        fs::create_dir(&dir)?;
        Ok(Self(dir))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub fn create(root: &Root, timeout: Duration, output: &Path) -> Result<Response> {
    create_checked(root, timeout, output, None)
}

pub(crate) fn create_checked(
    root: &Root,
    timeout: Duration,
    output: &Path,
    verify: Option<&dyn Fn() -> Result<()>>,
) -> Result<Response> {
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    write_archive(root, &mut db, output, false, verify)
}

fn write_archive(
    root: &Root,
    db: &mut Connection,
    output: &Path,
    checkpoint: bool,
    verify: Option<&dyn Fn() -> Result<()>>,
) -> Result<Response> {
    #[cfg(windows)]
    let guard = root
        .is_gui_owned()
        .then(crate::gui_bridge::config_guard)
        .transpose()?;
    if let Some(verify) = verify {
        verify()?;
    }
    if checkpoint {
        fs::create_dir_all(output.parent().expect("checkpoint directory"))?;
    }
    if output.exists() {
        return Err(Error::new("CONFLICT", 4, "Choose a new backup file."));
    }
    let scratch = Scratch::beside(output)?;
    let catalog = scratch.0.join(CATALOG);
    let mut local = Connection::open(&catalog)?;
    let view = db.transaction()?;
    let head =
        revision(&view)?.ok_or_else(|| Error::integrity("The catalog revision is missing."))?;
    let catalog_version = catalog_version(&view)?;
    let config = read_bounded(&root.config_path(), CONFIG_LIMIT)?;
    let parsed = serde_json::from_slice(config.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&config))
        .map_err(|_| Error::integrity("The backup configuration is invalid."))?;
    let config_version = config_version(&parsed)?;
    if parsed["credentialStorageMode"] != "windowsCredential" || has_legacy_secrets(&parsed) {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "Move legacy plaintext credentials to Windows Credential Manager before creating a backup.",
        ));
    }
    let media = Document::MediaSources.read(root)?;
    crate::media_sources::decode_document(media.as_deref())?;
    let marker = root.marker()?;
    let id = marker["rootId"]
        .as_str()
        .ok_or_else(|| Error::integrity("The root identity is missing."))?;
    {
        let snapshot = Backup::new(&view, &mut local)?;
        snapshot.run_to_completion(128, Duration::from_millis(2), None)?;
    }
    view.commit()?;
    #[cfg(windows)]
    drop(guard);
    sqlite_integrity(&local)?;
    drop(local);
    if fs::metadata(&catalog)?.len() > CATALOG_LIMIT {
        return Err(Error::invalid(
            "file",
            "The catalog exceeds the backup size limit.",
        ));
    }
    let manifest = Manifest {
        format_version: 2,
        root_id: id.to_owned(),
        revision: head,
        catalog_version,
        config_version,
        catalog: member(fs::File::open(&catalog)?)?,
        configuration: member(config.as_slice())?,
        media_sources: media
            .as_ref()
            .map(|raw| member(raw.as_bytes()))
            .transpose()?,
    };
    let package = scratch.0.join("backup.zip");
    let file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&package)?;
    let mut backup = ZipWriter::new(file);
    let options = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Stored)
        .large_file(true);
    backup.start_file(MANIFEST, options).map_err(zip_error)?;
    serde_json::to_writer(&mut backup, &manifest)
        .map_err(|_| Error::integrity("Could not write the backup manifest."))?;
    backup.start_file(CONFIG, options).map_err(zip_error)?;
    backup.write_all(&config)?;
    if let Some(raw) = media {
        backup.start_file(MEDIA, options).map_err(zip_error)?;
        backup.write_all(raw.as_bytes())?;
    }
    backup.start_file(CATALOG, options).map_err(zip_error)?;
    std::io::copy(&mut BufReader::new(fs::File::open(catalog)?), &mut backup)?;
    backup.finish().map_err(zip_error)?.sync_all()?;
    publish(&package, output)?;
    Ok(Response {
        revision: Some(head),
        ..Response::item(json!({
            "path":crate::store::shown_path(&std::path::absolute(output)?),"rootId":id,"revision":head,
            "included":scope(true),"credentialsIncluded":false,
        }))
    })
}

pub fn verify(path: &Path) -> Result<Response> {
    let scratch = Scratch::beside(path)?;
    let manifest = extract(path, &scratch)?;
    Ok(Response {
        revision: Some(manifest.revision),
        ..Response::item(json!({
            "verified":true,"revision":manifest.revision,"rootId":manifest.root_id,"catalogVersion":manifest.catalog_version,
            "configVersion":manifest.config_version,"included":scope(manifest.format_version == 2),
        }))
    })
}

fn extract(path: &Path, scratch: &Scratch) -> Result<Manifest> {
    let file = fs::File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file)).map_err(zip_error)?;
    let mut manifest_bytes = Vec::new();
    bounded(&mut zip, MANIFEST, MANIFEST_LIMIT)?
        .read_to_end(&mut manifest_bytes)
        .map_err(archive_read_error)?;
    let manifest: Manifest = serde_json::from_slice(&manifest_bytes)
        .map_err(|_| Error::integrity("The backup manifest is invalid."))?;
    if !matches!(manifest.format_version, 1 | 2)
        || manifest.format_version == 1 && manifest.media_sources.is_some()
        || manifest.catalog_version != 20
        || manifest.config_version != 6
    {
        return Err(Error::new(
            "INCOMPATIBLE_SCHEMA",
            8,
            "The backup format or data schema is not supported.",
        ));
    }
    let mut names = vec![MANIFEST, CONFIG, CATALOG];
    if manifest.media_sources.is_some() {
        names.push(MEDIA);
    }
    if zip.len() != names.len() {
        return Err(Error::integrity(
            "The backup contains an unexpected number of entries.",
        ));
    }
    for name in names {
        let entry = zip.by_name(name).map_err(zip_error)?;
        if !entry.is_file() || entry.compression() != CompressionMethod::Stored {
            return Err(Error::integrity(
                "The backup contains an unexpected entry type.",
            ));
        }
    }
    if let Some(expected) = &manifest.media_sources {
        let mut raw = String::new();
        bounded(&mut zip, MEDIA, CONFIG_LIMIT)?
            .read_to_string(&mut raw)
            .map_err(archive_read_error)?;
        check_member(expected, member(raw.as_bytes())?)?;
        crate::media_sources::decode_document(Some(&raw))?;
        crate::store::create_file(&scratch.0.join(MEDIA), raw.as_bytes())?;
    }
    let mut config = Vec::new();
    bounded(&mut zip, CONFIG, CONFIG_LIMIT)?
        .read_to_end(&mut config)
        .map_err(archive_read_error)?;
    check_member(&manifest.configuration, member(config.as_slice())?)?;
    let decoded: serde_json::Value =
        serde_json::from_slice(config.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&config))
            .map_err(|_| Error::integrity("The backup configuration is invalid."))?;
    if config_version(&decoded)? != manifest.config_version || has_legacy_secrets(&decoded) {
        return Err(Error::integrity(
            "The configuration does not match the backup manifest.",
        ));
    }
    crate::store::create_file(&scratch.0.join(CONFIG), &config)?;
    let catalog = scratch.0.join(CATALOG);
    {
        let mut output = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&catalog)?;
        let mut entry = bounded(&mut zip, CATALOG, CATALOG_LIMIT)?;
        io::copy(&mut entry, &mut output).map_err(archive_read_error)?;
    }
    check_member(&manifest.catalog, member(fs::File::open(&catalog)?)?)?;
    let db = Connection::open_with_flags(catalog, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    db.pragma_update(None, "trusted_schema", false)?;
    sqlite_integrity(&db)?;
    if catalog_version(&db)? != manifest.catalog_version
        || revision(&db)? != Some(manifest.revision)
    {
        return Err(Error::integrity(
            "The catalog does not match the backup manifest.",
        ));
    }
    Ok(manifest)
}

fn bounded<'a>(
    archive: &'a mut ZipArchive<BufReader<fs::File>>,
    name: &str,
    limit: u64,
) -> Result<impl Read + 'a> {
    let file = archive.by_name(name).map_err(zip_error)?;
    if file.size() > limit {
        return Err(Error::integrity("A backup entry exceeds its maximum size."));
    }
    Ok(file.take(limit + 1))
}

fn sqlite_integrity(db: &Connection) -> Result<()> {
    let ok: String = db.query_row("PRAGMA integrity_check(1)", [], |row| row.get(0))?;
    let foreign_keys: i64 =
        db.query_row("SELECT count(*) FROM pragma_foreign_key_check", [], |row| {
            row.get(0)
        })?;
    if ok != "ok" || foreign_keys != 0 {
        return Err(Error::integrity(
            "The backup catalog failed integrity or foreign key validation.",
        ));
    }
    Ok(())
}

fn member(mut source: impl Read) -> Result<Member> {
    let mut digest = Sha256::new();
    let mut bytes = 0;
    let mut buffer = [0u8; 32 * 1024];
    loop {
        let read = source.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        digest.update(&buffer[..read]);
        bytes += read as u64;
    }
    Ok(Member {
        bytes,
        sha256: format!("{:x}", digest.finalize()),
    })
}

fn check_member(expected: &Member, actual: Member) -> Result<()> {
    if expected.bytes != actual.bytes || expected.sha256 != actual.sha256 {
        return Err(Error::integrity(
            "A backup entry differs from its manifest checksum.",
        ));
    }
    Ok(())
}

fn zip_error(_error: zip::result::ZipError) -> Error {
    Error::integrity("The backup ZIP could not be read or written.")
}

fn archive_read_error(error: io::Error) -> Error {
    match error.kind() {
        io::ErrorKind::InvalidData | io::ErrorKind::UnexpectedEof => {
            Error::integrity("A backup ZIP entry is corrupt or incomplete.")
        }
        _ => error.into(),
    }
}

fn publish(source: &Path, target: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Storage::FileSystem::{MOVEFILE_WRITE_THROUGH, MoveFileExW};
        let full = std::path::absolute(target)?;
        let wide = |path: &Path| {
            path.as_os_str()
                .encode_wide()
                .chain(std::iter::once(0))
                .collect::<Vec<_>>()
        };
        if unsafe {
            MoveFileExW(
                wide(source).as_ptr(),
                wide(&full).as_ptr(),
                MOVEFILE_WRITE_THROUGH,
            )
        } == 0
        {
            return Err(std::io::Error::last_os_error().into());
        }
    }
    #[cfg(not(windows))]
    fs::hard_link(source, target)?;
    Ok(())
}

#[derive(Serialize, Deserialize)]
struct RestorePlan {
    archive: PathBuf,
    archive_sha256: String,
    root_id: String,
    base_revision: i64,
    snapshot_revision: i64,
    current_config_sha256: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    current_media_sha256: Option<String>,
    expires_at: i64,
}

pub fn checkpoint(root: &Root, timeout: Duration, name: &str) -> Result<Response> {
    checkpoint_checked(root, timeout, name, None)
}

pub(crate) fn checkpoint_checked(
    root: &Root,
    timeout: Duration,
    name: &str,
    verify: Option<&dyn Fn() -> Result<()>>,
) -> Result<Response> {
    if name.is_empty()
        || name.len() > 80
        || !name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    {
        return Err(Error::invalid(
            "name",
            "Use letters, digits, hyphens or underscores for the checkpoint name.",
        ));
    }
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let destination = root.control().join("checkpoints");
    write_archive(
        root,
        &mut db,
        &destination.join(format!("{name}-{}.zip", request_id(None)?)),
        true,
        verify,
    )
}

pub fn plan_restore(
    root: &Root,
    timeout: Duration,
    archive: &Path,
    dry_run: bool,
) -> Result<Response> {
    plan_restore_checked(root, timeout, archive, dry_run, false, None)
}

pub(crate) fn plan_restore_checked(
    root: &Root,
    timeout: Duration,
    archive: &Path,
    dry_run: bool,
    guarded: bool,
    verify: crate::history::PlanCheck<'_>,
) -> Result<Response> {
    let archive = std::path::absolute(archive)?;
    let scratch = Scratch::beside(&root.control().join("restore"))?;
    let (snapshot, checksum) = inspect_bundle(&archive, &scratch)?;
    if guarded {
        same_mcp_policy(root, &scratch)?;
    }
    let id = root.marker()?["rootId"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| Error::integrity("The instance marker has no root ID."))?;
    if snapshot.root_id != id {
        return Err(Error::new(
            "CONFLICT",
            4,
            "Restore requires an archive of this data root.",
        ));
    }
    let prepare = |db: &Connection| {
        let base_revision =
            revision(db)?.ok_or_else(|| Error::integrity("The catalog revision is missing."))?;
        let expires_at = db.query_row("SELECT unixepoch()+86400", [], |row| row.get(0))?;
        Ok::<_, Error>(RestorePlan {
            archive,
            archive_sha256: checksum,
            root_id: id,
            base_revision,
            snapshot_revision: snapshot.revision,
            current_config_sha256: member(fs::File::open(root.config_path())?)?.sha256,
            current_media_sha256: if snapshot.format_version == 2 {
                Some(media_checksum(
                    Document::MediaSources.read(root)?.as_deref(),
                )?)
            } else {
                None
            },
            expires_at,
        })
    };
    if dry_run {
        let db = root.catalog(timeout)?;
        return Ok(restore_preview(None, &prepare(&db)?, None, "validated"));
    }
    let (_owner, db) = root.writable_catalog(timeout)?;
    let plan = prepare(&db)?;
    if let Some(verify) = verify {
        verify(&restore_preview(None, &plan, None, "validated"))?;
    }
    let plan_id = request_id(None)?;
    let body = serde_json::to_string(&plan)
        .map_err(|_| Error::integrity("Could not encode the restore plan."))?;
    let digest = member(body.as_bytes())?.sha256;
    db.execute(
        "INSERT INTO cli_plans(plan_id,kind,body_json,created_at,expires_at) VALUES (?,'backup.restore',?,unixepoch(),?)",
        params![plan_id,body,plan.expires_at],
    )?;
    Ok(restore_preview(
        Some(&plan_id),
        &plan,
        Some(&digest),
        "planned",
    ))
}

pub fn get_plan(root: &Root, timeout: Duration, id: &str) -> Result<Option<Response>> {
    let db = root.catalog(timeout)?;
    if revision(&db)?.is_none() {
        return Ok(None);
    }
    let Some((raw, applied)) = load_plan(&db, id)? else {
        return Ok(None);
    };
    let plan =
        serde_json::from_str(&raw).map_err(|_| Error::integrity("The restore plan is invalid."))?;
    let digest = member(raw.as_bytes())?.sha256;
    let mut result = restore_preview(Some(id), &plan, Some(&digest), "planned");
    result.data["appliedRevision"] = json!(applied);
    Ok(Some(result))
}

pub fn apply_plan(
    root: &Root,
    timeout: Duration,
    id: &str,
    confirm: Option<&str>,
    request: &str,
) -> Result<Option<Response>> {
    apply_plan_checked(root, timeout, id, confirm, request, false)
}

pub(crate) fn apply_plan_checked(
    root: &Root,
    timeout: Duration,
    id: &str,
    confirm: Option<&str>,
    request: &str,
    guarded: bool,
) -> Result<Option<Response>> {
    let inspection = root.catalog(timeout)?;
    if revision(&inspection)?.is_none() || load_plan(&inspection, id)?.is_none() {
        return Ok(None);
    }
    drop(inspection);
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let (raw, applied) =
        load_plan(&db, id)?.ok_or_else(|| Error::not_found("The restore plan does not exist."))?;
    let digest = member(raw.as_bytes())?.sha256;
    let input_hash = member(format!("{id}:{digest}").as_bytes())?.sha256;
    if let Some(result) = crate::source::direct_replay(&db, request, &input_hash)? {
        return Ok(Some(result));
    }
    if let Some(applied) = applied {
        let (commit, result): (String, String) = db.query_row(
            "SELECT commit_id,result_json FROM cli_commits WHERE revision=?",
            [applied],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let data = serde_json::from_str(&result)
            .map_err(|_| Error::integrity("The restore receipt is invalid."))?;
        return Ok(Some(Response {
            revision: Some(applied),
            commit_id: Some(commit),
            status: "committed",
            gui_sync: "offline",
            ..Response::item(data)
        }));
    }
    if confirm != Some(digest.as_str()) {
        return Err(Error::new(
            "CONFIRMATION_REQUIRED",
            7,
            "Review and confirm the restore plan.",
        ));
    }
    let plan: RestorePlan =
        serde_json::from_str(&raw).map_err(|_| Error::integrity("The restore plan is invalid."))?;
    let now: i64 = db.query_row("SELECT unixepoch()", [], |row| row.get(0))?;
    if now >= plan.expires_at
        || revision(&db)? != Some(plan.base_revision)
        || root.marker()?["rootId"] != plan.root_id
    {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The restore plan expired or the root changed.",
        ));
    }
    let before = read_bounded(&root.config_path(), CONFIG_LIMIT)?;
    if member(before.as_slice())?.sha256 != plan.current_config_sha256 {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The configuration changed after restore was planned.",
        ));
    }
    let media_before = if let Some(expected) = &plan.current_media_sha256 {
        let before = Document::MediaSources.read(root)?;
        if media_checksum(before.as_deref())? != *expected {
            return Err(Error::new(
                "CONFLICT",
                4,
                "Media sources changed after restore was planned.",
            ));
        }
        before
    } else {
        None
    };
    let scratch = Scratch::beside(&root.control().join("restore"))?;
    let (manifest, actual) = inspect_bundle(&plan.archive, &scratch)?;
    if actual != plan.archive_sha256
        || manifest.root_id != plan.root_id
        || manifest.revision != plan.snapshot_revision
    {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The backup changed after restore was planned.",
        ));
    }
    if guarded {
        same_mcp_policy(root, &scratch)?;
    }
    let commit = request_id(None)?;
    let before_archive = root
        .control()
        .join("checkpoints")
        .join(format!("before-restore-{commit}.zip"));
    fs::create_dir_all(before_archive.parent().unwrap())?;
    write_archive(root, &mut db, &before_archive, false, None)?;
    let old = String::from_utf8(before)
        .map_err(|_| Error::integrity("The current configuration is not UTF-8."))?;
    let new = fs::read_to_string(scratch.0.join(CONFIG))?;
    let mut stage =
        Connection::open_with_flags(scratch.0.join(CATALOG), OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    let page_size =
        |db: &Connection| db.pragma_query_value(None, "page_size", |row| row.get::<_, i64>(0));
    if page_size(&stage)? != page_size(&db)? {
        return Err(Error::new(
            "INCOMPATIBLE_SCHEMA",
            8,
            "The backup and destination use different SQLite page sizes.",
        ));
    }
    let next = plan
        .base_revision
        .checked_add(1)
        .ok_or_else(|| Error::integrity("The catalog revision is exhausted."))?;
    let result = json!({
        "restoredRevision":manifest.revision,"revision":next,
        "checkpoint":crate::store::shown_path(&before_archive),"scope":scope(plan.current_media_sha256.is_some())
    });
    let retained_path = crate::store::shown_path(&root.catalog_path());
    stage.execute("ATTACH DATABASE ? AS current_catalog", [&retained_path])?;
    {
        let tx = stage.transaction()?;
        tx.execute_batch(
            "DELETE FROM cli_plans;
             DELETE FROM cli_commits;
             INSERT INTO cli_commits SELECT * FROM current_catalog.cli_commits;
             INSERT INTO cli_plans SELECT * FROM current_catalog.cli_plans;",
        )?;
        tx.execute(
            "UPDATE cli_state SET revision=?,observe_external=1 WHERE id=1",
            [next],
        )?;
        tx.execute(
            "INSERT INTO cli_commits(revision,commit_id,request_id,input_hash,actor,kind,before_json,after_json,result_json)
             VALUES (?,?,?,?,'recovery','backup.restore',?,?,?)",
            params![next,commit,request,input_hash,json!({"revision":plan.base_revision}).to_string(),
                    json!({"revision":manifest.revision}).to_string(),result.to_string()],
        )?;
        tx.execute(
            "UPDATE cli_plans SET result_revision=? WHERE plan_id=?",
            params![next, id],
        )?;
        tx.commit()?;
    }
    stage.execute("DETACH DATABASE current_catalog", [])?;
    sqlite_integrity(&stage)?;

    // 先落盘配置补偿材料，再由 SQLite 原子替换目录库内容。
    let media = if manifest.format_version == 2 {
        let after = if manifest.media_sources.is_some() {
            Some(fs::read_to_string(scratch.0.join(MEDIA))?)
        } else {
            None
        };
        Some(Swap {
            before: media_before,
            after,
        })
    } else {
        None
    };
    let main = Swap {
        before: Some(old),
        after: Some(new),
    };
    let recovery = prepare_swap(root, &commit, request, &input_hash, Some(main), media)?;
    let restore = Backup::new(&stage, &mut db)?;
    restore.run_to_completion(128, Duration::from_millis(2), None)?;
    drop(restore);
    if revision(&db)? != Some(next) {
        return Err(Error::integrity(
            "Could not confirm the restored catalog revision.",
        ));
    }
    let mut response = Response {
        revision: Some(next),
        commit_id: Some(commit),
        status: "committed",
        gui_sync: "offline",
        ..Response::item(result)
    };
    if fs::remove_file(recovery).is_err() {
        response
            .warnings
            .push("The restore is committed. Use recover run to clear its recovery journal.");
    }
    Ok(Some(response))
}

fn restore_preview(
    id: Option<&str>,
    plan: &RestorePlan,
    confirm: Option<&str>,
    status: &'static str,
) -> Response {
    Response {
        status,
        revision: Some(plan.base_revision),
        ..Response::item(json!({
            "planId":id,"kind":"backup.restore","requiresConfirmation":true,"confirmationDigest":confirm,
            "archive":crate::store::shown_path(&plan.archive),"archiveSha256":plan.archive_sha256,"sourceRevision":plan.snapshot_revision,
            "scope":scope(plan.current_media_sha256.is_some()),"expiresAtEpochSeconds":plan.expires_at,
        }))
    }
}

fn same_mcp_policy(root: &Root, scratch: &Scratch) -> Result<()> {
    let raw = read_bounded(&scratch.0.join(CONFIG), CONFIG_LIMIT)?;
    let saved: Value = serde_json::from_slice(raw.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&raw))
        .map_err(|_| Error::integrity("The backup configuration could not be validated."))?;
    if root.read_config()?.get("mcp") != saved.get("mcp") {
        return Err(Error::new(
            "MCP_POLICY_MANUAL_ONLY",
            7,
            "Use direct StreamPath management for an archive that changes the MCP settings.",
        ));
    }
    Ok(())
}

fn inspect_bundle(archive: &Path, scratch: &Scratch) -> Result<(Manifest, String)> {
    let source = fs::File::open(archive)?;
    if source.metadata()?.len() > ARCHIVE_LIMIT {
        return Err(Error::invalid(
            "file",
            "The archive is larger than the supported backup size.",
        ));
    }
    let staged = scratch.0.join("input.zip");
    let mut target = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&staged)?;
    let mut source = source.take(ARCHIVE_LIMIT + 1);
    if std::io::copy(&mut source, &mut target)? > ARCHIVE_LIMIT {
        return Err(Error::invalid(
            "file",
            "The source archive grew outside the backup size limit.",
        ));
    }
    drop(target);
    let digest = member(fs::File::open(&staged)?)?.sha256;
    Ok((extract(&staged, scratch)?, digest))
}

fn media_checksum(raw: Option<&str>) -> Result<String> {
    raw.map(|raw| member(raw.as_bytes()).map(|entry| entry.sha256))
        .transpose()
        .map(Option::unwrap_or_default)
}

fn load_plan(db: &Connection, id: &str) -> Result<Option<(String, Option<i64>)>> {
    Ok(db.query_row("SELECT body_json,result_revision FROM cli_plans WHERE plan_id=? AND kind='backup.restore'",
        [id],|row|Ok((row.get(0)?,row.get(1)?))).optional()?)
}
