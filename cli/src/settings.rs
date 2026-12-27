use std::{
    io::{self, Read},
    path::Path,
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    config_tx::{self, Approval, Edit},
    protocol::{Error, Response, Result, request_id},
    store::{REGISTRY, Root, config_values, read_bounded, revision},
};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Change {
    key: String,
    value: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Document {
    schema_version: u64,
    kind: String,
    base_revision: i64,
    payload: Payload,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Payload {
    changes: Vec<Change>,
}

#[derive(Serialize, Deserialize)]
struct Proposal {
    base_revision: i64,
    before: Vec<Change>,
    after: Vec<Change>,
    expires: i64,
    kind: String,
}

pub fn read_draft(file: &Path) -> Result<Vec<u8>> {
    if file.as_os_str() == "-" {
        let mut bytes = Vec::new();
        io::stdin().lock().take(65537).read_to_end(&mut bytes)?;
        if bytes.len() > 65536 {
            return Err(Error::invalid(
                "file",
                "The settings plan exceeds the input limit.",
            ));
        }
        Ok(bytes)
    } else {
        read_bounded(file, 65536)
    }
}

pub fn make(root: &Root, timeout: Duration, bytes: &[u8], dry_run: bool) -> Result<Response> {
    make_checked(root, timeout, bytes, dry_run, None)
}

pub(crate) fn make_checked(
    root: &Root,
    timeout: Duration,
    bytes: &[u8],
    dry_run: bool,
    verify: crate::history::PlanCheck<'_>,
) -> Result<Response> {
    if bytes.len() > 65536 {
        return Err(Error::invalid(
            "file",
            "The settings plan exceeds the input limit.",
        ));
    }
    let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
    let draft: Document = serde_json::from_slice(bytes).map_err(|_| {
        Error::invalid(
            "file",
            "The settings file does not match the config plan schema.",
        )
    })?;
    if draft.kind != "config.update" || draft.schema_version != 1 {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "This command accepts config.update plans in schema version 1.",
        ));
    }
    prepare(root, timeout, dry_run, verify, |db, config| {
        let head = revision(db)?
            .ok_or_else(|| Error::new("ADOPTION_REQUIRED", 8, "This root has no CLI revision."))?;
        if head != draft.base_revision {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The data revision changed. Review a fresh plan.",
            ));
        }
        let before = select(config, &draft.payload.changes)?;
        let mut updated = config.clone();
        apply_fields(&mut updated, &draft.payload.changes)?;
        let after = select(&updated, &draft.payload.changes)?;
        let plan = Proposal {
            base_revision: head,
            before,
            after,
            expires: expires(db)?,
            kind: "config.update".to_owned(),
        };
        Ok(plan)
    })
}

pub fn revert(
    root: &Root,
    timeout: Duration,
    commit: &str,
    dry_run: bool,
) -> Result<Option<Response>> {
    revert_checked(root, timeout, commit, dry_run, None)
}

