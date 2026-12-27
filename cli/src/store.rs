use std::{
    env, fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::protocol::{Error, Result, request_id};

const CONFIG_FILE: &str = "stream_path_config.json";
const CATALOG_FILE: &str = "film_catalog.db";
const MANAGED_VERSION: i64 = 20;
const LEGACY_VERSION: i64 = 19;
const CONFIG_VERSION: i64 = 6;
pub const CONFIG_LIMIT: u64 = 16 * 1024 * 1024;
pub const ROOT_ENABLED: &str = "NOT EXISTS (SELECT 1 FROM catalog_preferences p
      WHERE p.key IN ('library_enabled:' || c.id,'server_enabled:' || c.source_id)
      AND p.value_json='false')";
pub const LIBRARY_MEMBERSHIP_ENABLED: &str = "(NOT EXISTS (
      SELECT 1 FROM server_library_members lm WHERE lm.resource_id=r.id)
    OR EXISTS (SELECT 1 FROM server_library_members lm WHERE lm.resource_id=r.id
      AND NOT EXISTS (SELECT 1 FROM catalog_preferences p
        WHERE p.key='library_enabled:' || lm.root_id AND p.value_json='false')))";

pub const REGISTRY: &[Setting] = &[
    Setting {
        key: "language",
        pointer: "/language",
        effect: "live",
        kind: "enum",
    },
    Setting {
        key: "appearance.fontFamily",
        pointer: "/appearance/fontFamily",
        effect: "live",
        kind: "font",
    },
    Setting {
        key: "appearance.accentColor",
        pointer: "/appearance/accentColor",
        effect: "live",
        kind: "color",
    },
    Setting {
        key: "playback.externalAudioInjectionEnabled",
        pointer: "/externalAudioInjectionEnabled",
        effect: "next_playback",
        kind: "boolean",
    },
    Setting {
        key: "mcp.autonomyLevel",
        pointer: "/mcp/autonomyLevel",
        effect: "next_mcp_operation",
        kind: "mcp_autonomy",
    },
];

pub struct Setting {
    pub key: &'static str,
    pub pointer: &'static str,
    pub effect: &'static str,
    pub kind: &'static str,
}

pub struct Root {
    pub path: PathBuf,
    pub mode: &'static str,
    lease: Option<(LeaseOwner, Arc<fs::File>)>,
}

#[derive(PartialEq, Eq)]
enum LeaseOwner {
    Gui,
    Exclusive,
}

impl Root {
    pub fn resolve(explicit: Option<&Path>) -> Result<Self> {
        if let Some(path) = explicit {
            if !path.is_absolute() {
                return Err(Error::invalid(
                    "dataDir",
                    "The data directory must be absolute.",
                ));
            }
            let path = fs::canonicalize(path).map_err(|error| {
                if error.kind() == std::io::ErrorKind::NotFound {
                    Error::new(
                        "DATA_ROOT_NOT_FOUND",
                        3,
                        "The data directory does not exist.",
                    )
                    .with_hint("Use init to create an empty data directory.")
                } else {
                    Error::from(error)
                }
            })?;
            if !path.is_dir() {
                return Err(Error::invalid(
                    "dataDir",
                    "The data root must be a directory.",
                ));
            }
            return Ok(Self {
                path,
                mode: "explicit",
                lease: None,
            });
        }
        let mut candidates = Vec::new();
        if let Some(base) = env::var_os("LOCALAPPDATA").filter(|base| Path::new(base).is_absolute())
        {
            candidates.push((
                PathBuf::from(base)
                    .join("StreamPath")
                    .join("stream_path_data"),
                "installed",
            ));
        }
        let executable = env::current_exe()?;
        if let Some(parent) = executable.parent().filter(|parent| {
            parent.join("streampath.exe").is_file() && !parent.join("streampath-installed").exists()
        }) {
            let mut project = PathBuf::new();
            for part in parent.components() {
                if part.as_os_str().eq_ignore_ascii_case("build") && project.parent().is_some() {
                    break;
                }
                project.push(part);
            }
            if project.as_os_str().is_empty() {
                project = parent.to_path_buf();
            }
            candidates.push((project.join("stream_path_data"), "portable"));
        }
        let mut found: Vec<Self> = Vec::new();
        for (path, mode) in candidates {
            if path.join("config").join(CONFIG_FILE).is_file()
                || path.join("library").join(CATALOG_FILE).is_file()
                || path.join(CONFIG_FILE).is_file()
            {
                let path = fs::canonicalize(path)?;
                if found.iter().all(|root| root.path != path) {
                    found.push(Self {
                        path,
                        mode,
                        lease: None,
                    });
                }
            }
        }
        match found.len() {
            0 => Err(Error::new("DATA_ROOT_NOT_FOUND", 3, "No StreamPath data directory was discovered.")
                .with_hint("Specify the absolute directory with --data-dir.")),
            1 => Ok(found.pop().unwrap()),
            _ => Err(Error::new("CONFLICT", 4, "Several StreamPath data directories were found.")
                .with_hint("Select the intended directory with --data-dir.")
                .with_details(json!({"candidates": found.iter().map(|root| shown_path(&root.path)).collect::<Vec<_>>()}))),
        }
    }

