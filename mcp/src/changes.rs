use std::path::{Path, PathBuf};

use rmcp::schemars::{self, JsonSchema};
use serde::Deserialize;
use serde_json::{Value, json};
use streampath_mcp::{
    cli::{self, Failure, Result},
    mcp_contract::Operation,
    mcp_policy::Route,
};

use crate::StreamPath;

#[derive(Default, Deserialize, JsonSchema)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum Mode {
    /// Default. Uses the existing GUI bridge and never falls back to offline writes.
    #[default]
    OnlineOnly,
    /// Ask the user before acquiring exclusive use of the data directory without the GUI.
    OfflineExclusive,
}

impl From<Mode> for Route {
    fn from(mode: Mode) -> Self {
        match mode {
            Mode::OnlineOnly => Self::OnlineOnly,
            Mode::OfflineExclusive => Self::OfflineExclusive,
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum PlaylistKind {
    Create,
    Rename,
    Reorder,
    Delete,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PlaylistDraft {
    kind: PlaylistKind,
    /// Catalog revision from read_history (status), or the latest successful commit.
    base_revision: i64,
    /// Create: name and ordered items, with optional top-level sourceId. Movie items use kind=movie, sourceId and workIdentity; episode items use kind=episode, sourceId, workIdentity, season and episode, with optional versionResourceId. Standalone special items use kind=resource, sourceId, rootId and resourceId. Rename: playlistId and name. Reorder: playlistId and full entryIds in desired order. Delete: playlistId.
    payload: Value,
}

impl PlaylistDraft {
    pub(crate) fn operation(self, save_only: bool) -> Operation {
        let kind = match self.kind {
            PlaylistKind::Create => "playlist.create",
            PlaylistKind::Rename => "playlist.rename",
            PlaylistKind::Reorder => "playlist.reorder",
            PlaylistKind::Delete => "playlist.delete",
        };
        let draft = json!({"schemaVersion":1,"kind":kind,"baseRevision":self.base_revision,"payload":self.payload});
        if save_only {
            Operation::SavePlaylistPlan { draft }
        } else {
            Operation::CommitPlaylistChange { draft }
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PlaylistPreview {
    pub data_dir: PathBuf,
    pub change: PlaylistDraft,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PlaylistApply {
    pub data_dir: PathBuf,
    pub change: PlaylistDraft,
    #[serde(default)]
    pub mode: Mode,
    /// Save the reviewed plan for later apply_change. This is a write.
    #[serde(default)]
    pub save_only: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ExportInput {
    pub data_dir: PathBuf,
    pub playlist_id: String,
    /// Absolute path of a new JSON plan file explicitly requested by the user. The parent must exist.
    pub file: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PlanInput {
    pub data_dir: PathBuf,
    pub plan_id: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ApplyInput {
    pub data_dir: PathBuf,
    pub plan_id: String,
    #[serde(default)]
    pub mode: Mode,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ReceiptInput {
    pub data_dir: PathBuf,
    pub request_id: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum HistoryQuery {
    Status,
    Log {
        limit: Option<u16>,
        cursor: Option<String>,
    },
    Show {
        commit_id: String,
    },
    Diff {
        from_commit_id: String,
        to_commit_id: String,
        limit: Option<u16>,
        cursor: Option<String>,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct HistoryInput {
    pub data_dir: PathBuf,
    pub query: HistoryQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct RevertInput {
    pub data_dir: PathBuf,
    /// Commit ID from read_history, or a scan job ID when preparing a scan inverse.
    pub commit_id: String,
    /// By default preview only. Set true to save the reverse plan under the write policy.
    #[serde(default)]
    pub save: bool,
    #[serde(default)]
    pub mode: Mode,
}

pub(crate) fn stable_id(id: &str) -> Result<()> {
    uuid::Uuid::parse_str(id)
        .map(|_| ())
        .map_err(|_| Failure::invalid("Expected a stable UUID from StreamPath."))
}

pub(crate) fn require_root(data_dir: &Path) -> Result<()> {
    if data_dir.is_absolute() {
        Ok(())
    } else {
        Err(Failure::invalid(
            "dataDir must be an absolute StreamPath data directory.",
        ))
    }
}

pub(crate) fn add_page(
    args: &mut Vec<String>,
    limit: Option<u16>,
    cursor: Option<String>,
) -> Result<()> {
    let limit = limit.unwrap_or(20);
    if !(1..=50).contains(&limit) {
        return Err(Failure::invalid("Set limit between 1 and 50."));
    }
    args.extend(["--limit".to_owned(), limit.to_string()]);
    if let Some(cursor) = cursor {
        args.extend(["--cursor".to_owned(), cursor]);
    }
    Ok(())
}

impl StreamPath {
    pub(crate) async fn preview_change(&self, root: &Path, operation: Operation) -> Result<Value> {
        require_root(root)?;
        cli::version(&self.spc).await?;
        let reply = cli::guarded(&self.spc, root, "preview", &operation, None).await?;
        Ok(json!({"status":reply.status,"data":reply.data,"revision":reply.revision}))
    }

    pub(crate) async fn read_change(&self, root: &Path, args: &[&str]) -> Result<Value> {
        require_root(root)?;
        let _gate = self.query_gate.lock().await;
        cli::version(&self.spc).await?;
        let reply = cli::change_read(&self.spc, args, root).await?;
        Ok(
            json!({"status":reply.status,"data":reply.data,"revision":reply.revision,"commitId":reply.commit_id}),
        )
    }

    pub(crate) async fn inspect_plan(&self, input: PlanInput) -> Result<Value> {
        stable_id(&input.plan_id)?;
        self.read_change(&input.data_dir, &["plan", "get", &input.plan_id])
            .await
    }

    pub(crate) async fn receipt(&self, input: ReceiptInput) -> Result<Value> {
        stable_id(&input.request_id)?;
        match self
            .read_change(&input.data_dir, &["request", "get", &input.request_id])
            .await
        {
            Ok(mut receipt) => {
                receipt["status"] = json!("committed");
                receipt["requestId"] = json!(input.request_id);
                Ok(receipt)
            }
            Err(error) if error.code() == "NOT_FOUND" => {
                Ok(json!({"status":"unknown","requestId":input.request_id,
                "message":"No commit receipt is recorded for this ID. A missing receipt does not authorize retrying the operation."}))
            }
            Err(error) => Err(error),
        }
    }

    pub(crate) async fn history(&self, input: HistoryInput) -> Result<Value> {
        let mut args = vec!["history".to_owned()];
        match input.query {
            HistoryQuery::Status => args.push("status".into()),
            HistoryQuery::Log { limit, cursor } => {
                args.push("log".into());
                add_page(&mut args, limit, cursor)?;
            }
            HistoryQuery::Show { commit_id } => {
                stable_id(&commit_id)?;
                args.extend(["show".into(), commit_id]);
            }
            HistoryQuery::Diff {
                from_commit_id,
                to_commit_id,
                limit,
                cursor,
            } => {
                stable_id(&from_commit_id)?;
                stable_id(&to_commit_id)?;
                args.extend(["diff".into(), from_commit_id, to_commit_id]);
                add_page(&mut args, limit, cursor)?;
            }
        }
        let args = args.iter().map(String::as_str).collect::<Vec<_>>();
        self.read_change(&input.data_dir, &args).await
    }
}
