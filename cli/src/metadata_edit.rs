use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::{
    playlist::{self, BindingLists},
    protocol::{Error, Result},
    source::utc_millis,
    store::ROOT_ENABLED,
    tmdb::FetchedWork,
};

const ROW_FIELDS: [&str; 6] = [
    "title",
    "original_title",
    "overview",
    "year",
    "poster_path",
    "backdrop_path",
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Draft {
    work_identity: String,
    #[serde(default)]
    fields: BTreeMap<String, Value>,
    #[serde(default)]
    restore_fields: Vec<String>,
    #[serde(default)]
    episode_mappings: Vec<Mapping>,
    #[serde(default)]
    replace_matches: Vec<Replacement>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Mapping {
    resource_id: i64,
    season: i64,
    episode: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Replacement {
    resource_id: i64,
    target_work_identity: String,
    season: Option<i64>,
    episode: Option<i64>,
    #[serde(default)]
    fetch_missing_tmdb: bool,
}

#[derive(Clone, Serialize, Deserialize)]
struct Field {
    key: String,
    value: Value,
    // 区分没有覆盖与明确覆盖成 null。
    overridden: bool,
}

struct Work {
    id: i64,
    kind: String,
    identity: String,
    source: Map<String, Value>,
    patch: Map<String, Value>,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Binding {
    resource_id: i64,
    root_id: i64,
    source_id: String,
    path_key: String,
    name: String,
    root_mode: String,
    work_id: Option<i64>,
    work_identity: String,
    binding_version: i64,
    binding_origin: String,
    mapping_origin: String,
    review_required: bool,
    season: Option<i64>,
    episode: Option<i64>,
    extra_status: String,
    extra_origin: String,
}

#[derive(Clone, Serialize, Deserialize)]
struct Snapshot {
    work_identity: String,
    fields: Vec<Field>,
    resources: Vec<Binding>,
}

#[derive(Serialize, Deserialize)]
pub struct Correction {
    before: Snapshot,
    after: Snapshot,
    #[serde(default)]
    lists: Option<BindingLists>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    imports: BTreeMap<String, FetchedWork>,
}

impl Correction {
    pub fn prepare(db: &Connection, input: Value, timeout: Duration) -> Result<Self> {
        let input: Draft = serde_json::from_value(input).map_err(|_| {
            Error::invalid("payload", "The correction payload contains invalid fields.")
        })?;
        let work = Work::read(db, &input.work_identity)?;
        let mut keys = BTreeSet::new();
        let mut fields = Vec::new();
        let mut new_fields = Vec::new();
        for (key, value) in input.fields {
            validate_field(&key, &value)?;
            keys.insert(key.clone());
            if work.patch.get(&key) != Some(&value) {
                fields.push(work.field(&key));
                new_fields.push(Field {
                    key,
                    value,
                    overridden: true,
                });
            }
        }
        for key in input.restore_fields {
            if !field_allowed(&key) || !keys.insert(key.clone()) {
                return Err(Error::invalid(
                    "restoreFields",
                    "Use supported fields once per edit.",
                ));
            }
            if work.patch.contains_key(&key) {
                fields.push(work.field(&key));
                new_fields.push(Field {
                    value: work.source.get(&key).cloned().unwrap_or_default(),
                    key,
                    overridden: false,
                });
            }
        }
        if !new_fields.is_empty() {
            work.effective(&new_fields)?;
        }

        let mut seen = BTreeSet::new();
        let mut resources = Vec::new();
        let mut new_resources = Vec::new();
        let mut imports = BTreeMap::new();
        for mapping in input.episode_mappings {
            let before = select_binding(db, &work, &mut seen, mapping.resource_id)?;
            validate_episode(&work.kind, Some(mapping.season), Some(mapping.episode))?;
            if before.season != Some(mapping.season)
                || before.episode != Some(mapping.episode)
                || before.mapping_origin != "manual"
            {
                let mut after = before.next_version()?;
                after.season = Some(mapping.season);
                after.episode = Some(mapping.episode);
                after.mapping_origin = "manual".to_owned();
                resources.push(before);
                new_resources.push(after);
            }
        }
        for replacement in input.replace_matches {
            let before = select_binding(db, &work, &mut seen, replacement.resource_id)?;
            let identity = replacement.target_work_identity;
            if identity == before.work_identity {
                return Err(Error::invalid(
                    "targetWorkIdentity",
                    "Choose a different work for the replacement.",
                ));
            }
            let candidate = match Work::read(db, &identity) {
                Ok(candidate) => Some(candidate),
                Err(error) if error.code == "NOT_FOUND" && replacement.fetch_missing_tmdb => None,
                Err(error) => return Err(error),
            };
            let remote = if candidate.is_none() {
                Some(FetchedWork::parse_identity(&identity)?)
            } else {
                None
            };
            let kind = match &candidate {
                Some(candidate) => candidate.kind.as_str(),
                None => remote.expect("A missing candidate has a TMDB identity.").0,
            };
            if before.root_mode != "mixed" && before.root_mode != kind {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The replacement media type conflicts with the catalog root.",
                ));
            }
            validate_episode(kind, replacement.season, replacement.episode)?;
            let is_movie = kind == "movie";
            let matches_filename = if let Some((kind, id)) = remote {
                let fetched = match imports.entry(identity.clone()) {
                    std::collections::btree_map::Entry::Occupied(entry) => entry.into_mut(),
                    std::collections::btree_map::Entry::Vacant(entry) => {
                        entry.insert(FetchedWork::lookup(db, timeout, kind, id)?)
                    }
                };
                if let (Some(season), Some(episode)) = (replacement.season, replacement.episode) {
                    fetched.fetch_episode(timeout, season, episode)?;
                }
                title_matches(fetched.titles(), &before.name)
            } else {
                let candidate = candidate
                    .as_ref()
                    .expect("A local replacement has a catalog work.");
                let title = candidate.field("title");
                let original = candidate.field("original_title");
                title_matches(
                    [title.value.as_str(), original.value.as_str()]
                        .into_iter()
                        .flatten(),
                    &before.name,
                )
            };
            let mut after = before.next_version()?;
            after.work_id = candidate.as_ref().map(|work| work.id);
            after.work_identity = identity;
            after.season = replacement.season;
            after.episode = replacement.episode;
            after.binding_origin = "manual".to_owned();
            after.mapping_origin = if after.season.is_some() {
                "manual"
            } else {
                "unset"
            }
            .to_owned();
            after.review_required = false;
            if after.extra_origin != "manual" && after.extra_status == "non_extra" {
                after.extra_status = "unknown".to_owned();
            }
            if is_movie
                && after.extra_status != "extra"
                && after.extra_origin != "manual"
                && matches_filename
            {
                after.extra_status = "non_extra".to_owned();
            }
            resources.push(before);
            new_resources.push(after);
        }
        if fields.is_empty() && resources.is_empty() {
            return Err(Error::new("CONFLICT", 4, "The correction has no changes."));
        }
        Ok(Self {
            before: Snapshot {
                work_identity: work.identity.clone(),
                fields,
                resources,
            },
            after: Snapshot {
                work_identity: work.identity,
                fields: new_fields,
                resources: new_resources,
            },
            lists: None,
            imports,
        })
    }

    pub fn reverse(db: &Connection, receipt: &Value) -> Result<Self> {
        let snapshot = |key: &str| -> Result<Snapshot> {
            serde_json::from_value(receipt[key]["correction"].clone())
                .map_err(|_| Error::integrity("The recorded correction is invalid."))
        };
        let mut after = snapshot("before")?;
        let before = snapshot("after")?;
        for (prior, current) in after.resources.iter_mut().zip(&before.resources) {
            prior.binding_version = current.next_version()?.binding_version;
        }
        let lists = BindingLists::reverse(
            &receipt["before"]["playlists"],
            &receipt["after"]["playlists"],
        )?;
        let correction = Self {
            before,
            after,
            lists: Some(lists),
            imports: BTreeMap::new(),
        };
        correction.verify(db)?;
        Ok(correction)
    }

    pub fn overview(&self) -> Value {
        let mut overview = json!({"before":self.before,"after":self.after});
        if !self.imports.is_empty() {
            overview["importedWorks"] = json!(
                self.imports
                    .iter()
                    .map(|(identity, work)| work.summary(identity))
                    .collect::<Vec<_>>()
            );
        }
        overview
    }

    fn verify(&self, db: &Connection) -> Result<Work> {
        let work = Work::read(db, &self.before.work_identity)?;
        for field in &self.before.fields {
            let current = work.field(&field.key);
            if current.overridden != field.overridden
                || (field.overridden && current.value != field.value)
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A corrected field changed after the plan was prepared.",
                )
                .with_details(json!({"field":field.key})));
            }
        }
        for binding in &self.before.resources {
            if Binding::read(db, binding.resource_id)? != *binding {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A selected resource binding changed after the plan was prepared.",
                )
                .with_details(json!({"resourceId":binding.resource_id})));
            }
        }
        if !self.after.fields.is_empty() {
            work.effective(&self.after.fields)?;
        }
        if let Some(lists) = &self.lists {
            lists.verify(db)?;
        }
        Ok(work)
    }

    pub fn apply(&self, db: &Connection) -> Result<(Value, Value, Value)> {
        let work = self.verify(db)?;
        if !self.after.fields.is_empty() {
            work.write(db, &self.after.fields)?;
        }
        let mut after = self.after.clone();
        if !self.imports.is_empty() {
            let now = utc_millis()?;
            let mut ids = BTreeMap::new();
            for (identity, work) in &self.imports {
                ids.insert(identity, work.save(db, identity, now)?);
            }
            for resource in &mut after.resources {
                if let Some(&id) = ids.get(&resource.work_identity) {
                    resource.work_id = Some(id);
                }
            }
        }
        for resource in &after.resources {
            db.execute(
                "UPDATE resources SET work_id=?,binding_origin=?,binding_version=?,season_number=?,
                  episode_number=?,episode_mapping_origin=?,review_required=?,extra_status=? WHERE id=?",
                params![resource.work_id,resource.binding_origin,resource.binding_version,resource.season,
                    resource.episode,resource.mapping_origin,resource.review_required,resource.extra_status,resource.resource_id],
            )?;
        }
        let lists = match &self.lists {
            Some(lists) => {
                lists.apply(db)?;
                lists.clone()
            }
            None => {
                let selection: Vec<_> = self
                    .before
                    .resources
                    .iter()
                    .zip(&after.resources)
                    .map(|(before, after)| {
                        let old = before.work_id.ok_or_else(|| {
                            Error::integrity("The original binding has no work ID.")
                        })?;
                        let new = after.work_id.ok_or_else(|| {
                            Error::integrity("The replacement binding has no work ID.")
                        })?;
                        Ok((before.source_id.as_str(), old, new))
                    })
                    .collect::<Result<_>>()?;
                playlist::reconcile_bindings(db, &selection)?
            }
        };
        let before = json!({"correction":self.before,"playlists":lists.before});
        let result = json!({"workIdentity":after.work_identity,"fields":after.fields,
            "resources":after.resources,"playlistsChanged":lists.after.len()});
        Ok((
            before,
            json!({"correction":after,"playlists":lists.after}),
            result,
        ))
    }
}

