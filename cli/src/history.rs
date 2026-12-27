use std::{
    io::{self, Read},
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    catalog::{Page, PageArgs},
    config_tx::{self, Approval},
    metadata::ReviewChange,
    metadata_edit::Correction,
    organize,
    playlist::{self, Snapshot},
    protocol::{Error, Response, Result, request_id},
    relation, scan_history, source_edit,
    store::{Root, read_bounded, revision},
};

const PLAN_LIMIT: u64 = 1024 * 1024;
const PLAN_DURATION: i64 = 24 * 60 * 60;
const HISTORY_COLUMNS: &[(&str, &str)] = &[
    ("revision", "Revision"),
    ("commitId", "Commit"),
    ("kind", "Kind"),
    ("actor", "Actor"),
    ("createdAt", "Created"),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Draft {
    schema_version: u64,
    kind: String,
    base_revision: i64,
    payload: Value,
}

#[derive(Serialize, Deserialize)]
struct Plan {
    base_revision: i64,
    root_id: String,
    expires_at: i64,
    kind: String,
    confirm: bool,
    change: Change,
}

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum Change {
    Playlist(Box<playlist::Change>),
    Edit(source_edit::Change),
    Review { review: ReviewChange },
    Correction { correction: Box<Correction> },
    Relations { relations: relation::Batch },
    Organize { organize: organize::Batch },
    Scan { scan: scan_history::Revert },
}

pub fn read_draft(file: &Path) -> Result<Vec<u8>> {
    let input = if file.as_os_str() == "-" {
        let mut bytes = Vec::new();
        io::stdin()
            .lock()
            .take(PLAN_LIMIT + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > PLAN_LIMIT {
            return Err(Error::invalid("file", "The plan exceeds the input limit."));
        }
        bytes
    } else {
        read_bounded(file, PLAN_LIMIT)?
    };
    Ok(input)
}

pub fn make(
    root: &Root,
    timeout: Duration,
    input: &[u8],
    dry_run: bool,
    domain: &str,
) -> Result<Response> {
    make_checked(root, timeout, input, dry_run, domain, None)
}

pub(crate) type PlanCheck<'a> = Option<&'a dyn Fn(&Response) -> Result<()>>;

pub(crate) fn make_checked(
    root: &Root,
    timeout: Duration,
    input: &[u8],
    dry_run: bool,
    domain: &str,
    verify: PlanCheck<'_>,
) -> Result<Response> {
    let bytes = input.strip_prefix(b"\xef\xbb\xbf").unwrap_or(input);
    if bytes.len() as u64 > PLAN_LIMIT {
        return Err(Error::invalid("file", "The plan exceeds the input limit."));
    }
    let draft: Draft = serde_json::from_slice(bytes)
        .map_err(|_| Error::invalid("file", "The file does not conform to the CLI plan schema."))?;
    let supported = match domain {
        "source" => matches!(draft.kind.as_str(), "source.create" | "source.update"),
        "root" => draft.kind == "root.update",
        "metadata" => matches!(draft.kind.as_str(), "metadata.confirm" | "metadata.correct"),
        "playlist" => draft.kind.starts_with("playlist."),
        "relation" => draft.kind == relation::KIND,
        "favorite" => draft.kind == "favorite.update",
        "collection" => draft.kind == "collection.update",
        _ => unreachable!("Only supported command domains create plans"),
    };
    if draft.schema_version != 1 || !supported {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "The selected plan schema or kind is not supported by this command.",
        ));
    }
    let build = |db: &Connection| -> Result<Plan> {
        verify_revision(db, draft.base_revision)?;
        let change = match domain {
            "playlist" => Change::Playlist(Box::new(playlist::prepare(
                db,
                &draft.kind,
                draft.payload,
                now()?.saturating_mul(1000),
            )?)),
            "metadata" if draft.kind == "metadata.confirm" => Change::Review {
                review: ReviewChange::prepare(db, draft.payload)?,
            },
            "metadata" => Change::Correction {
                correction: Box::new(Correction::prepare(db, draft.payload, timeout)?),
            },
            "relation" => Change::Relations {
                relations: relation::Batch::prepare(db, draft.payload)?,
            },
            "favorite" | "collection" => Change::Organize {
                organize: organize::Batch::prepare(root, db, domain, draft.payload)?,
            },
            _ => Change::Edit(source_edit::prepare(root, db, &draft.kind, draft.payload)?),
        };
        Ok(Plan {
            base_revision: draft.base_revision,
            root_id: instance_id(root)?,
            expires_at: now()? + PLAN_DURATION,
            confirm: draft.kind == "playlist.delete"
                || matches!(&change, Change::Organize { organize } if organize.deletes_collection()),
            kind: draft.kind,
            change,
        })
    };
    save_or_preview(root, timeout, dry_run, build, verify)
}

