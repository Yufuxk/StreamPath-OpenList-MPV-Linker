use std::{
    io::{self, Read},
    path::{Path, PathBuf},
    time::Duration,
};

use rusqlite::OptionalExtension;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    history,
    mcp_contract::{Invocation, Operation, Proposal, Review},
    mcp_policy::{Autonomy, Risk, Route},
    protocol::{Error, Response, Result, request_id},
    store::{ROOT_ENABLED, Root, revision},
    task::{self, Work},
};

#[derive(clap::Subcommand)]
pub(crate) enum Command {
    Preview,
    Inspect,
    Execute,
}

pub(crate) fn unsupported() -> Error {
    Error::new(
        "MCP_OPERATION_UNSUPPORTED",
        2,
        "This operation is outside the guarded workflow.",
    )
}

pub(crate) fn supported_playlist(kind: &str) -> bool {
    matches!(
        kind,
        "playlist.create" | "playlist.rename" | "playlist.reorder" | "playlist.delete"
    )
}

pub(crate) fn supported_plan(kind: &str) -> bool {
    supported_playlist(kind)
        || matches!(
            kind,
            "history.revert"
                | "relation.update"
                | "relation.revert"
                | "favorite.update"
                | "favorite.revert"
                | "collection.update"
                | "collection.revert"
                | "metadata.confirm"
                | "metadata.confirm-revert"
                | "metadata.correct"
                | "metadata.correct-revert"
                | "library.scan.revert"
                | "source.create"
                | "source.update"
                | "source.revert"
                | "root.update"
                | "root.revert"
                | "config.update"
                | "config.revert"
        )
}

fn input<T: DeserializeOwned>() -> Result<T> {
    const LIMIT: u64 = 2 * 1024 * 1024;
    let mut bytes = Vec::new();
    io::stdin().lock().take(LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > LIMIT {
        return Err(Error::invalid(
            "request",
            "The MCP invocation exceeds the input limit.",
        ));
    }
    serde_json::from_slice(&bytes)
        .map_err(|_| Error::invalid("request", "The MCP invocation is invalid."))
}

fn make(
    root: &Root,
    timeout: Duration,
    draft: &Value,
    dry_run: bool,
    playlist: bool,
    verify: history::PlanCheck<'_>,
) -> Result<Response> {
    let domain = match draft["kind"].as_str() {
        Some(kind) if playlist && supported_playlist(kind) => "playlist",
        Some("relation.update") if !playlist => "relation",
        Some("favorite.update") if !playlist => "favorite",
        Some("collection.update") if !playlist => "collection",
        Some("metadata.confirm" | "metadata.correct") if !playlist => "metadata",
        Some("source.create" | "source.update") if !playlist => "source",
        Some("root.update") if !playlist => "root",
        Some("config.update") if !playlist => "config",
        _ => return Err(unsupported()),
    };
    let bytes = serde_json::to_vec(draft)
        .map_err(|_| Error::invalid("draft", "The change draft is invalid."))?;
    if domain == "config" {
        if draft
            .pointer("/payload/changes")
            .and_then(Value::as_array)
            .is_some_and(|rows| rows.iter().any(|row| row["key"] == "mcp.autonomyLevel"))
        {
            return Err(unsupported());
        }
        let mut result = crate::settings::make_checked(root, timeout, &bytes, dry_run, verify)?;
        config_review(root, &mut result)?;
        return Ok(result);
    }
    history::make_checked(root, timeout, &bytes, dry_run, domain, verify)
}

fn preview_revert(root: &Root, timeout: Duration, commit_id: &str) -> Result<Response> {
    let id = request_id(Some(commit_id))?;
    if let Some(mut result) = crate::settings::revert_checked(root, timeout, &id, true, None)? {
        config_review(root, &mut result)?;
        return Ok(result);
    }
    let preview = history::revert(root, timeout, &id, true)?;
    if !preview.data["kind"].as_str().is_some_and(supported_plan) {
        return Err(unsupported());
    }
    Ok(preview)
}

fn config_review(root: &Root, response: &mut Response) -> Result<()> {
    let changes = response.data["changes"]
        .as_array()
        .ok_or_else(|| Error::integrity("The settings plan is invalid."))?;
    if changes.iter().any(|row| row["key"] == "mcp.autonomyLevel") {
        return Err(unsupported());
    }
    response.data["rootId"] = root.marker()?["rootId"].clone();
    response.data["impact"] = json!({"changes":response.data["changes"]});
    Ok(())
}

fn preview(root: &Root, timeout: Duration, operation: &Operation) -> Result<Response> {
    match operation {
        Operation::SavePlaylistPlan { draft } | Operation::CommitPlaylistChange { draft } => {
            make(root, timeout, draft, true, true, None)
        }
        Operation::SaveDomainPlan { draft } | Operation::CommitDomainChange { draft } => {
            make(root, timeout, draft, true, false, None)
        }
        Operation::CreateManualWork { draft } => {
            crate::metadata::manual_draft(root, timeout, draft.clone(), true, "")
        }
        Operation::Manage {
            command: crate::mcp_contract::administration::Administration::PrepareRestore { file },
        } => {
            if !file.is_absolute() {
                return Err(Error::invalid("file", "Specify an absolute archive path."));
            }
            crate::backup::plan_restore_checked(root, timeout, file, true, true, None)
        }
        Operation::PrepareRevert { commit_id } => preview_revert(root, timeout, commit_id),
        _ => Err(unsupported()),
    }
}

fn task_work(
    root: &Root,
    timeout: Duration,
    operation: &Operation,
) -> Result<(Work, Option<Value>)> {
    let work = match operation {
        Operation::ScanRoot { root_id } => Work::Scan { root: *root_id },
        Operation::ScrapeRoot { root_id, limit } if (1..=100).contains(limit) => Work::Scrape {
            root: *root_id,
            limit: *limit,
        },
        Operation::ScrapeRoot { .. } => {
            return Err(Error::invalid(
                "limit",
                "Use a scrape limit between 1 and 100.",
            ));
        }
        Operation::ResumeTask { job_id } | Operation::CancelTask { job_id } => {
            let job = task::get(root, timeout, job_id)?.data;
            let state = job["state"].as_str();
            let allowed = if matches!(operation, Operation::CancelTask { .. }) {
                state == Some("running")
            } else {
                matches!(state, Some("cancelled" | "failed" | "interrupted"))
            };
            if !allowed {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The task is no longer in an eligible state. Read its status.",
                ));
            }
            let root = job["rootId"]
                .as_i64()
                .ok_or_else(|| Error::integrity("Task has no catalog root."))?;
            let work = match job["kind"].as_str() {
                Some("library.scan") => Work::Scan { root },
                Some("library.scrape") => Work::Scrape {
                    root,
                    limit: job["limit"]
                        .as_u64()
                        .and_then(|value| u32::try_from(value).ok())
                        .ok_or_else(|| Error::integrity("Task has no scrape limit."))?,
                },
                _ => return Err(unsupported()),
            };
            return Ok((
                work,
                Some(
                    json!({"jobId":job["id"],"taskKind":job["kind"],"state":job["state"],"createdAt":job["createdAt"]}),
                ),
            ));
        }
        _ => return Err(unsupported()),
    };
    Ok((work, None))
}