pub(crate) fn revert_checked(
    root: &Root,
    timeout: Duration,
    commit: &str,
    dry_run: bool,
    verify: crate::history::PlanCheck<'_>,
) -> Result<Option<Response>> {
    let read = root.catalog(timeout)?;
    if revision(&read)?.is_none() {
        return Ok(None);
    }
    let expected: Option<String> = read
        .query_row(
            "SELECT kind FROM cli_commits WHERE commit_id=?",
            [commit],
            |row| row.get(0),
        )
        .optional()?;
    if !matches!(expected.as_deref(), Some("config.update" | "config.revert")) {
        return Ok(None);
    }
    let response = prepare(root, timeout, dry_run, verify, |db, config| {
        let (before, after): (String, String) = db.query_row(
            "SELECT before_json,after_json FROM cli_commits WHERE commit_id=?",
            [commit],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let before: Vec<Change> = serde_json::from_str(&before)
            .map_err(|_| Error::integrity("The recorded settings are invalid."))?;
        let after: Vec<Change> = serde_json::from_str(&after)
            .map_err(|_| Error::integrity("The recorded settings are invalid."))?;
        if select(config, &after)? != after {
            return Err(Error::new(
                "CONFLICT",
                4,
                "A later change modified the settings in this commit.",
            ));
        }
        Ok(Proposal {
            base_revision: revision(db)?.unwrap(),
            before: after,
            after: before,
            expires: expires(db)?,
            kind: "config.revert".to_owned(),
        })
    })?;
    Ok(Some(response))
}

pub fn get(root: &Root, timeout: Duration, id: &str) -> Result<Option<Response>> {
    load(root, timeout, id)
        .map(|plan| plan.map(|(plan, applied)| describe(&plan, Some(id), applied, "planned")))
}

pub fn apply(root: &Root, timeout: Duration, id: &str, request: &str) -> Result<Option<Response>> {
    apply_checked(root, timeout, id, request, false)
}

pub(crate) fn apply_checked(
    root: &Root,
    timeout: Duration,
    id: &str,
    request: &str,
    guarded: bool,
) -> Result<Option<Response>> {
    let Some((plan, _)) = load(root, timeout, id)? else {
        return Ok(None);
    };
    if guarded
        && plan
            .before
            .iter()
            .chain(&plan.after)
            .any(|change| change.key == "mcp.autonomyLevel")
    {
        return Err(crate::mcp_write::unsupported());
    }
    let descriptor = json!({"planId":id,"changes":plan.after});
    let result = config_tx::edit_with_plan(
        root,
        timeout,
        request,
        (config_tx::Document::Main, &plan.kind),
        &descriptor,
        Some(Approval {
            id,
            revision: plan.base_revision,
        }),
        |_, config| {
            if select(config, &plan.after)? != plan.before {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "One of these settings changed since the plan was created.",
                ));
            }
            apply_fields(config, &plan.after)?;
            Ok(Edit {
                before: json!(plan.before),
                after: json!(plan.after),
                result: json!({"planId":id,"changes":config_values(config)?.into_iter()
                    .filter(|setting| plan.after.iter().any(|change|setting["key"]==change.key))
                    .collect::<Vec<_>>()}),
            })
        },
    )?;
    Ok(Some(result))
}

fn load(root: &Root, timeout: Duration, id: &str) -> Result<Option<(Proposal, Option<i64>)>> {
    let db = root.catalog(timeout)?;
    if revision(&db)?.is_none() {
        return Ok(None);
    }
    let plan:Option<(String,Option<i64>)>=db.query_row(
        "SELECT body_json,result_revision FROM cli_plans WHERE plan_id=? AND kind IN ('config.update','config.revert')",
        [id],|row|Ok((row.get(0)?,row.get(1)?)),
    ).optional()?;
    plan.map(|(raw, applied)| {
        serde_json::from_str::<Proposal>(&raw)
            .map(|plan| (plan, applied))
            .map_err(|_| Error::integrity("The stored settings plan is invalid."))
    })
    .transpose()
}

fn prepare(
    root: &Root,
    timeout: Duration,
    dry_run: bool,
    verify: crate::history::PlanCheck<'_>,
    make: impl FnOnce(&Connection, &Value) -> Result<Proposal>,
) -> Result<Response> {
    if dry_run {
        let mut db = root.catalog(timeout)?;
        let db = db.transaction()?;
        let config = root.read_config()?;
        let plan = make(&db, &config)?;
        validate(&config, &plan.after)?;
        return Ok(describe(&plan, None, None, "validated"));
    }
    let (_lock, mut db) = root.writable_catalog(timeout)?;
    let tx = db.transaction()?;
    let config = root.read_config()?;
    let plan = make(&tx, &config)?;
    validate(&config, &plan.after)?;
    if let Some(verify) = verify {
        verify(&describe(&plan, None, None, "validated"))?;
    }
    let id = request_id(None)?;
    let raw = serde_json::to_string(&plan)
        .map_err(|_| Error::integrity("Could not encode the settings plan."))?;
    tx.execute("INSERT INTO cli_plans (plan_id,kind,body_json,created_at,expires_at) VALUES (?,?,?,unixepoch(),?)",
        params![id,plan.kind,raw,plan.expires])?;
    tx.commit()?;
    Ok(describe(&plan, Some(&id), None, "planned"))
}