pub fn revert(root: &Root, timeout: Duration, commit: &str, dry_run: bool) -> Result<Response> {
    revert_checked(root, timeout, commit, dry_run, None)
}

pub(crate) fn revert_checked(
    root: &Root,
    timeout: Duration,
    commit: &str,
    dry_run: bool,
    verify: PlanCheck<'_>,
) -> Result<Response> {
    save_or_preview(
        root,
        timeout,
        dry_run,
        |db| {
            let current = current_revision(db)?;
            let target = commit;
            let commit = get_record(db, "commit_id", target)?.unwrap_or_default();
            let kind = commit["kind"].as_str().unwrap_or_default();
            let job = if matches!(kind, scan_history::KIND | scan_history::BATCH_KIND) {
                commit["result"]["jobId"].as_str()
            } else if commit.is_null()
                && db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM cli_jobs WHERE id=? AND kind=?)",
                    params![target, scan_history::KIND],
                    |row| row.get::<_, bool>(0),
                )?
            {
                Some(target)
            } else {
                None
            };
            if let Some(job) = job {
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: scan_history::REVERT_KIND.to_owned(),
                    confirm: true,
                    change: Change::Scan {
                        scan: scan_history::Revert::prepare(root, db, job)?,
                    },
                });
            }
            if commit.is_null() {
                return Err(Error::not_found("The commit or scan task does not exist."));
            }
            if matches!(kind, "metadata.confirm" | "metadata.confirm-revert") {
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: "metadata.confirm-revert".to_owned(),
                    confirm: false,
                    change: Change::Review {
                        review: ReviewChange::reverse(db, &commit)?,
                    },
                });
            }
            if matches!(kind, "metadata.correct" | "metadata.correct-revert") {
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: "metadata.correct-revert".to_owned(),
                    confirm: false,
                    change: Change::Correction {
                        correction: Box::new(Correction::reverse(db, &commit)?),
                    },
                });
            }
            if matches!(kind, relation::KIND | relation::REVERT_KIND) {
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: relation::REVERT_KIND.to_owned(),
                    confirm: false,
                    change: Change::Relations {
                        relations: relation::Batch::reverse(db, &commit)?,
                    },
                });
            }
            if matches!(
                kind,
                "favorite.update" | "favorite.revert" | "collection.update" | "collection.revert"
            ) {
                let organize = organize::Batch::reverse(db, &commit)?;
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: if kind.starts_with("favorite.") {
                        "favorite.revert"
                    } else {
                        "collection.revert"
                    }
                    .to_owned(),
                    confirm: organize.deletes_collection(),
                    change: Change::Organize { organize },
                });
            }
            if matches!(
                kind,
                "source.create" | "source.update" | "source.revert" | "root.update" | "root.revert"
            ) {
                let change = source_edit::reverse(root, db, &commit)?;
                let kind = if change.is_source() {
                    "source.revert"
                } else {
                    "root.revert"
                };
                return Ok(Plan {
                    base_revision: current,
                    root_id: instance_id(root)?,
                    expires_at: now()? + PLAN_DURATION,
                    kind: kind.to_owned(),
                    confirm: false,
                    change: Change::Edit(change),
                });
            }
            if !kind.starts_with("playlist.") && kind != "history.revert" {
                return Err(Error::new(
                    "UNSUPPORTED",
                    2,
                    "This commit has no supported semantic inverse.",
                ));
            }
            let playlist_id = commit
                .pointer("/result/playlistId")
                .and_then(Value::as_str)
                .ok_or_else(|| Error::integrity("The commit has no playlist ID."))?;
            let parse = |field: &str| {
                serde_json::from_value::<Option<Snapshot>>(commit[field].clone()).map_err(|_| {
                    Error::integrity("A stored commit has an invalid playlist snapshot.")
                })
            };
            let change = playlist::Change::reverse(
                playlist_id.to_owned(),
                parse("before")?,
                parse("after")?,
            );
            change.verify(db)?;
            Ok(Plan {
                base_revision: current,
                root_id: instance_id(root)?,
                expires_at: now()? + PLAN_DURATION,
                kind: "history.revert".to_owned(),
                confirm: change.after.is_none(),
                change: Change::Playlist(Box::new(change)),
            })
        },
        verify,
    )
}

