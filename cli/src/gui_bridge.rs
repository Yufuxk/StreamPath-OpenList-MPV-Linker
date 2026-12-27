use std::{
    ffi::OsString,
    os::windows::ffi::{OsStrExt, OsStringExt},
    path::{Path, PathBuf},
    sync::{
        OnceLock,
        atomic::{AtomicBool, AtomicI64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::{
    backup, gui_pipe, history,
    protocol::{Error, Response, Result, request_id},
    secrets, settings, source,
    store::Root,
    task,
};

const IO_WINDOW: Duration = Duration::from_secs(5);
const VERSION: u32 = 2;
static GUI_ROOT: OnceLock<Root> = OnceLock::new();
static STARTED: AtomicBool = AtomicBool::new(false);
static REVISION: AtomicI64 = AtomicI64::new(0);
static CONFIG_REVISION: AtomicI64 = AtomicI64::new(0);
static RELATION_REVISION: AtomicI64 = AtomicI64::new(0);
static CONFIG_BUSY: AtomicBool = AtomicBool::new(false);
static TASK_BUSY: AtomicBool = AtomicBool::new(false);

pub fn publish_catalog_revision(revision: i64) {
    REVISION.fetch_max(revision, Ordering::Release);
}

pub struct ConfigGuard;

impl Drop for ConfigGuard {
    fn drop(&mut self) {
        streampath_cli_end_config();
    }
}

pub fn config_guard() -> Result<ConfigGuard> {
    if streampath_cli_begin_config() == 1 {
        Ok(ConfigGuard)
    } else {
        Err(Error::busy(
            "The GUI is saving its configuration. Retry the request.",
        ))
    }
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "operation", rename_all = "camelCase", deny_unknown_fields)]
pub enum Action {
    Plan {
        draft: String,
    },
    ConfigPlan {
        draft: String,
    },
    SourcePlan {
        draft: String,
    },
    RootPlan {
        draft: String,
    },
    MetadataPlan {
        draft: String,
    },
    RelationPlan {
        draft: String,
    },
    FavoritePlan {
        draft: String,
    },
    CollectionPlan {
        draft: String,
    },
    Backup {
        file: PathBuf,
    },
    Checkpoint {
        name: String,
    },
    AddSource {
        spec: source::Spec,
    },
    SetSecret {
        scope: String,
        protected: String,
    },
    AddRoot {
        source: String,
        path: String,
        name: String,
        kind: source::MediaKind,
    },
    RunTask {
        work: task::Work,
        resume: bool,
    },
    Apply {
        plan: String,
        confirm: Option<String>,
    },
    McpWrite {
        invocation: crate::mcp_contract::Invocation,
    },
    McpCredential {
        invocation: crate::mcp_contract::Invocation,
        sealed: String,
    },
    Revert {
        commit: String,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Request {
    version: u32,
    request_id: String,
    timeout_ms: u64,
    action: Action,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Reply {
    version: u32,
    request_id: String,
    result: Result<Applied>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Applied {
    data: Value,
    revision: Option<i64>,
    commit_id: Option<String>,
    status: String,
}

fn endpoint(root: &Root) -> Result<String> {
    let marker = root.marker()?;
    let root_id = request_id(marker["rootId"].as_str())?;
    let mut key = Sha256::new();
    key.update(root_id.as_bytes());
    for unit in root.path.as_os_str().encode_wide() {
        key.update(unit.to_le_bytes());
    }
    Ok(format!(r"\\.\pipe\StreamPath.Cli.v1.{:x}", key.finalize()))
}

pub fn forward(
    local: Result<Response>,
    root: &Root,
    request: &str,
    timeout: Duration,
    action: impl FnOnce() -> Result<Action>,
) -> Result<Response> {
    let error = match local {
        Err(error) if error.code == "DATA_BUSY" => error,
        result => return result,
    };
    let name = match endpoint(root) {
        Ok(name) => name,
        Err(_) => return Err(error),
    };
    let deadline = Instant::now() + timeout;
    let pipe = match gui_pipe::connect(&name, deadline) {
        Ok(pipe) => pipe,
        Err(error) if error.kind() == std::io::ErrorKind::TimedOut => {
            return Err(Error::new(
                "TIMEOUT",
                5,
                "The GUI is already handling another request.",
            ));
        }
        Err(pipe_error) if pipe_error.kind() == std::io::ErrorKind::PermissionDenied => {
            return Err(Error::new(
                "PERMISSION_DENIED",
                7,
                "The GUI pipe could not be authenticated.",
            ));
        }
        Err(pipe_error) if pipe_error.kind() == std::io::ErrorKind::NotFound => return Err(error),
        Err(pipe_error) => return Err(pipe_error.into()),
    };
    let action = action()?;
    let starting_task = matches!(action, Action::RunTask { .. })
        || matches!(
            &action, Action::McpWrite { invocation } if invocation.proposal.operation.is_task()
        );
    let applying = !starting_task
        && matches!(
            action,
            Action::Apply { .. }
                | Action::McpWrite { .. }
                | Action::McpCredential { .. }
                | Action::AddSource { .. }
                | Action::AddRoot { .. }
                | Action::SetSecret { .. }
        );
    let creating_backup = matches!(action, Action::Backup { .. } | Action::Checkpoint { .. });
    let unknown = || {
        if applying {
            Error::new(
                "COMMIT_UNKNOWN",
                5,
                "The GUI did not return the result of the write.",
            )
            .with_hint("Look up request get with the original request ID before retrying.")
        } else if starting_task {
            Error::new(
                "COMMIT_UNKNOWN",
                5,
                "The GUI did not confirm the task start.",
            )
            .with_hint("Look up task get with the original task ID before retrying.")
        } else if creating_backup {
            Error::new("GUI_UNRESPONSIVE", 5, "The GUI did not confirm the backup.")
                .with_hint("Check the backup destination and verify the archive if it exists.")
        } else {
            Error::new("GUI_UNRESPONSIVE", 5, "The GUI did not return a response.")
        }
    };
    let message = serde_json::to_vec(&Request {
        version: VERSION,
        request_id: request.to_owned(),
        timeout_ms: deadline
            .saturating_duration_since(Instant::now())
            .as_millis() as u64,
        action,
    })
    .map_err(|_| Error::integrity("The GUI request could not be encoded."))?;
    gui_pipe::write_frame(&pipe, &message, deadline).map_err(|_| unknown())?;
    let bytes = gui_pipe::read_frame(&pipe, deadline).map_err(|_| unknown())?;
    let response: Reply = serde_json::from_slice(&bytes).map_err(|_| unknown())?;
    let _ = gui_pipe::acknowledge(&pipe, deadline);
    if response.request_id != request {
        return Err(unknown());
    }
    if response.version != VERSION {
        return Err(Error::new(
            "INCOMPATIBLE_PROTOCOL",
            8,
            "The GUI protocol version differs.",
        ));
    }
    let applied = response.result?;
    let status = match applied.status.as_str() {
        "ok" => "ok",
        "planned" => "planned",
        "committed" => "committed",
        "accepted" => "accepted",
        _ => return Err(unknown()),
    };
    Ok(Response {
        revision: applied.revision,
        commit_id: applied.commit_id,
        status,
        gui_sync: if status == "committed" {
            "pending"
        } else {
            "not_applicable"
        },
        ..Response::item(applied.data)
    })
}

fn handle(root: &Root, request: Request) -> Reply {
    let result = (|| {
        if request.version != VERSION {
            return Err(Error::new(
                "INCOMPATIBLE_PROTOCOL",
                8,
                "The GUI protocol version differs.",
            ));
        }
        let id = request_id(Some(&request.request_id))?;
        let timeout = Duration::from_millis(request.timeout_ms.min(30_000));
        if timeout.is_zero() {
            return Err(Error::new("TIMEOUT", 5, "The GUI request expired."));
        }
        let edit_kind = match &request.action {
            Action::Apply { plan, .. } => {
                history::edit_kind(root, timeout, &request_id(Some(plan))?)?
            }
            _ => None,
        };
        let config_change = match &request.action {
            Action::AddSource { .. } | Action::SetSecret { .. } | Action::McpCredential { .. } => {
                true
            }
            Action::McpWrite { invocation } => {
                crate::mcp_write::syncs_config(root, timeout, invocation)?
            }
            Action::Apply { plan, .. } => {
                matches!(
                    edit_kind.as_deref(),
                    Some("source.create" | "source.update" | "source.revert")
                ) || settings::get(root, timeout, &request_id(Some(plan))?)?.is_some()
            }
            _ => false,
        };
        let guarded_snapshot = matches!(&request.action, Action::McpWrite { invocation }
            if matches!(invocation.proposal.operation, crate::mcp_contract::Operation::Manage { command:
                crate::mcp_contract::administration::Administration::CreateBackup { .. } |
                crate::mcp_contract::administration::Administration::Checkpoint { .. } }));
        let _guard = if !guarded_snapshot
            && (config_change
                || edit_kind.is_some()
                || matches!(
                    request.action,
                    Action::ConfigPlan { .. }
                        | Action::AddRoot { .. }
                        | Action::Revert { .. }
                        | Action::SourcePlan { .. }
                        | Action::RootPlan { .. }
                        | Action::McpWrite { .. }
                )) {
            Some(config_guard()?)
        } else {
            None
        };
        let response = match request.action {
            Action::Plan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "playlist")?
            }
            Action::SourcePlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "source")?
            }
            Action::RootPlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "root")?
            }
            Action::MetadataPlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "metadata")?
            }
            Action::RelationPlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "relation")?
            }
            Action::FavoritePlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "favorite")?
            }
            Action::CollectionPlan { draft } => {
                history::make(root, timeout, draft.as_bytes(), false, "collection")?
            }
            Action::ConfigPlan { draft } => settings::make(root, timeout, draft.as_bytes(), false)?,
            Action::Backup { file } => {
                if !file.is_absolute() {
                    return Err(Error::invalid(
                        "file",
                        "The backup destination must be absolute.",
                    ));
                }
                backup::create(root, timeout, &file)?
            }
            Action::Checkpoint { name } => backup::checkpoint(root, timeout, &name)?,
            Action::AddSource { spec } => source::add(root, timeout, spec, &id)?,
            Action::SetSecret { scope, protected } => {
                secrets::apply_protected(root, timeout, &scope, &id, &protected)?
            }
            Action::AddRoot {
                source,
                path,
                name,
                kind,
            } => source::add_root(root, timeout, &source, &path, &name, kind, &id)?,
            Action::RunTask { work, resume } => start_task(work, timeout, &id, resume)?,
            Action::Apply { plan, confirm } => {
                let plan = request_id(Some(&plan))?;
                crate::apply_plan(root, timeout, &plan, confirm.as_deref(), &id, false)?
            }
            Action::McpWrite { invocation } => crate::mcp_write::execute(
                root,
                timeout,
                &id,
                invocation,
                crate::mcp_policy::Route::OnlineOnly,
            )?,
            Action::McpCredential { invocation, sealed } => {
                crate::mcp_admin::credential_online(root, timeout, &id, &invocation, &sealed)?
            }
            Action::Revert { commit } => {
                let commit = request_id(Some(&commit))?;
                crate::revert_plan(root, timeout, &commit, false)?
            }
        };
        if response.commit_id.is_some()
            && let Some(revision) = response.revision
        {
            if config_change {
                CONFIG_REVISION.fetch_max(revision, Ordering::Release);
            }
            if response.data["relationChanged"] == true {
                RELATION_REVISION.fetch_max(revision, Ordering::Release);
            }
            REVISION.fetch_max(revision, Ordering::Release);
        }
        Ok(Applied {
            data: response.data,
            revision: response.revision,
            commit_id: response.commit_id,
            status: response.status.to_owned(),
        })
    })();
    Reply {
        version: VERSION,
        request_id: request.request_id,
        result,
    }
}