pub(crate) fn export_path(root: &Root, file: &Path) -> Result<PathBuf> {
    let leaf = file.file_name().filter(|leaf| {
        !leaf.to_string_lossy().ends_with(['.', ' ']) && !leaf.to_string_lossy().contains(':')
    });
    let (Some(leaf), Some(parent)) = (leaf, file.parent().filter(|parent| parent.is_absolute()))
    else {
        return Err(Error::invalid(
            "file",
            "Specify the absolute path of a new export file.",
        ));
    };
    let parent = parent.canonicalize()?;
    if parent.starts_with(root.path.canonicalize()?)
        || parent.ancestors().any(|ancestor| {
            ancestor
                .join("config")
                .join("stream_path_config.json")
                .is_file()
                || ancestor.join("stream_path_config.json").is_file()
        })
    {
        return Err(Error::invalid(
            "file",
            "Export outside StreamPath data directories.",
        ));
    }
    let file = parent.join(leaf);
    match file.symlink_metadata() {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(file),
        Err(error) => Err(error.into()),
        Ok(_) => Err(Error::invalid(
            "file",
            "The export destination already exists.",
        )),
    }
}

fn review(root: &Root, timeout: Duration, proposal: &Proposal) -> Result<Review> {
    review_with_export(root, timeout, proposal, None)
}