fn save_or_preview(
    root: &Root,
    timeout: Duration,
    dry_run: bool,
    build: impl FnOnce(&Connection) -> Result<Plan>,
    verify: PlanCheck<'_>,
) -> Result<Response> {
    if dry_run {
        let mut db = root.catalog(timeout)?;
        let db = db.transaction()?;
        let plan = build(&db)?;
        return Ok(plan_response(None, &plan, None, "validated"));
    }
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    // 预检先持有读快照，避免大扫描组在校验期间挡住 GUI 写入。
    let tx = db.transaction()?;
    let plan = build(&tx)?;
    if let Some(verify) = verify {
        verify(&plan_response(None, &plan, None, "validated"))?;
    }
    let plan_id = request_id(None)?;
    let body = encode(&plan)?;
    let created = now()?;
    tx.execute(
        "INSERT INTO cli_plans (plan_id,kind,body_json,created_at,expires_at) VALUES (?,?,?,?,?)",
        params![plan_id, plan.kind, body, created, plan.expires_at],
    )?;
    tx.commit()?;
    Ok(plan_response(
        Some(&plan_id),
        &plan,
        Some(&digest(&body)),
        "planned",
    ))
}

fn plan_response(
    id: Option<&str>,
    plan: &Plan,
    hash: Option<&str>,
    status: &'static str,
) -> Response {
    Response {
        status,
        revision: Some(plan.base_revision),
        ..Response::item(json!({
            "planId":id,"kind":plan.kind,"rootId":plan.root_id,"expiresAtEpochSeconds":plan.expires_at,
            "confirmationDigest":if plan.confirm { hash } else { None },
            "requiresConfirmation":plan.confirm,"impact":match &plan.change {
                Change::Playlist(change) => change.overview(),
                Change::Edit(change) => change.overview(),
                Change::Review { review } => json!({"before":review.before,"after":review.after}),
                Change::Correction { correction } => correction.overview(),
                Change::Relations { relations } => relations.overview(),
                Change::Organize { organize } => organize.overview(),
                Change::Scan { scan } => json!({"jobId":scan.job_id,"rootId":scan.root_id,
                    "batches":scan.batches,"resourcesRestored":scan.changed,"resourcesRetained":scan.retained}),
            }
        }))
    }
}

pub fn plan(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let db = root.catalog(timeout)?;
    current_revision(&db)?;
    let (plan, body, applied) = load(&db, id)?;
    let mut result = plan_response(Some(id), &plan, Some(&digest(&body)), "planned");
    result.data["appliedRevision"] = json!(applied);
    Ok(result)
}

pub(crate) fn reviewed_mcp_plan(
    root: &Root,
    timeout: Duration,
    id: &str,
) -> Result<(Response, String)> {
    let db = root.catalog(timeout)?;
    let kind: Option<String> = db
        .query_row("SELECT kind FROM cli_plans WHERE plan_id=?", [id], |row| {
            row.get(0)
        })
        .optional()?;
    let Some(kind) = kind else {
        return Err(Error::not_found("The plan does not exist."));
    };
    if !crate::mcp_write::supported_plan(&kind) {
        return Err(crate::mcp_write::unsupported());
    }
    let (plan, body, applied) = load(&db, id)?;
    if applied.is_some() || now()? >= plan.expires_at {
        return Err(Error::new(
            "CONFLICT",
            4,
            "This plan has expired or was already applied.",
        ));
    }
    let matches_kind = match &plan.change {
        Change::Playlist(_) => {
            crate::mcp_write::supported_playlist(&kind) || kind == "history.revert"
        }
        Change::Review { .. } => matches!(
            kind.as_str(),
            "metadata.confirm" | "metadata.confirm-revert"
        ),
        Change::Correction { .. } => matches!(
            kind.as_str(),
            "metadata.correct" | "metadata.correct-revert"
        ),
        Change::Relations { .. } => matches!(kind.as_str(), "relation.update" | "relation.revert"),
        Change::Organize { .. } => matches!(
            kind.as_str(),
            "favorite.update" | "favorite.revert" | "collection.update" | "collection.revert"
        ),
        Change::Scan { .. } => kind == "library.scan.revert",
        Change::Edit(change) if change.is_source() => matches!(
            kind.as_str(),
            "source.create" | "source.update" | "source.revert"
        ),
        Change::Edit(_) => matches!(kind.as_str(), "root.update" | "root.revert"),
    };
    if !matches_kind || plan.kind != kind {
        return Err(Error::integrity("The stored plan does not match its kind."));
    }
    if plan.root_id != instance_id(root)? {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The plan belongs to a different data root.",
        ));
    }
    verify_revision(&db, plan.base_revision)?;
    let hash = digest(&body);
    Ok((plan_response(Some(id), &plan, Some(&hash), "planned"), hash))
}