impl Work {
    fn read(db: &Connection, identity: &str) -> Result<Self> {
        let (id,kind,raw,columns) = db.query_row(
            "SELECT id,media_type,metadata_json,title,original_title,overview,year,poster_path,backdrop_path
               FROM works WHERE identity_key=?",
            [identity], |row| Ok((row.get(0)?,row.get::<_,String>(1)?,row.get::<_,String>(2)?,
                json!({"title":row.get::<_,String>(3)?,"original_title":row.get::<_,String>(4)?,
                    "overview":row.get::<_,String>(5)?,"year":row.get::<_,Option<i64>>(6)?,
                    "poster_path":row.get::<_,Option<String>>(7)?,"backdrop_path":row.get::<_,Option<String>>(8)?}))),
        ).optional()?.ok_or_else(|| Error::not_found("The selected work does not exist in the catalog."))?;
        if identity.starts_with("server:")
            || identity.starts_with("jellyfin:")
            || identity.starts_with("emby:")
        {
            return Err(Error::new(
                "READ_ONLY",
                7,
                "Media server works are read-only in this command.",
            ));
        }
        let mut metadata: Map<String, Value> = serde_json::from_str(&raw)
            .map_err(|_| Error::integrity("The work metadata is invalid."))?;
        let (source, patch) = if let Some(manual) = metadata.remove("_manual") {
            let parse = |key: &str| {
                manual[key].as_object().cloned().ok_or_else(|| {
                    Error::integrity("The work has invalid source metadata or overrides.")
                })
            };
            (parse("source")?, parse("patch")?)
        } else {
            metadata.extend(
                columns
                    .as_object()
                    .expect("The work row contains named fields")
                    .clone(),
            );
            (metadata, Map::new())
        };
        Ok(Self {
            id,
            kind,
            identity: identity.to_owned(),
            source,
            patch,
        })
    }