fn review_with_export(
    root: &Root,
    timeout: Duration,
    proposal: &Proposal,
    export: Option<(&Response, &[u8])>,
) -> Result<Review> {
    if let Operation::Manage { command } = &proposal.operation {
        return crate::mcp_admin::review(root, timeout, proposal, command);
    }
    if matches!(proposal.operation, Operation::ExportPlaylist { .. })
        != (proposal.route == Route::FileOnly)
        || matches!(proposal.operation, Operation::CancelTask { .. })
            != (proposal.route == Route::TaskSignal)
        || proposal.route == Route::Direct
        || (matches!(proposal.operation, Operation::CreateManualWork { .. })
            && proposal.route != Route::OfflineExclusive)
    {
        return Err(unsupported());
    }
    if proposal.operation.is_task() {
        let config = root.read_config()?;
        let (language, autonomy) = policy(&config)?;
        let (work, job) = task_work(root, timeout, &proposal.operation)?;
        let (root_id, limit) = match work {
            Work::Scan { root } => (root, None),
            Work::Scrape { root, limit } => (root, Some(limit)),
        };
        let mut db = root.catalog(timeout)?;
        let tx = db.transaction()?;
        let catalog_revision = revision(&tx)?
            .ok_or_else(|| Error::new("ADOPTION_REQUIRED", 8, "This root has no CLI revision."))?;
        let marker = root.marker()?;
        let instance = request_id(marker["rootId"].as_str())?;
        let mut impact = tx.query_row(&format!(
            "SELECT c.source_id,c.source_kind,c.root_path,c.display_name,c.scan_generation,({ROOT_ENABLED}),
              (SELECT COUNT(*) FROM resources r WHERE r.root_id=c.id)
             FROM catalog_roots c WHERE c.id=?"
        ), [root_id], |row| Ok(json!({
            "scanRootId":root_id,"sourceId":row.get::<_,String>(0)?,"sourceKind":row.get::<_,String>(1)?,
            "path":row.get::<_,String>(2)?,"name":row.get::<_,String>(3)?,"generation":row.get::<_,i64>(4)?,
            "enabled":row.get::<_,bool>(5)?,"currentResources":row.get::<_,i64>(6)?,
        }))).optional()?.ok_or_else(|| Error::not_found("The scan root does not exist."))?;
        let cancelling = proposal.route == Route::TaskSignal;
        if !cancelling
            && (impact["enabled"] != true
                || matches!(impact["sourceKind"].as_str(), Some("jellyfin" | "emby")))
        {
            return Err(unsupported());
        }
        let source_id = impact["sourceId"]
            .as_str()
            .ok_or_else(|| Error::integrity("The scan root has no source identity."))?;
        let source = if cancelling {
            Value::Null
        } else {
            crate::source::find_configured(root, &config, source_id)?
        };
        if !cancelling && (source["enabled"] != true || source["kind"] != impact["sourceKind"]) {
            return Err(Error::new(
                "SOURCE_MISMATCH",
                4,
                "The scan root's source changed or is disabled.",
            ));
        }
        impact["sourceLocation"] = source
            .get("path")
            .or_else(|| source.get("url"))
            .cloned()
            .unwrap_or(Value::Null);
        impact["job"] = json!(job);
        impact["limit"] = json!(limit);
        let stable = if cancelling {
            // 运行中任务可继续发布批次，取消绑定任务身份而非瞬时进度。
            impact["job"].clone()
        } else {
            json!([catalog_revision, impact, source])
        };
        let data_dir = root.display();
        let kind = match proposal.operation {
            Operation::CancelTask { .. } => "task.cancel",
            Operation::ResumeTask { .. } => "task.resume",
            _ if limit.is_some() => "library.scrape",
            _ => "library.scan",
        }
        .to_owned();
        let risk = Risk::BatchWrite;
        let serialized = json!([
            data_dir, instance, language, autonomy, proposal, risk, stable,
        ]);
        let binding = format!("{:x}", Sha256::digest(serialized.to_string()));
        return Ok(Review {
            data_dir,
            root_id: instance,
            revision: catalog_revision,
            language,
            autonomy,
            route: proposal.route,
            risk,
            kind,
            impact,
            binding,
        });
    }
    let (preview, plan_hash) = match &proposal.operation {
        Operation::ExportPlaylist { playlist_id, file } => {
            let prepared;
            let (response, contents) = match export {
                Some(export) => export,
                None => {
                    let output = export_path(root, file)?;
                    prepared =
                        crate::playlist::prepare_export(root, timeout, playlist_id, &output)?;
                    (&prepared.0, prepared.1.as_slice())
                }
            };
            (
                Response {
                    revision: response.revision,
                    ..Response::item(
                        json!({"kind":"playlist.export","rootId":root.marker()?["rootId"],"impact":response.data}),
                    )
                },
                Some(format!("{:x}", Sha256::digest(contents))),
            )
        }
        Operation::ApplyPlan { plan_id } => {
            let id = request_id(Some(plan_id))?;
            if let Some(mut response) = crate::settings::get(root, timeout, &id)? {
                config_review(root, &mut response)?;
                if response.data["appliedRevision"].is_number()
                    || response.revision != revision(&root.catalog(timeout)?)?
                {
                    return Err(Error::new(
                        "CONFLICT",
                        4,
                        "The settings plan is stale or already applied.",
                    ));
                }
                let identity = format!("{:x}", Sha256::digest(response.data.to_string()));
                (response, Some(identity))
            } else {
                let (preview, hash) = history::reviewed_mcp_plan(root, timeout, &id)?;
                (preview, Some(hash))
            }
        }
        Operation::CreateManualWork { .. } => {
            let mut response = preview(root, timeout, &proposal.operation)?;
            response.data = json!({"kind":"metadata.manual-create","rootId":root.marker()?["rootId"],"impact":response.data});
            (response, None)
        }
        operation => (preview(root, timeout, operation)?, None),
    };
    review_plan(root, proposal, &preview, plan_hash.as_deref())
}