pub fn apply(
    root: &Root,
    timeout: Duration,
    id: &str,
    confirm: Option<&str>,
    request: &str,
    offline: bool,
) -> Result<Response> {
    if matches!(
        edit_kind(root, timeout, id)?.as_deref(),
        Some("source.create" | "source.update" | "source.revert")
    ) {
        let (plan, body, _) = load(&root.catalog(timeout)?, id)?;
        let Change::Edit(change) = plan.change else {
            return Err(Error::integrity("The stored source plan has no edit."));
        };
        if plan.root_id != instance_id(root)? {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The plan belongs to another data root.",
            ));
        }
        let input = json!({"planId":id,"planHash":digest(&body)});
        return config_tx::edit_with_plan(
            root,
            timeout,
            request,
            (change.document(), &plan.kind),
            &input,
            Some(Approval {
                id,
                revision: plan.base_revision,
            }),
            |db, config| change.apply_source(root, db, config, offline),
        );
    }
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let (plan, body, applied) = load(&tx, id)?;
    let plan_hash = digest(&body);
    let input_hash = digest(&format!("{id}:{plan_hash}"));
    if let Some(receipt) = get_record(&tx, "request_id", request)? {
        if receipt["inputHash"] != input_hash {
            return Err(Error::new(
                "IDEMPOTENCY_CONFLICT",
                4,
                "The request ID was already used for a different input.",
            ));
        }
        return committed(receipt);
    }
    if let Some(applied) = applied {
        let receipt = get_revision(&tx, applied)?
            .ok_or_else(|| Error::integrity("An applied plan has no commit."))?;
        return committed(receipt);
    }
    if plan.root_id != instance_id(root)? || now()? >= plan.expires_at {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The plan expired or belongs to another data root.",
        ));
    }
    if plan.confirm && confirm != Some(&plan_hash) {
        return Err(Error::new(
            "CONFIRMATION_REQUIRED",
            7,
            "Confirm this plan using its confirmation digest.",
        )
        .with_hint("Review the details with plan get before applying."));
    }
    verify_revision(&tx, plan.base_revision)?;
    tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
    let (before, after, result) = match &plan.change {
        Change::Playlist(change) => (
            encode(&change.before)?,
            encode(&change.after)?,
            change.apply(&tx)?,
        ),
        Change::Edit(change) => (
            encode(&change.before)?,
            encode(&change.after)?,
            change.apply_root(root, &tx, offline)?,
        ),
        Change::Review { review } => (
            encode(&review.before)?,
            encode(&review.after)?,
            review.apply(&tx)?,
        ),
        Change::Correction { correction } => {
            let (before, after, result) = correction.apply(&tx)?;
            (encode(&before)?, encode(&after)?, result)
        }
        Change::Relations { relations } => (
            encode(&relations.before)?,
            encode(&relations.after)?,
            relations.apply(&tx)?,
        ),
        Change::Organize { organize } => (
            encode(&organize.before)?,
            encode(&organize.after)?,
            organize.apply(root, &tx)?,
        ),
        Change::Scan { scan } => {
            let (before, after, result) = scan.apply(root, &tx)?;
            (encode(&before)?, encode(&after)?, result)
        }
    };
    let next = plan
        .base_revision
        .checked_add(1)
        .ok_or_else(|| Error::integrity("The catalog revision is exhausted."))?;
    let commit_id = request_id(None)?;
    tx.execute(
        "UPDATE cli_state SET revision=?, observe_external=1 WHERE id=1",
        [next],
    )?;
    tx.execute(
        "INSERT INTO cli_commits
          (revision,commit_id,request_id,input_hash,actor,kind,before_json,after_json,result_json)
         VALUES (?,?,?,?,'cli',?,?,?,?)",
        params![
            next,
            commit_id,
            request,
            input_hash,
            plan.kind,
            before,
            after,
            encode(&result)?
        ],
    )?;
    tx.execute(
        "UPDATE cli_plans SET result_revision=? WHERE plan_id=?",
        params![next, id],
    )?;
    tx.commit()?;
    Ok(Response {
        revision: Some(next),
        commit_id: Some(commit_id),
        status: "committed",
        gui_sync: "offline",
        ..Response::item(result)
    })
}