    pub fn catalog_path(&self) -> PathBuf {
        self.path.join("library").join(CATALOG_FILE)
    }

    pub fn config_path(&self) -> PathBuf {
        let current = self.path.join("config").join(CONFIG_FILE);
        let legacy = self.path.join(CONFIG_FILE);
        if !current.exists() && legacy.is_file() {
            legacy
        } else {
            current
        }
    }

    pub fn display(&self) -> String {
        shown_path(&self.path)
    }

    pub fn read_config(&self) -> Result<Value> {
        if self.recovery_pending() {
            return Err(Error::new(
                "RECOVERY_REQUIRED",
                9,
                "Finish recovery before reading configuration.",
            ));
        }
        let bytes = read_bounded(&self.config_path(), CONFIG_LIMIT)?;
        let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes);
        let config: Value = serde_json::from_slice(bytes)
            .map_err(|_| Error::integrity("The main configuration file is not valid JSON."))?;
        let version = config_version(&config)?;
        if version > CONFIG_VERSION {
            return Err(Error::new(
                "INCOMPATIBLE_SCHEMA",
                8,
                "The configuration requires a newer version of StreamPath.",
            )
            .with_details(json!({"configVersion": version, "supportedVersion": CONFIG_VERSION})));
        }
        Ok(config)
    }

    pub fn catalog(&self, timeout: Duration) -> Result<Connection> {
        let db =
            Connection::open_with_flags(self.catalog_path(), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        db.busy_timeout(timeout)?;
        let version = catalog_version(&db)?;
        if !matches!(version, LEGACY_VERSION | MANAGED_VERSION) {
            return Err(Error::new("INCOMPATIBLE_SCHEMA", 8, "The catalog schema is not supported by this CLI.")
                .with_details(json!({"catalogVersion": version, "supportedVersions": [LEGACY_VERSION, MANAGED_VERSION]})));
        }
        db.pragma_update(None, "query_only", true)?;
        Ok(db)
    }

    pub fn status(&self) -> Result<Value> {
        let config = self.read_config();
        let autonomy = config
            .as_ref()
            .ok()
            .and_then(crate::mcp_policy::Autonomy::read);
        let autonomy_state = if config.is_err() {
            "unavailable"
        } else if autonomy.is_some() {
            "configured"
        } else {
            "invalid"
        };
        let config_version = config.and_then(|config| config_version(&config));
        let catalog_version = if self.catalog_path().is_file() {
            Connection::open_with_flags(self.catalog_path(), OpenFlags::SQLITE_OPEN_READ_ONLY)
                .map_err(Error::from)
                .and_then(|db| catalog_version(&db))
        } else {
            Err(Error::not_found("The catalog has not been created."))
        };
        Ok(json!({
            "path": self.display(), "mode": self.mode,
            "configVersion": config_version.as_ref().ok(), "catalogVersion": catalog_version.as_ref().ok(),
            "configStatus": config_version.err().map_or("ok".into(), |error| error.code),
            "catalogStatus": catalog_version.err().map_or("ok".into(), |error| error.code),
            "coordinated": self.marker_path().is_file(),
            "pendingRecovery": self.recovery_pending(),
            "mcpAutonomy": {"level":autonomy,"state":autonomy_state},
        }))
    }

    pub fn control(&self) -> PathBuf {
        self.path.join(".streampath-cli")
    }

    pub fn recovery_pending(&self) -> bool {
        self.control().join("recovery.json").exists()
            || self.control().join("credential-recovery.json").exists()
    }

    fn marker_path(&self) -> PathBuf {
        self.control().join("instance.json")
    }

    pub fn marker(&self) -> Result<Value> {
        let marker = read_bounded(&self.marker_path(), 4096).map_err(|error| {
            if error.exit == 3 {
                Error::new(
                    "ADOPTION_REQUIRED",
                    8,
                    "Upgrade this data root with the coordinated StreamPath GUI before writing.",
                )
            } else {
                error
            }
        })?;
        let marker: Value = serde_json::from_slice(&marker)
            .map_err(|_| Error::integrity("The instance marker is invalid."))?;
        if marker.get("protocolVersion").and_then(Value::as_u64) != Some(1) {
            return Err(Error::new(
                "INCOMPATIBLE_PROTOCOL",
                8,
                "The data root uses a different coordination protocol.",
            ));
        }
        if marker.get("rootId").and_then(Value::as_str).is_none() {
            return Err(Error::integrity("The instance marker has no root ID."));
        }
        Ok(marker)
    }

    pub fn lock(&self) -> Result<fs::File> {
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.control().join("owner.lock"))?;
        lock.try_lock().map_err(|error| match error {
            fs::TryLockError::WouldBlock => {
                Error::busy("Another StreamPath process owns this data root.")
            }
            fs::TryLockError::Error(error) => error.into(),
        })?;
        Ok(lock)
    }

    #[cfg(windows)]
    pub fn attach_gui(path: &Path) -> Result<Self> {
        let mut root = Self::resolve(Some(path))?;
        root.lease = Some((LeaseOwner::Gui, Arc::new(root.lock()?)));
        Ok(root)
    }

    pub(crate) fn claim_exclusive(&self) -> Result<Self> {
        self.marker()?;
        Ok(Self {
            path: self.path.clone(),
            mode: self.mode,
            lease: Some((LeaseOwner::Exclusive, Arc::new(self.lock()?))),
        })
    }

    #[cfg(windows)]
    pub fn is_gui_owned(&self) -> bool {
        self.lease
            .as_ref()
            .is_some_and(|(owner, _)| *owner == LeaseOwner::Gui)
    }

    pub fn writable_catalog(&self, timeout: Duration) -> Result<(Arc<fs::File>, Connection)> {
        self.locked_catalog(timeout, false)
    }

    pub fn locked_catalog(
        &self,
        timeout: Duration,
        recovering: bool,
    ) -> Result<(Arc<fs::File>, Connection)> {
        self.marker()?;
        let lock = match &self.lease {
            Some((_, lease)) => Arc::clone(lease),
            None => Arc::new(self.lock()?),
        };
        if !recovering && self.recovery_pending() {
            return Err(Error::new(
                "RECOVERY_REQUIRED",
                9,
                "Finish recovery before making another change.",
            ));
        }
        let db =
            Connection::open_with_flags(self.catalog_path(), OpenFlags::SQLITE_OPEN_READ_WRITE)?;
        db.busy_timeout(timeout)?;
        if catalog_version(&db)? != MANAGED_VERSION {
            return Err(Error::new(
                "ADOPTION_REQUIRED",
                8,
                "A compatible GUI must finish upgrading this catalog.",
            ));
        }
        db.pragma_update(None, "foreign_keys", true)?;
        Ok((lock, db))
    }

    pub fn fingerprint(&self, revision: Option<i64>) -> Result<String> {
        let mut hasher = Sha256::new();
        hasher.update(self.path.to_string_lossy().as_bytes());
        if let Some(revision) = revision {
            hasher.update(revision.to_le_bytes());
        } else {
            for path in [
                self.catalog_path(),
                self.path.join("library").join("film_catalog.db-wal"),
            ] {
                match fs::metadata(path) {
                    Ok(metadata) => {
                        hasher.update(metadata.len().to_le_bytes());
                        let modified = metadata
                            .modified()?
                            .duration_since(std::time::UNIX_EPOCH)
                            .map_err(|_| {
                            Error::integrity("A catalog file has an invalid timestamp.")
                        })?;
                        hasher.update(modified.as_nanos().to_le_bytes());
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                        hasher.update(b"absent")
                    }
                    Err(error) => return Err(error.into()),
                }
            }
        }
        Ok(format!("{:x}", hasher.finalize()))
    }
}

