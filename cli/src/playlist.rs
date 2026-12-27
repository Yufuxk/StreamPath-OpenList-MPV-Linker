use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, Row, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    protocol::{Error, Response, Result, request_id},
    store::{LIBRARY_MEMBERSHIP_ENABLED, ROOT_ENABLED, Root, create_file, revision, shown_path},
};

pub const CROSS_SOURCE_ID: &str = "streampath:cross-source";

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct EntrySource {
    id: String,
    name: String,
    server_identity: Option<String>,
    pinned_resource_id: Option<i64>,
    pinned_root_id: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    id: String,
    name: String,
    source_id: String,
    source_kind: String,
    source_name: String,
    kind: String,
    server_identity: Option<String>,
    remote_id: Option<String>,
    created_at: i64,
    error: Option<String>,
    items: Vec<Item>,
    scopes: Vec<Scope>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Item {
    id: String,
    target: String,
    work_id: Option<i64>,
    season: Option<i64>,
    episode: Option<i64>,
    pinned_path: Option<String>,
    server_item_id: Option<String>,
    position: i64,
    excluded: bool,
    versions: String,
    display: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Scope {
    work_id: i64,
    season: i64,
    position: i64,
}

#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Change {
    pub id: String,
    pub before: Option<Snapshot>,
    pub after: Option<Snapshot>,
    selected: Vec<Resource>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct BindingLists {
    pub before: Vec<Snapshot>,
    pub after: Vec<Snapshot>,
}

impl BindingLists {
    pub fn reverse(before: &Value, after: &Value) -> Result<Self> {
        let read = |value: &Value| {
            serde_json::from_value(value.clone())
                .map_err(|_| Error::integrity("The stored playlist changes are invalid."))
        };
        Ok(Self {
            before: read(after)?,
            after: read(before)?,
        })
    }

    pub fn verify(&self, db: &Connection) -> Result<()> {
        for original in &self.before {
            if load(db, &original.id)?.as_ref() != Some(original) {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A playlist affected by the correction changed.",
                )
                .with_details(json!({"playlistId":original.id})));
            }
        }
        Ok(())
    }

    pub fn apply(&self, db: &Connection) -> Result<()> {
        for (before, after) in self.before.iter().zip(&self.after) {
            Change {
                id: before.id.clone(),
                before: Some(before.clone()),
                after: Some(after.clone()),
                selected: vec![],
            }
            .apply(db)?;
        }
        Ok(())
    }
}