    fn field(&self, key: &str) -> Field {
        Field {
            key: key.to_owned(),
            value: self
                .patch
                .get(key)
                .or_else(|| self.source.get(key))
                .cloned()
                .unwrap_or_default(),
            overridden: self.patch.contains_key(key),
        }
    }

    fn effective(&self, fields: &[Field]) -> Result<Map<String, Value>> {
        let mut patch = self.patch.clone();
        for field in fields {
            if field.overridden {
                patch.insert(field.key.clone(), field.value.clone());
            } else {
                patch.remove(&field.key);
            }
        }
        let mut effective = self.source.clone();
        effective.extend(patch.clone());
        if !effective
            .get("title")
            .and_then(Value::as_str)
            .is_some_and(|title| !title.trim().is_empty())
        {
            return Err(Error::invalid("title", "A work must have a title."));
        }
        if let Some(date) = effective
            .get("release_date")
            .and_then(Value::as_str)
            .filter(|date| !date.is_empty())
        {
            let year = validate_date(date)?;
            if effective
                .get("year")
                .and_then(Value::as_i64)
                .is_some_and(|stored| stored != year)
            {
                return Err(Error::invalid(
                    "release_date",
                    "The release date must agree with the release year.",
                ));
            }
        }
        if !patch.is_empty() {
            effective.insert(
                "_manual".to_owned(),
                json!({"source":self.source,"patch":patch}),
            );
        }
        Ok(effective)
    }

