use std::{
    io::{self, Read},
    path::Path,
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    protocol::{Error, Response, Result, request_id},
    source::{direct_commit, direct_replay, utc_millis},
    store::{ROOT_ENABLED, Root, read_bounded, revision},
};

const MAX_PLAN: u64 = 1024 * 1024;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ReviewPayload {
    resource_ids: Vec<i64>,
}

#[derive(PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewState {
    resource_id: i64,
    root_id: i64,
    work_id: i64,
    path_key: String,
    binding_version: i64,
    binding_origin: String,
    review_required: bool,
}

#[derive(Serialize, Deserialize)]
pub struct ReviewChange {
    pub before: Vec<ReviewState>,
    pub after: Vec<ReviewState>,
}

impl ReviewChange {
    pub fn prepare(db: &Connection, payload: Value) -> Result<Self> {
        let ReviewPayload { resource_ids } = serde_json::from_value(payload)
            .map_err(|_| Error::invalid("payload", "Supply the resource IDs to confirm."))?;
        if resource_ids.is_empty() || resource_ids.iter().any(|id| *id <= 0) {
            return Err(Error::invalid(
                "resourceIds",
                "Supply at least one positive resource ID.",
            ));
        }
        let mut seen = std::collections::BTreeSet::new();
        let mut before = Vec::new();
        let mut after = Vec::new();
        for id in resource_ids {
            if !seen.insert(id) {
                return Err(Error::invalid(
                    "resourceIds",
                    "A resource can be confirmed only once per plan.",
                ));
            }
            let state = Self::snapshot(db, id)?;
            if !state.review_required {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The resource has no match awaiting confirmation.",
                )
                .with_details(json!({"resourceId":id})));
            }
            after.push(state.with_binding("manual", false)?);
            before.push(state);
        }
        Ok(Self { before, after })
    }

    pub fn reverse(db: &Connection, receipt: &Value) -> Result<Self> {
        let read = |field: &str| -> Result<Vec<ReviewState>> {
            serde_json::from_value(receipt[field].clone())
                .map_err(|_| Error::integrity("The stored review state is invalid."))
        };
        let prior = read("before")?;
        let before = read("after")?;
        let mut after = Vec::with_capacity(before.len());
        for (old, confirmed) in prior.iter().zip(&before) {
            if Self::snapshot(db, confirmed.resource_id)? != *confirmed {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The resource binding changed after this review.",
                ));
            }
            after.push(confirmed.with_binding(&old.binding_origin, old.review_required)?);
        }
        Ok(Self { before, after })
    }

    pub fn apply(&self, db: &Connection) -> Result<Value> {
        for (before, after) in self.before.iter().zip(&self.after) {
            if Self::snapshot(db, before.resource_id)? != *before {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The resource binding changed after the plan was created.",
                ));
            }
            db.execute(
                "UPDATE resources SET binding_origin=?, binding_version=?, review_required=? WHERE id=?",
                params![after.binding_origin, after.binding_version, after.review_required, after.resource_id],
            )?;
        }
        Ok(json!({"resources":self.after}))
    }

    fn snapshot(db: &Connection, id: i64) -> Result<ReviewState> {
        db.query_row(
            &format!("SELECT r.root_id,r.work_id,r.path_key,r.binding_version,r.binding_origin,r.review_required
              FROM resources r JOIN catalog_roots c ON c.id=r.root_id WHERE r.id=? AND r.work_id IS NOT NULL
              AND r.availability='present' AND c.source_kind IN ('local','webdav') AND ({ROOT_ENABLED})"),
            [id],
            |row| Ok(ReviewState {
                resource_id:id, root_id:row.get(0)?, work_id:row.get(1)?, path_key:row.get(2)?,
                binding_version:row.get(3)?, binding_origin:row.get(4)?, review_required:row.get(5)?,
            }),
        ).optional()?.ok_or_else(|| Error::new("CONFLICT", 4, "The selected resource is unavailable or has no candidate binding.")
            .with_details(json!({"resourceId":id})))
    }
}