pub fn reconcile_bindings(db: &Connection, selected: &[(&str, i64, i64)]) -> Result<BindingLists> {
    let mut sources = BTreeMap::<&str, BTreeSet<i64>>::new();
    for (source, old_work, new_work) in selected {
        sources
            .entry(source)
            .or_default()
            .extend([*old_work, *new_work]);
    }
    let mut changes = BindingLists {
        before: vec![],
        after: vec![],
    };
    for (source, works) in sources {
        let sql = format!("{RESOURCE_COLUMNS} AND {ROOT_ENABLED} AND c.source_id=?
                          AND r.work_id IN (SELECT value FROM json_each(?)) ORDER BY r.relative_path,r.id");
        let mut query = db.prepare(&sql)?;
        let resources = query
            .query_map(params![source, json!(works).to_string()], resource_row)?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let resources: Vec<_> = resources.iter().filter(|r| r.included()).collect();
        let by_path: BTreeMap<_, _> = resources.iter().map(|r| (r.path.as_str(), *r)).collect();
        let mut query = db.prepare(
            "SELECT id FROM film_playlists WHERE source_id=? AND kind='custom' AND server_identity IS NULL",
        )?;
        let ids = query
            .query_map([source], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for id in ids {
            let before = load(db, &id)?
                .ok_or_else(|| Error::integrity("The affected playlist disappeared."))?;
            let mut after = before.clone();
            let mut pinned_changed = false;
            for item in &mut after.items {
                if let Some(path) = &item.pinned_path {
                    if let Some(r) = by_path.get(path.as_str()) {
                        let key = r.target_key();
                        pinned_changed |= item.target != key;
                        item.target = key;
                        item.work_id = r.work_id;
                        item.season = r.season;
                        item.episode = r.episode;
                        refresh_item(db, item, &[*r])?;
                    }
                } else if item.work_id.is_some_and(|id| works.contains(&id)) && !item.excluded {
                    let versions: Vec<_> = resources
                        .iter()
                        .copied()
                        .filter(|r| {
                            r.work_id == item.work_id
                                && r.season == item.season
                                && r.episode == item.episode
                                && (r.media_type.as_deref() != Some("movie") || r.movie_main())
                        })
                        .collect();
                    refresh_item(db, item, &versions)?;
                }
            }
            if pinned_changed {
                after.items.sort_by(|a, b| {
                    (a.excluded, a.position, &a.id).cmp(&(b.excluded, b.position, &b.id))
                });
                let mut seen = BTreeSet::new();
                after.items.retain(|item| seen.insert(item.target.clone()));
                normalize_items(&mut after.items);
            }
            for scope in after
                .scopes
                .iter()
                .filter(|scope| works.contains(&scope.work_id))
            {
                append_scope(db, &mut after.items, &resources, scope)?;
            }
            if before != after {
                changes.before.push(before);
                changes.after.push(after);
            }
        }
    }
    changes.apply(db)?;
    Ok(changes)
}

fn append_scope(
    db: &Connection,
    items: &mut Vec<Item>,
    resources: &[&Resource],
    scope: &Scope,
) -> Result<()> {
    let mut grouped = BTreeMap::<(i64, i64), Vec<&Resource>>::new();
    for r in resources.iter().copied().filter(|r| {
        r.work_id == Some(scope.work_id)
            && matches!(r.kind.as_str(), "video" | "strm")
            && (scope.season == -1 || r.season == Some(scope.season))
    }) {
        if r.movie_main() {
            grouped.entry((-1, -1)).or_default().push(r);
        } else if r.media_type.as_deref() == Some("tv")
            && let (Some(season), Some(episode)) = (r.season, r.episode)
        {
            grouped.entry((season, episode)).or_default().push(r);
        }
    }
    let mut groups = Vec::with_capacity(grouped.len());
    for ((season, episode), versions) in grouped {
        let air_date = episode_metadata(db, versions[0])?["air_date"]
            .as_str()
            .filter(|date| crate::metadata_edit::validate_date(date).is_ok())
            .map(str::to_owned);
        let undated = air_date.is_none();
        groups.push((
            (undated, air_date, undated && season == 0, season, episode),
            versions,
        ));
    }
    groups.sort_by(|a, b| a.0.cmp(&b.0));
    let mut position = items.iter().map(|item| item.position).max().unwrap_or(-1);
    for (_, versions) in groups {
        let first = versions[0];
        let target = first.target_key();
        if items.iter().any(|item| {
            item.target == target
                || (item.work_id == first.work_id
                    && item.season == first.season
                    && item.episode == first.episode)
        }) {
            continue;
        }
        position += 1;
        let mut item = Item {
            id: request_id(None)?,
            target,
            work_id: first.work_id,
            season: first.season,
            episode: first.episode,
            pinned_path: None,
            server_item_id: None,
            position,
            excluded: false,
            versions: "[]".to_owned(),
            display: "{}".to_owned(),
        };
        refresh_item(db, &mut item, &versions)?;
        items.push(item);
    }
    Ok(())
}

fn episode_metadata(db: &Connection, r: &Resource) -> Result<Value> {
    let Some(season) = r.season else {
        return Ok(Value::Null);
    };
    let episode = db
        .query_row(
            "SELECT value FROM season_metadata, json_each(metadata_json,'$.episodes')
          WHERE work_id=? AND season_number=? AND json_extract(value,'$.episode_number')=? LIMIT 1",
            params![r.work_id, season, r.episode],
            |row| row.get::<_, String>(0),
        )
        .optional()?;
    episode
        .map(|value| {
            serde_json::from_str(&value)
                .map_err(|_| Error::integrity("A season contains invalid episode metadata."))
        })
        .transpose()
        .map(|value| value.unwrap_or_default())
}

fn refresh_item(db: &Connection, item: &mut Item, versions: &[&Resource]) -> Result<()> {
    item.versions = json!(
        versions
            .iter()
            .map(|r| json!({"path":r.path,"name":r.name}))
            .collect::<Vec<_>>()
    )
    .to_string();
    let Some(r) = versions.first() else {
        return Ok(());
    };
    let episode = episode_metadata(db, r)?;
    let raw: String = db.query_row(
        "SELECT metadata_override_json FROM resources WHERE id=?",
        [r.id],
        |row| row.get(0),
    )?;
    let overrides: Value = serde_json::from_str(&raw)
        .map_err(|_| Error::integrity("A resource contains invalid metadata overrides."))?;
    let mut display: Value = serde_json::from_str(&item.display)
        .map_err(|_| Error::integrity("A playlist entry contains invalid display information."))?;
    let art = overrides["poster_path"]
        .as_str()
        .or(episode["still_path"].as_str());
    let title = r.title.as_deref().unwrap_or(&r.name);
    display["title"] = json!(title);
    display["episodeTitle"] = json!(overrides["title"].as_str().or(episode["name"].as_str()));
    display["year"] = overrides.get("year").cloned().unwrap_or(json!(r.year));
    display["artwork"] = json!(art.or(r.backdrop.as_deref()).or(r.poster.as_deref()));
    display["artworkTarget"] = json!(if episode["still_path"].is_string() {
        "w300"
    } else if r.backdrop.is_some() {
        "w780"
    } else {
        "w342"
    });
    display["episodeArtwork"] = json!(
        episode["still_path"].is_string()
            || (r.season.is_some()
                && r.episode.is_some()
                && overrides["poster_path"]
                    .as_str()
                    .is_some_and(|art| !art.is_empty()))
    );
    item.display = display.to_string();
    Ok(())
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Create {
    name: String,
    source_id: Option<String>,
    items: Vec<Target>,
}

#[derive(Debug, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum Target {
    Movie {
        source_id: Option<String>,
        work_identity: String,
        version_resource_id: Option<i64>,
        note: Option<String>,
        #[serde(default)]
        evidence: Vec<Evidence>,
    },
    Episode {
        source_id: Option<String>,
        work_identity: String,
        season: i64,
        episode: i64,
        version_resource_id: Option<i64>,
        note: Option<String>,
        #[serde(default)]
        evidence: Vec<Evidence>,
    },
    Resource {
        source_id: Option<String>,
        root_id: i64,
        resource_id: i64,
        note: Option<String>,
        #[serde(default)]
        evidence: Vec<Evidence>,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Evidence {
    url: String,
    note: Option<String>,
    checked_at: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Rename {
    playlist_id: String,
    name: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Reorder {
    playlist_id: String,
    entry_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Delete {
    playlist_id: String,
}

#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct Resource {
    id: i64,
    root_id: i64,
    source_id: String,
    source_kind: String,
    source_name: String,
    name: String,
    path: String,
    parent: String,
    path_key: String,
    kind: String,
    work_id: Option<i64>,
    media_type: Option<String>,
    title: Option<String>,
    season: Option<i64>,
    episode: Option<i64>,
    extra: String,
    binding: String,
    year: Option<i64>,
    poster: Option<String>,
    backdrop: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    server_identity: Option<String>,
}

const RESOURCE_COLUMNS: &str =
    "SELECT r.id,r.root_id,c.source_id,c.source_kind,c.display_name,r.name,r.relative_path,
       r.parent_path,r.path_key,r.media_kind,r.work_id,w.media_type,w.title,r.season_number,
       r.episode_number,r.extra_status,r.binding_origin,w.year,w.poster_path,w.backdrop_path,
       (SELECT json_extract(q.value_json,'$') FROM catalog_preferences q
        WHERE q.key='server_identity:' || c.source_id)
     FROM resources r JOIN catalog_roots c ON c.id=r.root_id LEFT JOIN works w ON w.id=r.work_id
     WHERE r.availability='present'";

pub fn export(root: &Root, timeout: Duration, id: &str, output: &Path) -> Result<Response> {
    let (response, contents) = prepare_export(root, timeout, id, output)?;
    create_file(output, &contents)?;
    Ok(response)
}

pub(crate) fn prepare_export(
    root: &Root,
    timeout: Duration,
    id: &str,
    output: &Path,
) -> Result<(Response, Vec<u8>)> {
    let mut db = root.catalog(timeout)?;
    let tx = db.transaction()?;
    let head = revision(&tx)?.ok_or_else(|| {
        Error::new(
            "ADOPTION_REQUIRED",
            8,
            "An importable plan needs a managed catalog revision.",
        )
    })?;
    let list = load(&tx, id)?.ok_or_else(|| Error::not_found("The playlist does not exist."))?;
    if list.kind != "custom" || !file_source(&list.source_kind) {
        return Err(Error::new(
            "UNSUPPORTED",
            2,
            "Export supports custom file-source playlists.",
        ));
    }
    let items = list
        .items
        .iter()
        .filter(|entry| !entry.excluded)
        .map(|entry| export_item(&tx, &list.source_id, entry))
        .collect::<Result<Vec<_>>>()?;
    if !(1..=2000).contains(&items.len()) {
        return Err(Error::invalid(
            "items",
            "An importable playlist needs 1–2000 entries.",
        ));
    }
    let mut plan = json!({
        "schemaVersion":1, "kind":"playlist.create", "baseRevision":head,
        "payload":{"name":list.name,"items":items}
    });
    if list.source_id != CROSS_SOURCE_ID {
        plan["payload"]["sourceId"] = json!(list.source_id);
    }
    let mut contents = serde_json::to_vec_pretty(&plan)
        .map_err(|_| Error::integrity("The playlist plan could not be encoded."))?;
    contents.push(b'\n');
    if contents.len() > 1024 * 1024 {
        return Err(Error::invalid(
            "items",
            "The exported plan exceeds the 1 MiB plan limit.",
        ));
    }
    tx.commit()?;
    Ok((
        Response {
            revision: Some(head),
            ..Response::item(
                json!({"playlistId":id,"file":shown_path(output),"itemCount":items.len(),"followsFutureEpisodes":false}),
            )
        },
        contents,
    ))
}

fn export_item(db: &Connection, source: &str, item: &Item) -> Result<Value> {
    let display: Value = serde_json::from_str(&item.display)
        .map_err(|_| Error::integrity("A playlist entry contains invalid display data."))?;
    let entry_source: Option<EntrySource> = if source == CROSS_SOURCE_ID {
        Some(
            serde_json::from_value(display["crossSource"].clone())
                .map_err(|_| Error::integrity("A cross-source entry is missing its source."))?,
        )
    } else {
        None
    };
    let mut target = if let Some((root_id, resource_id)) = entry_source
        .as_ref()
        .and_then(|source| source.pinned_root_id.zip(source.pinned_resource_id))
    {
        json!({"kind":"resource","rootId":root_id,"resourceId":resource_id})
    } else if let Some(path) = &item.pinned_path {
        let mut query = db.prepare(&format!(
            "SELECT r.root_id,r.id FROM resources r JOIN catalog_roots c ON c.id=r.root_id
             WHERE c.source_id=? AND r.relative_path=? AND r.availability='present' AND {ROOT_ENABLED}
             ORDER BY r.id LIMIT 2"
        ))?;
        let resources = query
            .query_map(params![source, path], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let [(root_id, resource_id)] = resources.as_slice() else {
            return Err(Error::new(
                "CONFLICT",
                4,
                "A pinned entry does not resolve to one available resource.",
            )
            .with_details(json!({"entryId":item.id,"matchCount":resources.len()})));
        };
        json!({"kind":"resource","rootId":root_id,"resourceId":resource_id})
    } else {
        let (identity, kind): (String, String) = db
            .query_row(
                "SELECT identity_key,media_type FROM works WHERE id=?",
                [item.work_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?
            .ok_or_else(|| {
                Error::not_found("A playlist entry has no catalog work.")
                    .with_details(json!({"entryId":item.id}))
            })?;
        match (kind.as_str(), item.season.zip(item.episode)) {
            ("tv", Some((season, episode))) => {
                json!({"kind":"episode","workIdentity":identity,"season":season,"episode":episode})
            }
            ("movie", None) => json!({"kind":"movie","workIdentity":identity}),
            _ => {
                return Err(Error::new(
                    "UNSUPPORTED",
                    2,
                    "A playlist entry has no importable target.",
                )
                .with_details(json!({"entryId":item.id})));
            }
        }
    };
    if let Some(source) = entry_source {
        target["sourceId"] = json!(source.id);
    }
    if let Some(note) = display.get("note").filter(|note| !note.is_null()) {
        target["note"] = note.clone();
    }
    if let Some(evidence) = display.get("evidence") {
        target["evidence"] = evidence.clone();
    }
    Ok(target)
}

pub fn prepare(db: &Connection, kind: &str, payload: Value, created_at: i64) -> Result<Change> {
    match kind {
        "playlist.create" => create(db, payload, created_at),
        "playlist.rename" => {
            let args: Rename = decode(payload)?;
            change_existing(db, args.playlist_id, |mut list| {
                list.name = playlist_name(&args.name)?;
                Ok(Some(list))
            })
        }
        "playlist.reorder" => {
            let args: Reorder = decode(payload)?;
            change_existing(db, args.playlist_id, |mut list| {
                let expected: BTreeSet<_> = list
                    .items
                    .iter()
                    .filter(|item| !item.excluded)
                    .map(|item| item.id.as_str())
                    .collect();
                let order: BTreeSet<_> = args.entry_ids.iter().map(String::as_str).collect();
                if expected != order || order.len() != args.entry_ids.len() {
                    return Err(Error::invalid(
                        "entryIds",
                        "Supply every active playlist entry exactly once.",
                    ));
                }
                for (index, id) in args.entry_ids.iter().enumerate() {
                    let item = list.items.iter_mut().find(|item| &item.id == id).unwrap();
                    item.position = index as i64;
                }
                normalize_items(&mut list.items);
                Ok(Some(list))
            })
        }
        "playlist.delete" => {
            let args: Delete = decode(payload)?;
            change_existing(db, args.playlist_id, |_| Ok(None))
        }
        _ => Err(Error::new(
            "UNSUPPORTED",
            2,
            "The plan kind is not implemented.",
        )),
    }
}

fn decode<T: serde::de::DeserializeOwned>(payload: Value) -> Result<T> {
    serde_json::from_value(payload).map_err(|_| {
        Error::invalid(
            "payload",
            "The plan payload does not match the declared kind.",
        )
    })
}

fn playlist_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 256 || name.chars().any(char::is_control) {
        return Err(Error::invalid(
            "name",
            "A playlist name must have 1–256 printable characters.",
        ));
    }
    Ok(name.to_owned())
}

fn change_existing(
    db: &Connection,
    id: String,
    compute: impl FnOnce(Snapshot) -> Result<Option<Snapshot>>,
) -> Result<Change> {
    let before = load(db, &id)?.ok_or_else(|| Error::not_found("The playlist does not exist."))?;
    if before.kind != "custom" || !file_source(&before.source_kind) {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "This playlist is read-only in the CLI.",
        ));
    }
    let after = compute(before.clone())?;
    if after.as_ref() == Some(&before) {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The playlist already matches the requested state.",
        ));
    }
    Ok(Change {
        id,
        before: Some(before),
        after,
        selected: Vec::new(),
    })
}

fn create(db: &Connection, payload: Value, created_at: i64) -> Result<Change> {
    let args: Create = decode(payload)?;
    if !(1..=2000).contains(&args.items.len()) {
        return Err(Error::invalid("items", "A playlist needs 1–2000 entries."));
    }
    let name = playlist_name(&args.name)?;
    let id = format!("custom:{}", request_id(None)?);
    let mut items = Vec::with_capacity(args.items.len());
    let mut selected = Vec::new();
    let mut keys = BTreeSet::new();
    let cross_source = args.source_id.is_none();
    let source = |entry: Option<String>| match (&args.source_id, entry) {
        (Some(source), None) if source != CROSS_SOURCE_ID => Ok(source.clone()),
        (None, Some(source)) if !source.trim().is_empty() && source != CROSS_SOURCE_ID => {
            Ok(source)
        }
        _ => Err(Error::invalid(
            "sourceId",
            "Specify the playlist source or a source for every entry.",
        )),
    };
    for (position, entry) in args.items.into_iter().enumerate() {
        let (mut versions, pinned, note, evidence) = match entry {
            Target::Movie {
                source_id,
                work_identity,
                version_resource_id,
                note,
                evidence,
            } => (
                logical_resources(
                    db,
                    &source(source_id)?,
                    &work_identity,
                    None,
                    version_resource_id,
                )?,
                version_resource_id.is_some(),
                note,
                evidence,
            ),
            Target::Episode {
                source_id,
                work_identity,
                season,
                episode,
                version_resource_id,
                note,
                evidence,
            } => {
                if season < 0 || episode < 1 {
                    return Err(Error::invalid(
                        "items",
                        "The season or episode number is invalid.",
                    ));
                }
                (
                    logical_resources(
                        db,
                        &source(source_id)?,
                        &work_identity,
                        Some((season, episode)),
                        version_resource_id,
                    )?,
                    version_resource_id.is_some(),
                    note,
                    evidence,
                )
            }
            Target::Resource {
                source_id,
                root_id,
                resource_id,
                note,
                evidence,
            } => {
                let resource = resource(db, resource_id)?.ok_or_else(|| {
                    Error::not_found("A selected resource is missing or unavailable.")
                })?;
                if resource.root_id != root_id || resource.source_id != source(source_id)? {
                    return Err(Error::new("SOURCE_MISMATCH",4,"A selected resource belongs to a different source or root.")
                        .with_details(json!({"resourceId":resource_id,"sourceId":resource.source_id,"rootId":resource.root_id,"position":position})));
                }
                (vec![resource], true, note, evidence)
            }
        };
        if cross_source {
            versions.retain(|r| matches!(r.kind.as_str(), "video" | "strm"));
            if versions.is_empty() {
                return Err(Error::new(
                    "UNSUPPORTED",
                    2,
                    "A cross-source playlist entry needs a video or STRM resource.",
                )
                .with_details(json!({"position":position})));
            }
        }
        let entry = &versions[0];
        if !file_source(&entry.source_kind)
            && !(cross_source
                && matches!(entry.source_kind.as_str(), "jellyfin" | "emby")
                && entry.server_identity.is_some())
        {
            return Err(Error::new(
                "UNSUPPORTED",
                2,
                "This source kind does not support CLI playlist writes.",
            ));
        }
        let logical = entry.work_id.is_some()
            && (entry.movie_main() || entry.season.is_some() && entry.episode.is_some());
        let key = if cross_source && pinned {
            format!("resource:{}:{}", entry.root_id, entry.id)
        } else if logical {
            format!(
                "work:{}:{}:{}",
                entry.work_id.unwrap(),
                entry.season.unwrap_or(-1),
                entry.episode.unwrap_or(-1)
            )
        } else {
            format!("path:{}", entry.path_key)
        };
        if !keys.insert((entry.source_id.clone(), key.clone())) {
            return Err(
                Error::invalid("items", "Each playback target may appear only once.")
                    .with_details(json!({"target":key,"position":position})),
            );
        }
        if note
            .as_ref()
            .is_some_and(|value| value.chars().count() > 2000)
            || evidence.len() > 10
            || evidence.iter().any(|entry| {
                entry.url.len() > 2048
                    || !(entry.url.starts_with("https://") || entry.url.starts_with("http://"))
                    || entry.url.chars().any(char::is_whitespace)
                    || entry
                        .note
                        .as_ref()
                        .is_some_and(|note| note.chars().count() > 2000)
            })
        {
            return Err(Error::invalid(
                "items",
                "An entry has invalid or oversized evidence.",
            ));
        }
        let options: Vec<Value> = versions
            .iter()
            .map(|row| json!({"path":row.path,"name":row.name}))
            .collect();
        let mut display = json!({
            "title":entry.title.as_deref().unwrap_or(&entry.name),"year":entry.year,
            "artwork":entry.backdrop.as_deref().or(entry.poster.as_deref()),
            "artworkTarget":if entry.backdrop.is_some() {"w780"} else {"w342"},
            "note":note,"evidence":evidence
        });
        if cross_source {
            display["crossSource"] = json!(EntrySource {
                id: entry.source_id.clone(),
                name: entry.source_name.clone(),
                server_identity: entry.server_identity.clone(),
                pinned_resource_id: pinned.then_some(entry.id),
                pinned_root_id: pinned.then_some(entry.root_id),
            });
        }
        items.push(Item {
            id: request_id(None)?,
            target: key,
            work_id: entry.work_id,
            season: entry.season,
            episode: entry.episode,
            pinned_path: pinned.then(|| entry.path.clone()),
            server_item_id: None,
            position: position as i64,
            excluded: false,
            versions: Value::Array(options).to_string(),
            display: display.to_string(),
        });
        selected.extend(versions);
    }
    let first: &Resource = &selected[0];
    let after = Snapshot {
        id: id.clone(),
        name,
        source_id: args.source_id.unwrap_or_else(|| CROSS_SOURCE_ID.to_owned()),
        source_kind: if cross_source {
            "local".to_owned()
        } else {
            first.source_kind.clone()
        },
        source_name: if cross_source {
            "跨来源".to_owned()
        } else {
            first.source_name.clone()
        },
        kind: "custom".to_owned(),
        server_identity: None,
        remote_id: None,
        created_at,
        error: None,
        items,
        scopes: Vec::new(),
    };
    Ok(Change {
        id,
        before: None,
        after: Some(after),
        selected,
    })
}

fn file_source(kind: &str) -> bool {
    matches!(kind, "local" | "webdav") || crate::media_sources::native_kind(kind)
}

fn logical_resources(
    db: &Connection,
    source: &str,
    identity: &str,
    season_episode: Option<(i64, i64)>,
    pin: Option<i64>,
) -> Result<Vec<Resource>> {
    let (season, episode) = season_episode.unzip();
    let kind = if season_episode.is_some() {
        "tv"
    } else {
        "movie"
    };
    let mut query = db.prepare(&format!(
        "{RESOURCE_COLUMNS} AND {ROOT_ENABLED} AND {LIBRARY_MEMBERSHIP_ENABLED} AND c.source_id=?1 AND w.identity_key=?2 AND w.media_type=?3
         AND (?4 IS NULL OR (r.season_number=?4 AND r.episode_number=?5))
         AND (?6 IS NULL OR r.id=?6) ORDER BY r.path_key,r.id"
    ))?;
    let rows = query.query_map(
        params![source, identity, kind, season, episode, pin],
        resource_row,
    )?;
    let mut matches = Vec::new();
    for row in rows {
        let row = row?;
        if row.included() && (kind != "movie" || row.movie_main()) {
            matches.push(row);
        }
    }
    if matches.is_empty() {
        if let Some(id) = pin
            && let Some(found) = resource(db, id)?
            && found.source_id != source
        {
            return Err(Error::new(
                "SOURCE_MISMATCH",
                4,
                "The selected version is from another source.",
            )
            .with_details(json!({"resourceId":id,"sourceId":found.source_id})));
        }
        return Err(Error::not_found(
            "A requested work, episode, or version is unavailable in the selected source.",
        )
        .with_details(
            json!({"workIdentity":identity,"sourceId":source,"season":season,"episode":episode}),
        ));
    }
    Ok(matches)
}

fn resource(db: &Connection, id: i64) -> Result<Option<Resource>> {
    let selected = db
        .query_row(
            &format!(
                "{RESOURCE_COLUMNS} AND {ROOT_ENABLED} AND {LIBRARY_MEMBERSHIP_ENABLED} AND r.id=?"
            ),
            [id],
            resource_row,
        )
        .optional()?;
    Ok(selected.filter(Resource::included))
}

fn resource_row(row: &Row<'_>) -> rusqlite::Result<Resource> {
    Ok(Resource {
        id: row.get(0)?,
        root_id: row.get(1)?,
        source_id: row.get(2)?,
        source_kind: row.get(3)?,
        source_name: row.get(4)?,
        name: row.get(5)?,
        path: row.get(6)?,
        parent: row.get(7)?,
        path_key: row.get(8)?,
        kind: row.get(9)?,
        work_id: row.get(10)?,
        media_type: row.get(11)?,
        title: row.get(12)?,
        season: row.get(13)?,
        episode: row.get(14)?,
        extra: row.get(15)?,
        binding: row.get(16)?,
        year: row.get(17)?,
        poster: row.get(18)?,
        backdrop: row.get(19)?,
        server_identity: row.get(20)?,
    })
}

impl Resource {
    fn target_key(&self) -> String {
        if let Some(id) = self.work_id
            && (self.movie_main()
                || self.media_type.as_deref() == Some("tv")
                    && self.season.is_some()
                    && self.episode.is_some())
        {
            format!(
                "work:{id}:{}:{}",
                self.season.unwrap_or(-1),
                self.episode.unwrap_or(-1)
            )
        } else {
            format!("path:{}", self.path_key)
        }
    }

    fn included(&self) -> bool {
        !self.parent.split(['/', '\\']).any(|part| {
            let part: String = part
                .chars()
                .map(|ch| match ch {
                    '\u{3000}' => ' ',
                    '\u{ff01}'..='\u{ff5e}' => char::from_u32(ch as u32 - 0xfee0).unwrap(),
                    _ => ch,
                })
                .collect();
            let part = part
                .trim_matches(|ch: char| ch.is_whitespace() || "《》[](){}「」『』".contains(ch));
            matches!(
                part.to_ascii_lowercase().as_str(),
                "scan" | "scans" | "cd" | "cds"
            )
        })
    }

    fn movie_main(&self) -> bool {
        self.media_type.as_deref() == Some("movie")
            && self.extra != "extra"
            && (self.extra == "non_extra"
                || matches!(self.kind.as_str(), "iso" | "bdmv")
                || self.work_id.is_some()
                    && (matches!(self.binding.as_str(), "search" | "nfo" | "server")
                        || self.binding == "explicit" && has_tmdb_marker(&self.name)))
    }
}

fn has_tmdb_marker(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.match_indices(['[', '{']).any(|(index, separator)| {
        let expected = if separator == "[" { ']' } else { '}' };
        let tail = &name[index + 1..];
        let Some(piece) = tail
            .strip_prefix("tmdb-")
            .or_else(|| tail.strip_prefix("tmdbid-"))
        else {
            return false;
        };
        piece.split_once(expected).is_some_and(|(digits, _)| {
            !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit())
        })
    })
}

fn normalize_items(items: &mut [Item]) {
    items.sort_by(|first, second| (first.position, &first.id).cmp(&(second.position, &second.id)));
}

pub fn load(db: &Connection, id: &str) -> Result<Option<Snapshot>> {
    let mut header = db.query_row(
        "SELECT id,name,source_id,source_kind,source_name,kind,server_identity,remote_id,created_at,error
         FROM film_playlists WHERE id=?",
        [id],
        |row| Ok(Snapshot {
            id:row.get(0)?,name:row.get(1)?,source_id:row.get(2)?,source_kind:row.get(3)?,source_name:row.get(4)?,
            kind:row.get(5)?,server_identity:row.get(6)?,remote_id:row.get(7)?,created_at:row.get(8)?,error:row.get(9)?,
            items:Vec::new(),scopes:Vec::new(),
        }),
    ).optional()?;
    let Some(snapshot) = header.as_mut() else {
        return Ok(None);
    };
    let mut query = db.prepare(
        "SELECT id,target_key,work_id,season_number,episode_number,pinned_path,server_item_id,position,excluded,versions_json,display_json
         FROM film_playlist_items WHERE playlist_id=? ORDER BY position,id"
    )?;
    snapshot.items = query
        .query_map([id], |row| {
            Ok(Item {
                id: row.get(0)?,
                target: row.get(1)?,
                work_id: row.get(2)?,
                season: row.get(3)?,
                episode: row.get(4)?,
                pinned_path: row.get(5)?,
                server_item_id: row.get(6)?,
                position: row.get(7)?,
                excluded: row.get(8)?,
                versions: row.get(9)?,
                display: row.get(10)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut scopes = db.prepare(
        "SELECT work_id,season_number,position FROM film_playlist_scopes WHERE playlist_id=? ORDER BY position,work_id,season_number"
    )?;
    snapshot.scopes = scopes
        .query_map([id], |row| {
            Ok(Scope {
                work_id: row.get(0)?,
                season: row.get(1)?,
                position: row.get(2)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?;
    Ok(header)
}

impl Change {
    pub fn reverse(id: String, before: Option<Snapshot>, after: Option<Snapshot>) -> Self {
        Self {
            id,
            before: after,
            after: before,
            selected: Vec::new(),
        }
    }

    pub fn verify(&self, db: &Connection) -> Result<()> {
        if load(db, &self.id)? != self.before {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The playlist changed since the plan was created.",
            )
            .with_details(json!({"playlistId":self.id})));
        }
        for checked in &self.selected {
            if resource(db, checked.id)?.as_ref() != Some(checked) {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A playback resource changed since the plan was created.",
                )
                .with_details(json!({"playlistId":self.id,"resourceId":checked.id})));
            }
        }
        Ok(())
    }

    pub fn overview(&self) -> Value {
        let info = |snapshot: &Snapshot| {
            let items: Vec<_> = snapshot
                .items
                .iter()
                .filter(|item| !item.excluded)
                .map(|item| {
                    let mut details = json!({
                        "entryId":item.id, "target":item.target, "position":item.position,
                        "pinnedPath":item.pinned_path,"season":item.season,"episode":item.episode,
                    });
                    if snapshot.source_id == CROSS_SOURCE_ID {
                        let display: Value =
                            serde_json::from_str(&item.display).unwrap_or(Value::Null);
                        details["sourceId"] = display["crossSource"]["id"].clone();
                        details["pinnedResourceId"] =
                            display["crossSource"]["pinnedResourceId"].clone();
                        details["pinnedRootId"] = display["crossSource"]["pinnedRootId"].clone();
                    }
                    details
                })
                .collect();
            json!({"name":snapshot.name,"sourceId":snapshot.source_id,"itemCount":items.len(),"items":items})
        };
        json!({
            "playlistId":self.id,"before":self.before.as_ref().map(info),"after":self.after.as_ref().map(info)
        })
    }

    pub fn apply(&self, db: &Connection) -> Result<Value> {
        self.verify(db)?;
        if let Some(after) = &self.after {
            db.execute(
                "INSERT INTO film_playlists (id,name,source_id,source_kind,source_name,kind,server_identity,remote_id,created_at,error)
                 VALUES (?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                params![after.id,after.name,after.source_id,after.source_kind,after.source_name,after.kind,
                        after.server_identity,after.remote_id,after.created_at,after.error],
            )?;
            if self.before.as_ref().is_none_or(|original| {
                original.items != after.items || original.scopes != after.scopes
            }) {
                db.execute(
                    "DELETE FROM film_playlist_items WHERE playlist_id=?",
                    [&after.id],
                )?;
                db.execute(
                    "DELETE FROM film_playlist_scopes WHERE playlist_id=?",
                    [&after.id],
                )?;
                let mut add = db.prepare(
                    "INSERT INTO film_playlist_items (id,playlist_id,target_key,work_id,season_number,episode_number,
                     pinned_path,server_item_id,position,excluded,versions_json,display_json) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)"
                )?;
                for item in &after.items {
                    add.execute(params![
                        item.id,
                        after.id,
                        item.target,
                        item.work_id,
                        item.season,
                        item.episode,
                        item.pinned_path,
                        item.server_item_id,
                        item.position,
                        item.excluded,
                        item.versions,
                        item.display
                    ])?;
                }
                let mut add = db.prepare("INSERT INTO film_playlist_scopes (playlist_id,work_id,season_number,position) VALUES (?,?,?,?)")?;
                for scope in &after.scopes {
                    add.execute(params![
                        after.id,
                        scope.work_id,
                        scope.season,
                        scope.position
                    ])?;
                }
            }
        } else {
            db.execute("DELETE FROM film_playlists WHERE id=?", [&self.id])?;
        }
        Ok(json!({"playlistId":self.id,"deleted":self.after.is_none(),
            "itemCount":self.after.as_ref().map_or(0, |snapshot|snapshot.items.iter().filter(|item|!item.excluded).count())}))
    }
}