pub(crate) fn start_task(
    work: task::Work,
    timeout: Duration,
    id: &str,
    resume: bool,
) -> Result<Response> {
    if TASK_BUSY.swap(true, Ordering::AcqRel) {
        return Err(Error::busy("A CLI task is already running in the GUI."));
    }
    let (send, receive) = mpsc::channel();
    let id = id.to_owned();
    let spawn = thread::Builder::new()
        .name("streampath-cli-task".into())
        .spawn(move || {
            let root = GUI_ROOT.get().expect("The GUI has claimed its root");
            let mut accepted = false;
            let result = work.run(root, timeout, &id, resume, || {
                accepted = true;
                let _ = send.send(Ok(Response {
                    status: "accepted",
                    ..Response::item(serde_json::json!({"jobId":id,"state":"running"}))
                }));
            });
            if let Ok(response) = &result
                && response.commit_id.is_some()
                && let Some(revision) = response.revision
            {
                REVISION.fetch_max(revision, Ordering::Release);
            }
            TASK_BUSY.store(false, Ordering::Release);
            if !accepted {
                let _ = send.send(result);
            } else if let Err(error) = result {
                eprintln!("StreamPath CLI job {id} ended with {}.", error.code);
            }
        });
    if let Err(error) = spawn {
        TASK_BUSY.store(false, Ordering::Release);
        return Err(error.into());
    }
    receive.recv_timeout(timeout).map_err(|_| {
        Error::new(
            "COMMIT_UNKNOWN",
            5,
            "The GUI did not confirm the task start.",
        )
        .with_hint("Look up task get with the original task ID before retrying.")
    })?
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_bridge_version() -> u32 {
    VERSION
}

/// # Safety
/// 路径必须指向在调用期间有效的 UTF-16 缓冲区。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn streampath_cli_claim(path: *const u16, units: usize) -> u8 {
    if path.is_null() || !(1..=32_767).contains(&units) {
        return 0;
    }
    let path = OsString::from_wide(unsafe { std::slice::from_raw_parts(path, units) });
    match Root::attach_gui(Path::new(&path)) {
        Ok(root) => u8::from(GUI_ROOT.set(root).is_ok()),
        Err(_) => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_start() -> u8 {
    let Some(root) = GUI_ROOT.get() else {
        return 0;
    };
    if STARTED.swap(true, Ordering::AcqRel) {
        return 1;
    }
    let start = (|| {
        let name = endpoint(root).ok()?;
        let pipe = gui_pipe::create(&name).ok()?;
        thread::Builder::new()
            .name("streampath-cli-pipe".into())
            .spawn(move || {
                while gui_pipe::accept(&pipe).is_ok() {
                    if let Ok(bytes) = gui_pipe::read_frame(&pipe, Instant::now() + IO_WINDOW)
                        && let Ok(request) = serde_json::from_slice::<Request>(&bytes)
                        && let Ok(reply) = serde_json::to_vec(&handle(root, request))
                    {
                        let deadline = Instant::now() + IO_WINDOW;
                        if gui_pipe::write_frame(&pipe, &reply, deadline).is_ok() {
                            let _ = gui_pipe::wait_for_ack(&pipe, deadline);
                        }
                    }
                    gui_pipe::disconnect(&pipe);
                }
                STARTED.store(false, Ordering::Release);
            })
            .ok()?;
        Some(())
    })();
    if start.is_none() {
        STARTED.store(false, Ordering::Release);
    }
    u8::from(start.is_some())
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_revision() -> i64 {
    REVISION.load(Ordering::Acquire)
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_config_revision() -> i64 {
    CONFIG_REVISION.load(Ordering::Acquire)
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_relation_revision() -> i64 {
    RELATION_REVISION.load(Ordering::Acquire)
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_begin_config() -> u8 {
    u8::from(!CONFIG_BUSY.swap(true, Ordering::AcqRel))
}

#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_end_config() {
    CONFIG_BUSY.store(false, Ordering::Release);
}