    fn write(&self, db: &Connection, fields: &[Field]) -> Result<()> {
        let mut effective = self.effective(fields)?;
        let columns = ROW_FIELDS.map(|key| effective.remove(key).unwrap_or_default());
        db.execute(
            "UPDATE works SET title=?,original_title=?,overview=?,year=?,poster_path=?,backdrop_path=?,metadata_json=? WHERE id=?",
            params![columns[0].as_str(),columns[1].as_str(),columns[2].as_str(),columns[3].as_i64(),
                columns[4].as_str(),columns[5].as_str(),Value::Object(effective).to_string(),self.id],
        )?;
        Ok(())
    }
}

impl Binding {
    fn read(db: &Connection, id: i64) -> Result<Self> {
        db.query_row(
            &format!("SELECT c.id,c.source_id,c.media_type,r.path_key,r.name,w.id,w.identity_key,r.binding_version,
                 r.binding_origin,r.episode_mapping_origin,r.review_required,r.season_number,r.episode_number,
                 r.extra_status,r.extra_origin FROM resources r JOIN catalog_roots c ON c.id=r.root_id JOIN works w ON w.id=r.work_id
                 WHERE r.id=? AND c.source_kind IN ('local','webdav','smb','ftp','nfs') AND r.availability='present' AND ({ROOT_ENABLED})"),
            [id], |row| Ok(Self {
                resource_id:id,root_id:row.get(0)?,source_id:row.get(1)?,root_mode:row.get(2)?,
                path_key:row.get(3)?,name:row.get(4)?,work_id:row.get(5)?,work_identity:row.get(6)?,
                binding_version:row.get(7)?,binding_origin:row.get(8)?,mapping_origin:row.get(9)?,
                review_required:row.get(10)?,season:row.get(11)?,episode:row.get(12)?,
                extra_status:row.get(13)?,extra_origin:row.get(14)?,
            }),
        ).optional()?.ok_or_else(|| Error::new("CONFLICT",4,"The selected resource is unavailable or no longer bound.")
            .with_details(json!({"resourceId":id})))
    }

    fn next_version(&self) -> Result<Self> {
        let mut next = self.clone();
        next.binding_version = next
            .binding_version
            .checked_add(1)
            .ok_or_else(|| Error::integrity("The resource binding version is exhausted."))?;
        Ok(next)
    }
}

fn select_binding(
    db: &Connection,
    work: &Work,
    seen: &mut BTreeSet<i64>,
    id: i64,
) -> Result<Binding> {
    if !seen.insert(id) {
        return Err(Error::invalid(
            "resourceId",
            "Select each resource once per correction.",
        ));
    }
    let binding = Binding::read(db, id)?;
    if binding.work_id != Some(work.id) {
        return Err(Error::new(
            "CONFLICT",
            4,
            "A resource no longer belongs to the selected work.",
        )
        .with_details(json!({"resourceId":id})));
    }
    Ok(binding)
}

fn validate_episode(kind: &str, season: Option<i64>, episode: Option<i64>) -> Result<()> {
    match (season, episode) {
        (None, None) => Ok(()),
        (Some(season), Some(episode)) if kind == "tv" && season >= 0 && episode > 0 => Ok(()),
        _ => Err(Error::invalid(
            "episodeMappings",
            "Use a TV work, a nonnegative season and a positive episode.",
        )),
    }
}

fn title_matches<'a>(titles: impl IntoIterator<Item = &'a str>, filename: &str) -> bool {
    let normalize = |text: &str| {
        text.chars()
            .filter(|c| c.is_alphanumeric())
            .flat_map(char::to_lowercase)
            .collect::<String>()
    };
    let stem = filename.rsplit_once('.').map_or(filename, |(stem, _)| stem);
    let stem = normalize(stem);
    !stem.is_empty() && titles.into_iter().any(|title| normalize(title) == stem)
}