pub(crate) fn policy(config: &Value) -> Result<(String, Autonomy)> {
    let autonomy = Autonomy::read(config).ok_or_else(|| {
        Error::new(
            "MCP_POLICY_INVALID",
            7,
            "Select a valid MCP autonomy level before using guarded writes.",
        )
    })?;
    Ok((
        config["language"].as_str().unwrap_or("zh-CN").to_owned(),
        autonomy,
    ))
}

fn review_plan(
    root: &Root,
    proposal: &Proposal,
    preview: &Response,
    plan_hash: Option<&str>,
) -> Result<Review> {
    let (language, autonomy) = policy(&root.read_config()?)?;
    let revision = preview
        .revision
        .ok_or_else(|| Error::integrity("The reviewed operation has no catalog revision."))?;
    let data_dir = root.display();
    let root_id = request_id(
        preview.data["rootId"]
            .as_str()
            .ok_or_else(|| Error::integrity("The reviewed operation has no root identity."))
            .map(Some)?,
    )?;
    let kind = preview.data["kind"]
        .as_str()
        .ok_or_else(|| Error::integrity("The reviewed operation has no operation kind."))?
        .to_owned();
    let mut impact = preview.data["impact"].clone();
    if impact["requiresOffline"] == true && proposal.route != Route::OfflineExclusive {
        return Err(Error::new(
            "OFFLINE_REQUIRED",
            7,
            "Review this change as an exclusive offline operation.",
        ));
    }
    if kind == "playlist.create" && plan_hash.is_none() {
        // 新建预演会生成临时 ID，授权绑定实际条目而非预演占位标识。
        impact
            .as_object_mut()
            .ok_or_else(|| Error::integrity("The playlist impact is invalid."))?
            .remove("playlistId");
        for item in impact["after"]["items"]
            .as_array_mut()
            .ok_or_else(|| Error::integrity("The playlist item list is invalid."))?
        {
            item.as_object_mut()
                .ok_or_else(|| Error::integrity("A playlist entry is invalid."))?
                .remove("entryId");
        }
    }
    let destructive = matches!(kind.as_str(), "relation.update" | "relation.revert")
        && impact["after"]
            .as_array()
            .is_some_and(|items| items.iter().any(|item| item["value"].is_null()));
    if matches!(
        proposal.operation,
        Operation::SaveDomainPlan { .. } | Operation::CommitDomainChange { .. }
    ) {
        if kind == "favorite.update" {
            for item in impact["after"].as_array_mut().expect("favorite targets") {
                item["value"] = json!(!item["value"].is_null());
            }
        }
        if matches!(kind.as_str(), "collection.update" | "relation.update") {
            let before = impact["before"]
                .as_array()
                .expect("original organization targets")
                .clone();
            for (original, target) in before.iter().zip(
                impact["after"]
                    .as_array_mut()
                    .expect("new organization targets"),
            ) {
                if original["value"].is_null() && original.get("id").is_some() {
                    target["id"] = Value::Null;
                }
            }
            for target in impact["before"]
                .as_array_mut()
                .expect("original organization targets")
            {
                if target["value"].is_null() && target.get("id").is_some() {
                    target["id"] = Value::Null;
                }
            }
        }
    }
    let risk = if preview.data["requiresConfirmation"] == true || destructive {
        Risk::High
    } else if kind.starts_with("metadata.")
        || kind.starts_with("relation.")
        || (kind.starts_with("favorite.")
            && impact["after"]
                .as_array()
                .is_some_and(|items| items.len() > 1))
    {
        Risk::BatchWrite
    } else {
        Risk::LowRiskWrite
    };
    let serialized = json!([
        data_dir, root_id, revision, language, autonomy, proposal, plan_hash, impact, risk
    ]);
    let binding = format!("{:x}", Sha256::digest(serialized.to_string()));
    Ok(Review {
        data_dir,
        root_id,
        revision,
        language,
        autonomy,
        route: proposal.route,
        risk,
        kind,
        impact,
        binding,
    })
}

