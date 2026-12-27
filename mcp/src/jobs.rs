use std::{
    path::PathBuf,
    time::{Duration, Instant},
};

use rmcp::schemars::{self, JsonSchema};
use serde::Deserialize;
use serde_json::{Value, json};
use streampath_mcp::{
    cli::{self, Failure, Result},
    mcp_contract::Operation,
};

use crate::{
    StreamPath,
    changes::{Mode, add_page, require_root, stable_id},
};

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum OrganizationKind {
    Favorite,
    Collection,
    Relation,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum MetadataKind {
    Confirm,
    Correct,
    ManualCreate,
}

#[derive(Default, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Intent {
    #[default]
    Preview,
    Save,
    Commit,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct OrganizationInput {
    pub data_dir: PathBuf,
    kind: OrganizationKind,
    base_revision: i64,
    /// Favorite: works [{workIdentity, favorite}]. Collection: operation put with name, members and optional id, or delete with id. Relation: operations [{op: edge.set or edge.remove, first, second, kind for set}, or {op: series.put, id if updating, name, members, order}]. Use inspect_organization and search_library to find stable IDs.
    payload: Value,
    #[serde(default)]
    pub intent: Intent,
    #[serde(default)]
    pub mode: Mode,
}

impl OrganizationInput {
    pub(crate) fn operation(&self) -> Operation {
        let kind = match self.kind {
            OrganizationKind::Favorite => "favorite.update",
            OrganizationKind::Collection => "collection.update",
            OrganizationKind::Relation => "relation.update",
        };
        edit_operation(kind, self.base_revision, &self.payload, &self.intent)
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MetadataInput {
    pub data_dir: PathBuf,
    kind: MetadataKind,
    base_revision: i64,
    /// Confirm: resourceIds from pending review. Correct: workIdentity and any of fields, restoreFields, episodeMappings, replaceMatches. Manual create: type (movie or tv), title, optional originalTitle/year/overview/seasons, resources [{sourceId,rootId,resourceId,season,episode}]. To import missing standard candidates use replaceMatches with fetchMissingTmdb only if the user requests a TMDB read.
    payload: Value,
    #[serde(default)]
    pub intent: Intent,
    #[serde(default)]
    pub mode: Mode,
}

impl MetadataInput {
    pub(crate) fn operation(&self) -> Result<Operation> {
        let kind = match self.kind {
            MetadataKind::Confirm => "metadata.confirm",
            MetadataKind::Correct => "metadata.correct",
            MetadataKind::ManualCreate => {
                if matches!(self.intent, Intent::Save) {
                    return Err(Failure::invalid(
                        "Manual work creation supports preview or an explicitly approved exclusive commit.",
                    ));
                }
                return Ok(Operation::CreateManualWork {
                    draft: json!({"schemaVersion":1,"kind":"metadata.manual-create","baseRevision":self.base_revision,"payload":self.payload}),
                });
            }
        };
        Ok(edit_operation(
            kind,
            self.base_revision,
            &self.payload,
            &self.intent,
        ))
    }
}

pub(crate) fn edit_operation(
    kind: &str,
    revision: i64,
    payload: &Value,
    intent: &Intent,
) -> Operation {
    let draft = json!({"schemaVersion":1,"kind":kind,"baseRevision":revision,"payload":payload});
    if matches!(intent, Intent::Save) {
        Operation::SaveDomainPlan { draft }
    } else {
        Operation::CommitDomainChange { draft }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum MediaType {
    Movie,
    Tv,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MetadataSearch {
    pub data_dir: PathBuf,
    title: String,
    media_type: Option<MediaType>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ScanInput {
    pub data_dir: PathBuf,
    pub root_id: i64,
    #[serde(default)]
    pub mode: Mode,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ScrapeInput {
    pub data_dir: PathBuf,
    pub root_id: i64,
    #[serde(default = "default_limit")]
    pub limit: u32,
    #[serde(default)]
    pub mode: Mode,
}

fn default_limit() -> u32 {
    50
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum TaskQuery {
    List {
        limit: Option<u16>,
        cursor: Option<String>,
    },
    Get {
        job_id: String,
    },
    /// Observe without cancelling the job. Up to 30 seconds per call.
    Wait {
        job_id: String,
        seconds: Option<u16>,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct TasksInput {
    pub data_dir: PathBuf,
    query: TaskQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum TaskAction {
    Cancel,
    Resume,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ControlInput {
    pub data_dir: PathBuf,
    pub job_id: String,
    pub action: TaskAction,
    #[serde(default)]
    pub mode: Mode,
}

impl StreamPath {
    pub(crate) async fn find_candidates(&self, input: MetadataSearch) -> Result<Value> {
        let title = input.title.trim();
        if title.is_empty() || title.chars().count() > 256 {
            return Err(Failure::invalid(
                "Supply a TMDB search title of 1–256 characters.",
            ));
        }
        let mut args = vec!["metadata", "search"];
        if let Some(kind) = input.media_type {
            args.extend([
                "--type",
                match kind {
                    MediaType::Movie => "movie",
                    MediaType::Tv => "tv",
                },
            ]);
        }
        args.extend(["--", title]);
        let mut result = self.read_change(&input.data_dir, &args).await?;
        result["networkScope"] = json!("tmdb");
        Ok(result)
    }

    pub(crate) async fn tasks(&self, input: TasksInput) -> Result<Value> {
        match input.query {
            TaskQuery::List { limit, cursor } => {
                let mut args = vec!["task".into(), "list".into()];
                add_page(&mut args, limit, cursor)?;
                let args = args.iter().map(String::as_str).collect::<Vec<_>>();
                self.read_change(&input.data_dir, &args).await
            }
            TaskQuery::Get { job_id } => {
                stable_id(&job_id)?;
                self.read_change(&input.data_dir, &["task", "get", &job_id])
                    .await
            }
            TaskQuery::Wait { job_id, seconds } => {
                stable_id(&job_id)?;
                require_root(&input.data_dir)?;
                let seconds = seconds.unwrap_or(5);
                if !(1..=30).contains(&seconds) {
                    return Err(Failure::invalid("Wait for 1–30 seconds per call."));
                }
                cli::version(&self.spc).await?;
                let until = Instant::now() + Duration::from_secs(seconds.into());
                loop {
                    let job =
                        cli::query(&self.spc, &["task", "get", &job_id], Some(&input.data_dir))
                            .await?;
                    let state = job.data["state"].as_str().ok_or_else(Failure::response)?;
                    if state != "running" || Instant::now() >= until {
                        return Ok(
                            json!({"status":"observed","waitExpired":state=="running","data":job.data}),
                        );
                    }
                    tokio::time::sleep(Duration::from_millis(400)).await;
                }
            }
        }
    }
}