pub fn config_version(config: &Value) -> Result<i64> {
    config
        .get("schemaVersion")
        .and_then(Value::as_i64)
        .ok_or_else(|| Error::integrity("The main configuration has no schema version."))
}

pub fn catalog_version(db: &Connection) -> Result<i64> {
    Ok(db.pragma_query_value(None, "user_version", |row| row.get(0))?)
}

pub fn revision(db: &Connection) -> Result<Option<i64>> {
    if catalog_version(db)? == LEGACY_VERSION {
        return Ok(None);
    }
    let value = db
        .query_row("SELECT revision FROM cli_state WHERE id=1", [], |row| {
            row.get(0)
        })
        .optional()?
        .ok_or_else(|| Error::integrity("The catalog has no revision record."))?;
    Ok(Some(value))
}

pub fn read_bounded(path: &Path, limit: u64) -> Result<Vec<u8>> {
    let mut file = fs::File::open(path)?.take(limit + 1);
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(Error::invalid(
            "file",
            "The selected file exceeds the input limit.",
        ));
    }
    Ok(bytes)
}

pub fn shown_path(path: &Path) -> String {
    let value = path.to_string_lossy();
    if let Some(path) = value.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{path}")
    } else {
        value.strip_prefix(r"\\?\").unwrap_or(&value).to_owned()
    }
}