fn expires(db: &Connection) -> Result<i64> {
    Ok(db.query_row("SELECT unixepoch()+86400", [], |row| row.get(0))?)
}

fn describe(
    plan: &Proposal,
    id: Option<&str>,
    applied: Option<i64>,
    status: &'static str,
) -> Response {
    let changes:Vec<Value>=plan.before.iter().zip(&plan.after).map(|(before,after)|json!({
        "key":before.key,"before":before.value,"after":after.value,
        "effect":REGISTRY.iter().find(|setting|setting.key==before.key).map(|setting|setting.effect),
    })).collect();
    Response {
        status,
        revision: Some(plan.base_revision),
        ..Response::item(json!({
            "planId":id,"kind":plan.kind,"requiresConfirmation":false,"appliedRevision":applied,"changes":changes,
            "expiresAtEpochSeconds":plan.expires
        }))
    }
}

fn select(config: &Value, changes: &[Change]) -> Result<Vec<Change>> {
    let decoded = config_values(config)?;
    changes
        .iter()
        .map(|change| {
            let row = decoded
                .iter()
                .find(|row| row["key"] == change.key)
                .ok_or_else(|| Error::invalid("key", "The setting is not in the CLI registry."))?;
            Ok(Change {
                key: change.key.clone(),
                value: row["value"].clone(),
            })
        })
        .collect()
}

fn validate(config: &Value, changes: &[Change]) -> Result<()> {
    if changes.is_empty() || changes.len() > REGISTRY.len() {
        return Err(Error::invalid(
            "changes",
            "Supply at least one supported setting.",
        ));
    }
    let mut check = config.clone();
    apply_fields(&mut check, changes)?;
    if config_values(config)? == config_values(&check)? {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The settings already match the requested values.",
        ));
    }
    Ok(())
}

fn apply_fields(config: &mut Value, changes: &[Change]) -> Result<()> {
    let mut seen = std::collections::BTreeSet::new();
    for change in changes {
        if !seen.insert(&change.key) {
            return Err(Error::invalid("changes", "A setting may appear only once."));
        }
        let setting = REGISTRY
            .iter()
            .find(|field| field.key == change.key)
            .ok_or_else(|| Error::invalid("key", "The setting is not in the CLI registry."))?;
        let value = match setting.kind {
            "enum" if matches!(change.value.as_str(), Some("zh-CN" | "zh-TW" | "ja" | "en")) => {
                change.value.clone()
            }
            "mcp_autonomy"
                if matches!(
                    change.value.as_str(),
                    Some("balanced" | "confirm-all-writes" | "high")
                ) =>
            {
                change.value.clone()
            }
            "boolean" if change.value.is_boolean() => change.value.clone(),
            "font"
                if change.value.is_null()
                    || change.value.as_str().is_some_and(|font| {
                        !font.trim().is_empty()
                            && font.len() <= 128
                            && !font.chars().any(char::is_control)
                    }) =>
            {
                change.value.clone()
            }
            "color" => {
                let hex = change
                    .value
                    .as_str()
                    .and_then(|text| text.strip_prefix('#'))
                    .filter(|hex| hex.len() == 6)
                    .and_then(|hex| u32::from_str_radix(hex, 16).ok())
                    .ok_or_else(|| Error::invalid("value", "The accent color must be #RRGGBB."))?;
                json!(0xff00_0000 | hex)
            }
            _ => {
                return Err(Error::invalid(
                    "value",
                    "The value is not valid for this setting.",
                ));
            }
        };
        let parts: Vec<_> = setting.pointer.trim_start_matches('/').split('/').collect();
        match parts.as_slice() {
            [field] => config[*field] = value,
            [group, field] => {
                if config.get(*group).is_none()
                    || (setting.kind == "mcp_autonomy" && !config[*group].is_object())
                {
                    config[*group] = json!({});
                }
                let fields = config[*group]
                    .as_object_mut()
                    .ok_or_else(|| Error::integrity("The configuration group is invalid."))?;
                fields.insert((*field).to_owned(), value);
            }
            _ => unreachable!("The fixed settings registry only supports two levels"),
        }
    }
    Ok(())
}