fn field_allowed(key: &str) -> bool {
    matches!(
        key,
        "title"
            | "original_title"
            | "overview"
            | "year"
            | "sort_title"
            | "tagline"
            | "release_date"
            | "original_language"
            | "certification"
            | "certification_country"
            | "vote_average"
            | "runtime"
            | "tags"
            | "origin_country"
    )
}

fn validate_field(key: &str, value: &Value) -> Result<()> {
    let valid = field_allowed(key)
        && match key {
            "title" | "original_title" | "overview" => value.is_string(),
            "year" => {
                value.is_null()
                    || value
                        .as_i64()
                        .is_some_and(|year| (1..=9999).contains(&year))
            }
            "runtime" => value.is_null() || value.as_i64().is_some_and(|number| number >= 0),
            "vote_average" => {
                value.is_null()
                    || value
                        .as_f64()
                        .is_some_and(|number| (0.0..=10.0).contains(&number))
            }
            "tags" | "origin_country" => {
                value.is_null()
                    || value
                        .as_array()
                        .is_some_and(|values| values.iter().all(Value::is_string))
            }
            _ => value.is_null() || value.is_string(),
        };
    if valid {
        Ok(())
    } else {
        Err(Error::invalid(
            "fields",
            "A correction field is unsupported or has an invalid value.",
        )
        .with_details(json!({"field":key})))
    }
}

pub fn validate_date(value: &str) -> Result<i64> {
    let parts: Vec<_> = value.split('-').collect();
    if let [year, month, day] = parts.as_slice()
        && year.len() == 4
        && month.len() == 2
        && day.len() == 2
        && parts
            .iter()
            .all(|part| part.bytes().all(|byte| byte.is_ascii_digit()))
        && let (Ok(year), Ok(month), Ok(day)) = (
            year.parse::<i64>(),
            month.parse::<u32>(),
            day.parse::<u32>(),
        )
    {
        let days = match month {
            1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
            4 | 6 | 9 | 11 => 30,
            2 if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) => 29,
            2 => 28,
            _ => 0,
        };
        if year > 0 && (1..=days).contains(&day) {
            return Ok(year);
        }
    }
    Err(Error::invalid(
        "release_date",
        "Use a valid calendar date in YYYY-MM-DD format.",
    ))
}