pub fn config_values(config: &Value) -> Result<Vec<Value>> {
    let defaults: Value = serde_json::from_str(include_str!("../../contracts/cli/config-v6.json"))
        .map_err(|_| Error::integrity("The built-in configuration seed is invalid."))?;
    REGISTRY.iter().map(|setting| {
        if setting.kind == "mcp_autonomy" {
            let level = crate::mcp_policy::Autonomy::read(config);
            return Ok(json!({"key":setting.key,"value":level,"default":"balanced",
                "type":setting.kind,"effect":setting.effect,"status":if level.is_some() {"ok"} else {"invalid"}}));
        }
        let value = config.pointer(setting.pointer).or_else(|| defaults.pointer(setting.pointer))
            .ok_or_else(|| Error::integrity("A registry setting is missing from the default configuration."))?;
        let fallback = defaults.pointer(setting.pointer);
        let public = if setting.kind == "color" {
            let color = value.as_u64().ok_or_else(|| Error::integrity("The accent color is invalid."))?;
            json!(format!("#{:06X}", color & 0x00ff_ffff))
        } else {
            value.clone()
        };
        let default = if setting.kind == "color" {
            fallback.and_then(Value::as_u64).map(|value| json!(format!("#{:06X}", value & 0x00ff_ffff))).unwrap_or(Value::Null)
        } else {
            fallback.cloned().unwrap_or(Value::Null)
        };
        Ok(json!({
            "key": setting.key, "value": public, "default": default, "type": setting.kind, "effect": setting.effect,
        }))
    }).collect()
}

pub fn initialize(path: &Path, request: &str) -> Result<Value> {
    if !path.is_absolute() {
        return Err(Error::invalid(
            "dataDir",
            "Init requires an absolute --data-dir.",
        ));
    }
    if !path.exists() {
        let parent = path
            .parent()
            .ok_or_else(|| Error::invalid("dataDir", "The root has no parent."))?;
        fs::create_dir_all(parent)?;
        match fs::create_dir(path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error.into()),
        }
    }

    let root = Root::resolve(Some(path))?;
    if root.marker_path().exists() {
        let marker = root.marker()?;
        if marker["initRequest"] == request {
            return Ok(
                json!({"rootId": marker["rootId"], "path": root.display(), "catalogVersion": MANAGED_VERSION, "configVersion": CONFIG_VERSION}),
            );
        }
        return Err(Error::new(
            "CONFLICT",
            4,
            "The data root is already initialized.",
        ));
    }
    if fs::read_dir(&root.path)?.next().transpose()?.is_some() {
        return Err(Error::new(
            "CONFLICT",
            4,
            "Init requires an empty directory.",
        ));
    }

    // 原子目录创建确保同一个空根只有一个初始化进程。
    let control = root.control();
    match fs::create_dir(&control) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
            return Err(Error::busy(
                "Another process is initializing this data root.",
            ));
        }
        Err(error) => return Err(error.into()),
    }
    let _lock = root.lock()?;
    let root_id = request_id(None)?;
    let marker = json!({"protocolVersion":1,"rootId":root_id,"initRequest":request});
    create_file(
        &control.join("init.pending"),
        format!("{marker}\n").as_bytes(),
    )?;
    fs::create_dir(root.path.join("config"))?;
    fs::create_dir(root.path.join("library"))?;
    fs::create_dir(root.path.join("cache"))?;
    create_file(
        &root.config_path(),
        include_bytes!("../../contracts/cli/config-v6.json"),
    )?;
    let mut db = Connection::open(root.catalog_path())?;
    db.pragma_update(None, "foreign_keys", true)?;
    let write = db.transaction()?;
    write.execute_batch(include_str!("../../contracts/cli/catalog-v19.sql"))?;
    write.execute_batch(include_str!("../../contracts/cli/catalog-v20.sql"))?;
    write.commit()?;
    drop(db);
    fs::rename(control.join("init.pending"), root.marker_path())?;
    Ok(
        json!({"rootId": root_id, "path": root.display(), "catalogVersion": MANAGED_VERSION, "configVersion": CONFIG_VERSION}),
    )
}

pub fn create_file(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}
