use std::path::PathBuf;

use rmcp::schemars::{self, JsonSchema};
use serde::Deserialize;
use serde_json::{Value, json};
use streampath_mcp::{
    cli::{self, Failure, Result},
    mcp_contract::{
        Operation, Proposal,
        administration::{AccountField, Administration, DesktopAction},
    },
    mcp_policy::Route,
};

use crate::{
    StreamPath,
    changes::{Mode, require_root},
    jobs::{Intent, edit_operation},
};

pub(crate) fn manage(route: Route, command: Administration) -> Proposal {
    Proposal {
        route,
        operation: Operation::Manage { command },
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum SourceType {
    Local,
    Webdav,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum SourceEdit {
    /// Add a local directory or WebDAV profile (without credentials).
    Add {
        kind: SourceType,
        name: String,
        path: Option<PathBuf>,
        url: Option<String>,
        username: Option<String>,
    },
    /// Edit a configured source identified by inspect_source.
    Update {
        source_id: String,
        base_revision: i64,
        changes: Value,
        #[serde(default)]
        intent: Intent,
    },
    /// Create a managed connection using the source.create plan schema. No credentials in changes.
    CreateProfile {
        source_id: String,
        base_revision: i64,
        changes: Value,
        #[serde(default)]
        intent: Intent,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct EditSource {
    pub data_dir: PathBuf,
    pub mode: Option<Mode>,
    query: SourceEdit,
}

impl EditSource {
    pub(crate) fn operation(self) -> (PathBuf, Route, Intent, Operation) {
        let (intent, operation) = match self.query {
            SourceEdit::Add {
                kind,
                name,
                path,
                url,
                username,
            } => (
                Intent::Commit,
                Operation::Manage {
                    command: Administration::AddSource {
                        kind: match kind {
                            SourceType::Local => "local",
                            SourceType::Webdav => "webdav",
                        }
                        .into(),
                        name,
                        path,
                        url,
                        username,
                    },
                },
            ),
            SourceEdit::Update {
                source_id,
                base_revision,
                changes,
                intent,
            } => {
                let operation = edit_operation(
                    "source.update",
                    base_revision,
                    &json!({"id":source_id,"changes":changes}),
                    &intent,
                );
                (intent, operation)
            }
            SourceEdit::CreateProfile {
                source_id,
                base_revision,
                changes,
                intent,
            } => {
                let operation = edit_operation(
                    "source.create",
                    base_revision,
                    &json!({"id":source_id,"changes":changes}),
                    &intent,
                );
                (intent, operation)
            }
        };
        (
            self.data_dir,
            self.mode.unwrap_or_default().into(),
            intent,
            operation,
        )
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum RootType {
    Movie,
    Tv,
    Mixed,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum RootEdit {
    Add {
        source_id: String,
        path: String,
        name: String,
        kind: RootType,
    },
    Update {
        root_id: i64,
        base_revision: i64,
        changes: Value,
        #[serde(default)]
        intent: Intent,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct EditRoot {
    pub data_dir: PathBuf,
    pub mode: Option<Mode>,
    query: RootEdit,
}

impl EditRoot {
    pub(crate) fn operation(self) -> (PathBuf, Route, Intent, Operation) {
        let (intent, operation) = match self.query {
            RootEdit::Add {
                source_id,
                path,
                name,
                kind,
            } => (
                Intent::Commit,
                Operation::Manage {
                    command: Administration::AddRoot {
                        source_id,
                        path,
                        name,
                        kind: match kind {
                            RootType::Movie => "movie",
                            RootType::Tv => "tv",
                            RootType::Mixed => "mixed",
                        }
                        .into(),
                    },
                },
            ),
            RootEdit::Update {
                root_id,
                base_revision,
                changes,
                intent,
            } => {
                let operation = edit_operation(
                    "root.update",
                    base_revision,
                    &json!({"id":root_id,"changes":changes}),
                    &intent,
                );
                (intent, operation)
            }
        };
        (
            self.data_dir,
            self.mode.unwrap_or_default().into(),
            intent,
            operation,
        )
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Target {
    pub data_dir: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SyncSource {
    pub data_dir: PathBuf,
    pub source_id: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RemoteField {
    Watched,
    Favorite,
}

impl From<RemoteField> for AccountField {
    fn from(field: RemoteField) -> Self {
        match field {
            RemoteField::Watched => Self::Watched,
            RemoteField::Favorite => Self::Favorite,
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AccountState {
    pub data_dir: PathBuf,
    pub source_id: String,
    pub resource_id: i64,
    pub field: RemoteField,
    pub value: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "kind",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum CredentialScope {
    Tmdb,
    Webdav { source_id: String },
}

impl CredentialScope {
    pub(crate) fn id(self) -> Result<String> {
        match self {
            Self::Tmdb => Ok("@tmdb".into()),
            Self::Webdav { source_id } if source_id != "@tmdb" => Ok(source_id),
            _ => Err(Failure::invalid("Choose the matching credential scope.")),
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Credential {
    pub data_dir: PathBuf,
    pub scope: CredentialScope,
    #[serde(default)]
    pub mode: Mode,
}

#[derive(Deserialize, serde::Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct SettingChange {
    key: String,
    value: Value,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct EditConfig {
    pub data_dir: PathBuf,
    pub base_revision: i64,
    pub changes: Vec<SettingChange>,
    #[serde(default)]
    pub intent: Intent,
    #[serde(default)]
    pub mode: Mode,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ExportLibrary {
    pub data_dir: PathBuf,
    pub source_id: Option<String>,
    pub root_id: Option<i64>,
    pub file: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum DesktopVerb {
    Start,
    Stop,
    Restart,
}

impl From<DesktopVerb> for DesktopAction {
    fn from(verb: DesktopVerb) -> Self {
        match verb {
            DesktopVerb::Start => Self::Start,
            DesktopVerb::Stop => Self::Stop,
            DesktopVerb::Restart => Self::Restart,
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Desktop {
    pub data_dir: PathBuf,
    pub action: DesktopVerb,
    /// Absolute matching streampath.exe reported by get_context or selected by the user.
    pub executable: PathBuf,
    /// Current PID from get_context. Omit only when starting from stopped.
    pub pid: Option<u32>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(tag = "view", rename_all = "snake_case", deny_unknown_fields)]
enum RecoveryQuery {
    Status,
    Check,
    Verify { file: PathBuf },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct InspectRecovery {
    pub data_dir: Option<PathBuf>,
    query: RecoveryQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(tag = "view", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum BackupQuery {
    File { file: PathBuf },
    Checkpoint { name: String },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct CreateBackup {
    pub data_dir: PathBuf,
    pub query: BackupQuery,
    #[serde(default)]
    pub mode: Mode,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum RestoreQuery {
    Preview { file: PathBuf },
    Prepare { file: PathBuf },
    Apply { plan_id: String },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Restore {
    pub data_dir: PathBuf,
    pub query: RestoreQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Recover {
    pub data_dir: PathBuf,
    /// Apply the diagnosed recovery after approval. Default only inspects it.
    #[serde(default)]
    pub execute: bool,
}

impl StreamPath {
    pub(crate) async fn recovery_info(&self, input: InspectRecovery) -> Result<Value> {
        if let RecoveryQuery::Verify { file } = input.query {
            require_root(&file)?;
            cli::version(&self.spc).await?;
            let file = file
                .to_str()
                .ok_or_else(|| Failure::invalid("The archive path must be Unicode."))?;
            let reply = cli::archive_check(&self.spc, file).await?;
            return Ok(json!({"status":reply.status,"data":reply.data}));
        }
        let root = input
            .data_dir
            .as_deref()
            .ok_or_else(|| Failure::invalid("Select an explicit data directory."))?;
        let action = if matches!(input.query, RecoveryQuery::Status) {
            "status"
        } else {
            "check"
        };
        self.read_change(root, &["recover", action]).await
    }
}