fn committed(receipt: Value) -> Result<Response> {
    let revision = receipt["revision"]
        .as_i64()
        .ok_or_else(|| Error::integrity("A commit has no revision."))?;
    let id = receipt["commitId"]
        .as_str()
        .ok_or_else(|| Error::integrity("A commit has no ID."))?;
    Ok(Response {
        revision: Some(revision),
        commit_id: Some(id.to_owned()),
        status: "committed",
        gui_sync: "offline",
        ..Response::item(receipt["result"].clone())
    })
}

pub fn status(root: &Root, timeout: Duration) -> Result<Response> {
    let db = root.catalog(timeout)?;
    let current = revision(&db)?;
    let commit = if current.is_some_and(|value| value > 0) {
        get_revision(&db, current.unwrap())?
            .and_then(|record| record["commitId"].as_str().map(str::to_owned))
    } else {
        None
    };
    Ok(Response {
        revision: current,
        commit_id: commit,
        ..Response::item(
            json!({"dataRoot":root.display(),"revision":current,"coordinated":current.is_some()}),
        )
    })
}

pub fn log(root: &Root, timeout: Duration, args: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    current_revision(&db)?;
    let page = Page::start(root, &db, "history log", Value::Null, args)?;
    let mut query = db.prepare(
        "SELECT revision,commit_id,request_id,kind,actor,created_at FROM cli_commits
         WHERE (?1=0 OR revision<?1) ORDER BY revision DESC LIMIT ?2",
    )?;
    let items=query.query_map(params![page.after_id()?,page.limit()],|row|Ok(json!({
        "revision":row.get::<_,i64>(0)?,"commitId":row.get::<_,String>(1)?,"requestId":row.get::<_,String>(2)?,
        "kind":row.get::<_,String>(3)?,"actor":row.get::<_,String>(4)?,"createdAt":row.get::<_,String>(5)?,
    })))?.collect::<rusqlite::Result<_>>()?;
    page.finish(items, "revision", HISTORY_COLUMNS)
}

pub fn show(root: &Root, timeout: Duration, id: &str, by_request: bool) -> Result<Response> {
    let db = root.catalog(timeout)?;
    current_revision(&db)?;
    let key = if by_request {
        "request_id"
    } else {
        "commit_id"
    };
    let mut data = get_record(&db, key, id)?
        .ok_or_else(|| Error::not_found("No matching commit has been recorded."))?;
    data.as_object_mut()
        .expect("Commit data is an object.")
        .remove("inputHash");
    Ok(Response {
        revision: data["revision"].as_i64(),
        commit_id: data["commitId"].as_str().map(str::to_owned),
        ..Response::item(data)
    })
}

pub fn diff(
    root: &Root,
    timeout: Duration,
    from: &str,
    to: &str,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    current_revision(&db)?;
    let start = get_record(&db, "commit_id", from)?
        .ok_or_else(|| Error::not_found("The starting commit does not exist."))?;
    let end = get_record(&db, "commit_id", to)?
        .ok_or_else(|| Error::not_found("The ending commit does not exist."))?;
    let start = start["revision"]
        .as_i64()
        .ok_or_else(|| Error::integrity("A commit has no revision."))?;
    let end = end["revision"]
        .as_i64()
        .ok_or_else(|| Error::integrity("A commit has no revision."))?;
    if start > end {
        return Err(Error::invalid(
            "from",
            "The starting commit must precede the ending commit.",
        ));
    }
    let page = Page::start(
        root,
        &db,
        "history diff",
        json!({"from":from,"to":to}),
        args,
    )?;
    let mut query=db.prepare(
        "SELECT revision,commit_id,request_id,input_hash,kind,actor,created_at,before_json,after_json,result_json
         FROM cli_commits WHERE revision>? AND revision<=? ORDER BY revision LIMIT ?"
    )?;
    let raw = query
        .query_map(
            params![page.after_id()?.max(start), end, page.limit()],
            raw_receipt,
        )?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let items = raw
        .into_iter()
        .map(|record| {
            let mut decoded = record.decode()?;
            decoded
                .as_object_mut()
                .expect("Commit data is an object.")
                .remove("inputHash");
            Ok(decoded)
        })
        .collect::<Result<_>>()?;
    page.finish(items, "revision", HISTORY_COLUMNS)
}

fn current_revision(db: &Connection) -> Result<i64> {
    revision(db)?.ok_or_else(|| {
        Error::new(
            "ADOPTION_REQUIRED",
            8,
            "The legacy catalog has no CLI revision history.",
        )
    })
}