fn validate(root: &Root, timeout: Duration, invocation: &Invocation) -> Result<Review> {
    validate_review(review(root, timeout, &invocation.proposal)?, invocation)
}

pub(crate) fn validate_review(review: Review, invocation: &Invocation) -> Result<Review> {
    if review.binding != invocation.binding {
        return Err(Error::new(
            "MCP_REVIEW_CHANGED",
            4,
            "The approved target, policy, revision or plan changed. Review the operation again.",
        ));
    }
    if review.needs_confirmation() && !invocation.user_confirmed {
        return Err(Error::new(
            "CONFIRMATION_REQUIRED",
            7,
            "The MCP user must approve this operation before it can run.",
        ));
    }
    Ok(review)
}

pub(crate) fn run(root: &Root, timeout: Duration, id: &str, command: Command) -> Result<Response> {
    match command {
        Command::Preview => preview(root, timeout, &input::<Operation>()?),
        Command::Inspect => {
            let proposal = input()?;
            Ok(Response::item(json!(review(root, timeout, &proposal)?)))
        }
        Command::Execute => {
            let invocation: Invocation = input()?;
            if let Operation::Manage {
                command:
                    crate::mcp_contract::administration::Administration::SetCredential { scope },
            } = &invocation.proposal.operation
            {
                let scope = scope.clone();
                return crate::mcp_admin::credential(root, timeout, id, invocation, &scope);
            }
            validate(root, timeout, &invocation)?;
            match invocation.proposal.route {
                Route::OnlineOnly => {
                    #[cfg(windows)]
                    return crate::gui_bridge::forward(
                        Err(Error::busy(
                            "Online-only execution requires the GUI bridge for this data directory.",
                        )),
                        root,
                        id,
                        timeout,
                        || Ok(crate::gui_bridge::Action::McpWrite { invocation }),
                    );
                    #[cfg(not(windows))]
                    return Err(Error::new(
                        "UNSUPPORTED",
                        2,
                        "Online-only execution requires Windows.",
                    ));
                }
                Route::OfflineExclusive => {
                    if matches!(
                        invocation.proposal.operation,
                        Operation::Manage {
                            command:
                                crate::mcp_contract::administration::Administration::Initialize
                        }
                    ) {
                        return execute(root, timeout, id, invocation, Route::OfflineExclusive);
                    }
                    let owned = root.claim_exclusive()?;
                    execute(&owned, timeout, id, invocation, Route::OfflineExclusive)
                }
                Route::FileOnly => execute(root, timeout, id, invocation, Route::FileOnly),
                Route::TaskSignal => execute(root, timeout, id, invocation, Route::TaskSignal),
                Route::Direct => execute(root, timeout, id, invocation, Route::Direct),
            }
        }
    }
}

#[cfg(windows)]
pub(crate) fn syncs_config(
    root: &Root,
    timeout: Duration,
    invocation: &Invocation,
) -> Result<bool> {
    match &invocation.proposal.operation {
        Operation::ApplyPlan { plan_id } => {
            let id = request_id(Some(plan_id))?;
            Ok(crate::settings::get(root, timeout, &id)?.is_some()
                || matches!(
                    history::edit_kind(root, timeout, &id)?.as_deref(),
                    Some("source.create" | "source.update" | "source.revert")
                ))
        }
        Operation::CommitDomainChange { draft } => Ok(matches!(
            draft["kind"].as_str(),
            Some("config.update" | "source.create" | "source.update")
        )),
        Operation::Manage {
            command: crate::mcp_contract::administration::Administration::AddSource { .. },
        } => Ok(true),
        _ => Ok(false),
    }
}