impl ReviewState {
    fn with_binding(&self, origin: &str, review_required: bool) -> Result<Self> {
        Ok(Self {
            resource_id: self.resource_id,
            root_id: self.root_id,
            work_id: self.work_id,
            path_key: self.path_key.clone(),
            binding_origin: origin.to_owned(),
            binding_version: self
                .binding_version
                .checked_add(1)
                .ok_or_else(|| Error::integrity("The resource binding version is exhausted."))?,
            review_required,
        })
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Draft {
    schema_version: u64,
    kind: String,
    base_revision: i64,
    payload: Manual,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Manual {
    #[serde(rename = "type")]
    kind: Kind,
    title: String,
    original_title: Option<String>,
    #[serde(default)]
    overview: String,
    year: Option<u16>,
    language: Option<String>,
    #[serde(default)]
    seasons: Vec<Season>,
    resources: Vec<Binding>,
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Movie,
    Tv,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Self::Movie => "movie",
            Self::Tv => "tv",
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Season {
    season: i64,
    name: Option<String>,
    #[serde(default)]
    episodes: Vec<Episode>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Episode {
    episode: i64,
    name: Option<String>,
    overview: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Binding {
    source_id: String,
    root_id: i64,
    resource_id: i64,
    season: Option<i64>,
    episode: Option<i64>,
}

pub fn manual_create(
    root: &Root,
    timeout: Duration,
    file: &Path,
    dry_run: bool,
    request: &str,
) -> Result<Response> {
    let raw = if file.as_os_str() == "-" {
        let mut raw = Vec::new();
        io::stdin()
            .lock()
            .take(MAX_PLAN + 1)
            .read_to_end(&mut raw)?;
        if raw.len() as u64 > MAX_PLAN {
            return Err(Error::invalid(
                "file",
                "The metadata change exceeds the input limit.",
            ));
        }
        raw
    } else {
        read_bounded(file, MAX_PLAN)?
    };
    let bytes = raw.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&raw);
    let input: Value = serde_json::from_slice(bytes)
        .map_err(|_| Error::invalid("file", "The metadata change is not valid JSON."))?;
    manual_draft(root, timeout, input, dry_run, request)
}

pub(crate) fn manual_draft(
    root: &Root,
    timeout: Duration,
    input: Value,
    dry_run: bool,
    request: &str,
) -> Result<Response> {
    let digest = format!("{:x}", Sha256::digest(input.to_string().as_bytes()));
    let draft: Draft = serde_json::from_value(input).map_err(|_| {
        Error::invalid(
            "file",
            "The metadata change does not match the manual-create schema.",
        )
    })?;
    if draft.kind != "metadata.manual-create" || draft.schema_version != 1 {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "This command supports manual-create plans in schema version 1.",
        ));
    }
    validate(&draft.payload)?;
    if dry_run {
        let mut db = root.catalog(timeout)?;
        let db = db.transaction()?;
        verify(&db, &draft)?;
        return Ok(Response {
            status: "validated",
            revision: Some(draft.base_revision),
            ..Response::item(summary(&draft.payload, None))
        });
    }

    let (_lock, mut db) = root.writable_catalog(timeout)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some(result) = direct_replay(&tx, request, &digest)? {
        return Ok(result);
    }
    verify(&tx, &draft)?;
    let plan = draft.payload;
    let identity = format!("manual:{}", request_id(None)?);
    let timestamp = utc_millis()?;
    let catalog_language: String = tx.query_row(
        "SELECT metadata_language FROM catalog_settings WHERE id=1",
        [],
        |row| row.get(0),
    )?;
    let language = plan.language.as_deref().unwrap_or(&catalog_language);
    let original = plan.original_title.as_deref().unwrap_or(&plan.title).trim();
    tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
    tx.execute(
        "INSERT INTO works (media_type,identity_key,metadata_origin,title,original_title,overview,
          year,metadata_json,metadata_language,metadata_fetched_at)
         VALUES (?,?,'manual',?,?,?,?,?,?,?)",
        params![
            plan.kind.name(),
            identity,
            plan.title.trim(),
            original,
            plan.overview,
            plan.year,
            "{}",
            language,
            timestamp
        ],
    )?;
    let work_id = tx.last_insert_rowid();
    for season in &plan.seasons {
        let episodes:Vec<Value>=season.episodes.iter().map(|episode|json!({
            "episode_number":episode.episode,"name":episode.name,"overview":episode.overview,
        })).collect();
        let data = json!({"season_number":season.season,"name":season.name,"episodes":episodes});
        tx.execute(
            "INSERT INTO season_metadata (work_id,season_number,metadata_json,metadata_language,metadata_fetched_at)
             VALUES (?,?,?,?,?)",
            params![work_id,season.season,data.to_string(),language,timestamp],
        )?;
    }
    for binding in &plan.resources {
        let updated=tx.execute(
            "UPDATE resources SET work_id=?,binding_origin='manual',binding_version=binding_version+1,
             season_number=?,episode_number=?,episode_mapping_origin=?,review_required=0,
             extra_origin=CASE WHEN ?5 AND extra_status='unknown' THEN 'manual' ELSE extra_origin END,
             extra_status=CASE WHEN ?5 AND extra_status='unknown' THEN 'non_extra' ELSE extra_status END
             WHERE id=? AND root_id=? AND work_id IS NULL",
            params![work_id,binding.season,binding.episode,if binding.season.is_some(){"manual"}else{"unset"},plan.kind==Kind::Movie,binding.resource_id,binding.root_id],
        )?;
        if updated != 1 {
            return Err(Error::new(
                "CONFLICT",
                4,
                "A selected resource was already matched.",
            ));
        }
    }
    let mut data = summary(&plan, Some(&identity));
    data["id"] = json!(work_id);
    let result = direct_commit(
        &tx,
        request,
        &digest,
        "metadata.manual-create",
        Value::Null,
        &data,
        &data,
    )?;
    tx.commit()?;
    Ok(result)
}

fn summary(plan: &Manual, identity: Option<&str>) -> Value {
    let resources:Vec<Value>=plan.resources.iter().map(|binding|json!({
        "sourceId":binding.source_id,"rootId":binding.root_id,"resourceId":binding.resource_id,
        "season":binding.season,"episode":binding.episode,
    })).collect();
    json!({"identity":identity,"kind":plan.kind.name(),"title":plan.title.trim(),
           "year":plan.year,"metadataOrigin":"manual","resourceCount":resources.len(),"resources":resources})
}

fn verify(db: &Connection, draft: &Draft) -> Result<()> {
    let current = revision(db)?.ok_or_else(|| {
        Error::new(
            "ADOPTION_REQUIRED",
            8,
            "The catalog is not coordinated for CLI writes.",
        )
    })?;
    if current != draft.base_revision {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The catalog changed after the metadata document was prepared.",
        )
        .with_details(json!({"expectedRevision":draft.base_revision,"actualRevision":current})));
    }
    let mut query=db.prepare(&format!(
        "SELECT c.source_id,c.source_kind,r.work_id,c.media_type FROM resources r JOIN catalog_roots c ON c.id=r.root_id
         WHERE r.id=? AND c.id=? AND r.availability='present' AND {ROOT_ENABLED}"
    ))?;
    for binding in &draft.payload.resources {
        let found: Option<(String, String, Option<i64>, String)> = query
            .query_row(params![binding.resource_id, binding.root_id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .optional()?;
        let Some((source, kind, work, category)) = found else {
            return Err(Error::not_found("A selected resource is unavailable.")
                .with_details(json!({"resourceId":binding.resource_id})));
        };
        if source != binding.source_id {
            return Err(Error::new(
                "SOURCE_MISMATCH",
                4,
                "A selected resource belongs to another source.",
            )
            .with_details(json!({"resourceId":binding.resource_id,"sourceId":source})));
        }
        if !matches!(kind.as_str(), "local" | "webdav") && !crate::media_sources::native_kind(&kind)
        {
            return Err(Error::new(
                "READ_ONLY",
                7,
                "This resource does not support manual CLI binding.",
            ));
        }
        if work.is_some() {
            return Err(Error::new(
                "CONFLICT",
                4,
                "A selected resource is already bound to a work.",
            )
            .with_details(json!({"resourceId":binding.resource_id})));
        }
        if category != "mixed" && category != draft.payload.kind.name() {
            return Err(Error::invalid(
                "type",
                "The work type does not match a selected catalog root.",
            ));
        }
    }
    Ok(())
}

fn validate(plan: &Manual) -> Result<()> {
    use std::collections::BTreeSet;
    let title = plan.title.trim();
    if title.is_empty()
        || title.chars().count() > 512
        || title.chars().any(char::is_control)
        || plan.original_title.as_ref().is_some_and(|value| {
            value.trim().is_empty()
                || value.chars().count() > 512
                || value.chars().any(char::is_control)
        })
        || plan.overview.len() > 32_768
        || plan.year.is_some_and(|year| !(1800..=3000).contains(&year))
        || plan.language.as_ref().is_some_and(|language| {
            language.is_empty()
                || language.len() > 20
                || !language
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
    {
        return Err(Error::invalid(
            "payload",
            "The title, year, language, or overview is invalid.",
        ));
    }
    if !(1..=2000).contains(&plan.resources.len()) {
        return Err(Error::invalid(
            "resources",
            "Specify 1–2000 scanned resources for the new work.",
        ));
    }
    let mut ids = BTreeSet::new();
    if plan.resources.iter().any(|binding| {
        binding.root_id <= 0
            || binding.resource_id <= 0
            || !ids.insert(binding.resource_id)
            || binding.season.is_some() != binding.episode.is_some()
            || binding.season.is_some_and(|season| season < 0)
            || binding.episode.is_some_and(|episode| episode <= 0)
            || (plan.kind == Kind::Movie && binding.season.is_some())
    }) {
        return Err(Error::invalid(
            "resources",
            "Resource IDs or season and episode mappings are invalid.",
        ));
    }
    let mut seasons = BTreeSet::new();
    if plan.kind == Kind::Movie && !plan.seasons.is_empty()
        || plan.seasons.iter().any(|season| {
            let mut episodes = BTreeSet::new();
            season.season < 0
                || !seasons.insert(season.season)
                || season
                    .episodes
                    .iter()
                    .any(|episode| episode.episode <= 0 || !episodes.insert(episode.episode))
        })
    {
        return Err(Error::invalid(
            "seasons",
            "The work has invalid or duplicate season and episode details.",
        ));
    }
    Ok(())
}