fn verify_revision(db: &Connection, expected: i64) -> Result<()> {
    let actual = current_revision(db)?;
    if actual != expected {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The data revision changed. Review a fresh plan.",
        )
        .with_details(json!({"expectedRevision":expected,"actualRevision":actual})));
    }
    Ok(())
}

fn instance_id(root: &Root) -> Result<String> {
    Ok(root.marker()?["rootId"]
        .as_str()
        .ok_or_else(|| Error::integrity("The instance marker has no root ID."))?
        .to_owned())
}

fn load(db: &Connection, id: &str) -> Result<(Plan, String, Option<i64>)> {
    let (body, applied): (String, Option<i64>) = db
        .query_row(
            "SELECT body_json,result_revision FROM cli_plans WHERE plan_id=? AND
              (kind LIKE 'playlist.%' OR kind IN ('history.revert','source.create','source.update','source.revert','root.update','root.revert',
                'metadata.confirm','metadata.confirm-revert','metadata.correct','metadata.correct-revert','library.scan.revert',
                'relation.update','relation.revert','favorite.update','favorite.revert','collection.update','collection.revert'))",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?
        .ok_or_else(|| Error::not_found("The plan does not exist."))?;
    let plan =
        serde_json::from_str(&body).map_err(|_| Error::integrity("A stored plan is invalid."))?;
    Ok((plan, body, applied))
}

pub fn edit_kind(root: &Root, timeout: Duration, id: &str) -> Result<Option<String>> {
    let db = root.catalog(timeout)?;
    current_revision(&db)?;
    Ok(db.query_row(
        "SELECT kind FROM cli_plans WHERE plan_id=? AND kind IN ('source.create','source.update','source.revert','root.update','root.revert')",
        [id], |row| row.get(0),
    ).optional()?)
}

struct RawReceipt {
    revision: i64,
    commit: String,
    request: String,
    hash: String,
    kind: String,
    actor: String,
    created: String,
    before: String,
    after: String,
    result: String,
}

fn raw_receipt(row: &rusqlite::Row<'_>) -> rusqlite::Result<RawReceipt> {
    Ok(RawReceipt {
        revision: row.get(0)?,
        commit: row.get(1)?,
        request: row.get(2)?,
        hash: row.get(3)?,
        kind: row.get(4)?,
        actor: row.get(5)?,
        created: row.get(6)?,
        before: row.get(7)?,
        after: row.get(8)?,
        result: row.get(9)?,
    })
}

impl RawReceipt {
    fn decode(self) -> Result<Value> {
        let parse = |value: &str| {
            serde_json::from_str::<Value>(value)
                .map_err(|_| Error::integrity("A commit contains invalid JSON."))
        };
        Ok(json!({
            "revision":self.revision,"commitId":self.commit,"requestId":self.request,"inputHash":self.hash,
            "kind":self.kind,"actor":self.actor,"createdAt":self.created,
            "before":parse(&self.before)?,"after":parse(&self.after)?,"result":parse(&self.result)?,
        }))
    }
}

const COMMIT_SELECT: &str = "SELECT revision,commit_id,request_id,input_hash,kind,actor,created_at,before_json,after_json,result_json FROM cli_commits";

fn get_record(db: &Connection, field: &str, key: &str) -> Result<Option<Value>> {
    let condition = match field {
        "commit_id" => " WHERE commit_id=?",
        "request_id" => " WHERE request_id=?",
        _ => unreachable!("Internal commit lookup uses a fixed field"),
    };
    db.query_row(&format!("{COMMIT_SELECT}{condition}"), [key], raw_receipt)
        .optional()?
        .map(RawReceipt::decode)
        .transpose()
}

fn get_revision(db: &Connection, revision: i64) -> Result<Option<Value>> {
    db.query_row(
        &format!("{COMMIT_SELECT} WHERE revision=?"),
        [revision],
        raw_receipt,
    )
    .optional()?
    .map(RawReceipt::decode)
    .transpose()
}

fn encode(value: &impl Serialize) -> Result<String> {
    serde_json::to_string(value).map_err(|_| Error::integrity("Could not serialize the change."))
}

fn digest(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}

fn now() -> Result<i64> {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::new("INTERNAL_ERROR", 1, "The system clock is out of range."))?
        .as_secs();
    i64::try_from(seconds)
        .map_err(|_| Error::new("INTERNAL_ERROR", 1, "The system clock is out of range."))
}