pub(crate) fn execute(
    root: &Root,
    timeout: Duration,
    id: &str,
    invocation: Invocation,
    route: Route,
) -> Result<Response> {
    if invocation.proposal.route != route {
        return Err(Error::new(
            "MCP_MODE_MISMATCH",
            7,
            "The execution route differs from the reviewed route.",
        ));
    }
    if let Operation::Manage { command } = &invocation.proposal.operation {
        return crate::mcp_admin::execute(root, timeout, id, &invocation, command);
    }
    if let Operation::ExportPlaylist { playlist_id, file } = &invocation.proposal.operation {
        let output = export_path(root, file)?;
        let (response, contents) =
            crate::playlist::prepare_export(root, timeout, playlist_id, &output)?;
        let review = review_with_export(
            root,
            timeout,
            &invocation.proposal,
            Some((&response, &contents)),
        )?;
        validate_review(review, &invocation)?;
        crate::store::create_file(&output, &contents)?;
        return Ok(response);
    }
    // 保存时在生成计划的同一事务内复核，防止预演与落盘之间的对象变化。
    let verify = |preview: &Response| {
        if matches!(
            preview.data["kind"].as_str(),
            Some("config.update" | "config.revert")
        ) {
            let mut normalized = Response {
                revision: preview.revision,
                ..Response::item(preview.data.clone())
            };
            config_review(root, &mut normalized)?;
            return validate_review(
                review_plan(root, &invocation.proposal, &normalized, None)?,
                &invocation,
            )
            .map(|_| ());
        }
        validate_review(
            review_plan(root, &invocation.proposal, preview, None)?,
            &invocation,
        )
        .map(|_| ())
    };
    match &invocation.proposal.operation {
        Operation::SavePlaylistPlan { draft } => {
            return make(root, timeout, draft, false, true, Some(&verify));
        }
        Operation::SaveDomainPlan { draft } => {
            return make(root, timeout, draft, false, false, Some(&verify));
        }
        Operation::CommitPlaylistChange { draft } | Operation::CommitDomainChange { draft } => {
            let playlist = draft["kind"].as_str().is_some_and(supported_playlist);
            let plan = make(root, timeout, draft, false, playlist, Some(&verify))?;
            let plan_id = plan.data["planId"]
                .as_str()
                .ok_or_else(|| Error::integrity("The saved change plan has no ID."))?;
            return apply(root, timeout, id, plan_id, route).map_err(|mut error| {
                error.details = Some(Box::new(
                    json!({"savedPlanId":plan_id,"requestId":id,"cause":error.details}),
                ));
                error
            });
        }
        Operation::PrepareRevert { commit_id } => {
            let id = request_id(Some(commit_id))?;
            if let Some(mut response) =
                crate::settings::revert_checked(root, timeout, &id, false, Some(&verify))?
            {
                config_review(root, &mut response)?;
                return Ok(response);
            }
            return history::revert_checked(
                root,
                timeout,
                &request_id(Some(commit_id))?,
                false,
                Some(&verify),
            );
        }
        _ => {}
    }
    validate(root, timeout, &invocation)?;
    match invocation.proposal.operation {
        Operation::ApplyPlan { plan_id } => {
            apply(root, timeout, id, &request_id(Some(&plan_id))?, route)
        }
        Operation::CreateManualWork { draft } => {
            crate::metadata::manual_draft(root, timeout, draft, false, id)
        }
        Operation::CancelTask { job_id } => task::cancel(root, timeout, &job_id),
        operation @ (Operation::ScanRoot { .. }
        | Operation::ScrapeRoot { .. }
        | Operation::ResumeTask { .. }) => {
            let (work, job) = task_work(root, timeout, &operation)?;
            let id = operation.job_id(id);
            let resume = job.is_some();
            #[cfg(windows)]
            if route == Route::OnlineOnly {
                return crate::gui_bridge::start_task(work, timeout, id, resume);
            }
            work.run(root, timeout, id, resume, || {})
        }
        _ => unreachable!("export and plan creation were handled before applying a write"),
    }
}

fn apply(
    root: &Root,
    timeout: Duration,
    id: &str,
    plan_id: &str,
    route: Route,
) -> Result<Response> {
    if let Some(mut plan) = crate::settings::get(root, timeout, plan_id)? {
        config_review(root, &mut plan)?;
        return crate::settings::apply_checked(root, timeout, plan_id, id, true)?
            .ok_or_else(unsupported);
    }
    let (preview, _) = history::reviewed_mcp_plan(root, timeout, plan_id)?;
    let digest = preview.data["confirmationDigest"].as_str();
    history::apply(
        root,
        timeout,
        plan_id,
        digest,
        id,
        route == Route::OfflineExclusive,
    )
}
