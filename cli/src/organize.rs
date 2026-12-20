use std::{collections::BTreeSet, time::Duration};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    catalog::{Page, PageArgs, work_id},
    protocol::{Error, Response, Result, request_id},
    store::{Root, revision},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct FavoriteInput {
    works: Vec<FavoriteEdit>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct FavoriteEdit {
    work_identity: String,
    favorite: bool,
}

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "camelCase", deny_unknown_fields)]
enum CollectionInput {
    Put {
        id: Option<String>,
        name: String,
        members: Vec<String>,
    },
    Delete {
        id: String,
    },
}

#[derive(Clone, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Collection {
    name: String,
    members: BTreeSet<String>,
    cover_work_id: Option<i64>,
    poster_path: Option<String>,
    custom_path: Option<String>,
}

#[derive(Deserialize, PartialEq, Serialize)]
#[serde(tag = "target", rename_all = "camelCase")]
pub enum Snapshot {
    Favorite {
        identity: String,
        value: Option<i64>,
    },
    Collection {
        id: String,
        value: Option<Collection>,
    },
}

#[derive(Deserialize, Serialize)]
pub struct Batch {
    pub before: Vec<Snapshot>,
    pub after: Vec<Snapshot>,
}

impl Batch {
    pub fn prepare(root: &Root, db: &Connection, domain: &str, payload: Value) -> Result<Self> {
        let batch = if domain == "favorite" {
            let input: FavoriteInput = decode(payload)?;
            if input.works.is_empty() {
                return Err(Error::invalid(
                    "works",
                    "Supply at least one favorite edit.",
                ));
            }
            let now = crate::source::utc_millis()?;
            let mut seen = BTreeSet::new();
            let mut before = Vec::new();
            let mut after = Vec::new();
            for edit in input.works {
                let identity = edit.work_identity;
                if !seen.insert(identity.clone()) {
                    return Err(Error::invalid(
                        "works",
                        "Each favorite may be edited once per plan.",
                    ));
                }
                let value = read_favorite(db, &identity)?;
                after.push(Snapshot::Favorite {
                    identity: identity.clone(),
                    value: edit.favorite.then_some(value.unwrap_or(now)),
                });
                before.push(Snapshot::Favorite { identity, value });
            }
            Self { before, after }
        } else {
            let input: CollectionInput = decode(payload)?;
            let (before, after) = match input {
                CollectionInput::Put { id, name, members } => {
                    let name = name.trim();
                    if name.is_empty() {
                        return Err(Error::invalid(
                            "name",
                            "The collection name must not be empty.",
                        ));
                    }
                    let (id, before) = match id {
                        Some(id) => {
                            require_custom(db, &id)?;
                            let current = read_collection(db, &id)?.ok_or_else(|| {
                                Error::not_found("The collection does not exist.")
                            })?;
                            (id, Some(current))
                        }
                        None => (format!("custom:{}", request_id(None)?), None),
                    };
                    let mut members_set = BTreeSet::new();
                    for member in members {
                        work_id(db, &member)?;
                        if !members_set.insert(member) {
                            return Err(Error::invalid(
                                "members",
                                "The collection contains duplicate members.",
                            ));
                        }
                    }
                    let after = Collection {
                        name: name.to_owned(),
                        members: members_set,
                        cover_work_id: before.as_ref().and_then(|value| value.cover_work_id),
                        poster_path: before.as_ref().and_then(|value| value.poster_path.clone()),
                        custom_path: before.as_ref().and_then(|value| value.custom_path.clone()),
                    };
                    (
                        Snapshot::Collection {
                            id: id.clone(),
                            value: before,
                        },
                        Snapshot::Collection {
                            id,
                            value: Some(after),
                        },
                    )
                }
                CollectionInput::Delete { id } => {
                    require_custom(db, &id)?;
                    let before = read_collection(db, &id)?
                        .ok_or_else(|| Error::not_found("The collection does not exist."))?;
                    (
                        Snapshot::Collection {
                            id: id.clone(),
                            value: Some(before),
                        },
                        Snapshot::Collection { id, value: None },
                    )
                }
            };
            Self {
                before: vec![before],
                after: vec![after],
            }
        };
        batch.check_favorite_capacity(root, db)?;
        Ok(batch)
    }

    pub fn reverse(db: &Connection, commit: &Value) -> Result<Self> {
        let parse = |key: &str| {
            serde_json::from_value(commit[key].clone()).map_err(|_| {
                Error::integrity("The collection or favorite commit contains invalid snapshots.")
            })
        };
        let batch = Self {
            before: parse("after")?,
            after: parse("before")?,
        };
        batch.verify(db)?;
        Ok(batch)
    }

    pub fn deletes_collection(&self) -> bool {
        self.after
            .iter()
            .any(|item| matches!(item, Snapshot::Collection { value: None, .. }))
    }

    fn verify(&self, db: &Connection) -> Result<()> {
        for expected in &self.before {
            let actual = match expected {
                Snapshot::Favorite { identity, .. } => Snapshot::Favorite {
                    identity: identity.clone(),
                    value: read_favorite(db, identity)?,
                },
                Snapshot::Collection { id, .. } => {
                    require_custom(db, id)?;
                    Snapshot::Collection {
                        id: id.clone(),
                        value: read_collection(db, id)?,
                    }
                }
            };
            if actual != *expected {
                return Err(
                    Error::new("CONFLICT", 4, "The favorite or collection changed.")
                        .with_details(json!({"expected":expected,"actual":actual})),
                );
            }
        }
        Ok(())
    }

    fn check_favorite_capacity(&self, root: &Root, db: &Connection) -> Result<()> {
        let edits = self
            .after
            .iter()
            .filter_map(|snapshot| match snapshot {
                Snapshot::Favorite { identity, value } => {
                    Some(json!({"identity":identity,"value":value}))
                }
                _ => None,
            })
            .collect::<Vec<_>>();
        if !self.before.iter().zip(&self.after).any(|(before, after)| {
            matches!(
                (before, after),
                (
                    Snapshot::Favorite { value: None, .. },
                    Snapshot::Favorite { value: Some(_), .. }
                )
            )
        }) {
            return Ok(());
        }
        let config = root.read_config()?;
        let limit = &config["mediaLibrary"]["maxFavoritesPerSource"];
        let limit = limit
            .as_i64()
            .or_else(|| limit.as_str()?.trim().parse().ok())
            .unwrap_or(2000)
            .clamp(1, 2000);
        let source: Option<String> = db.query_row(
            "WITH edits AS (
                SELECT w.id, json_extract(e.value,'$.value') AS added
                FROM json_each(?1) e JOIN works w ON w.identity_key=json_extract(e.value,'$.identity')
             ), favorites AS (
                SELECT work_id FROM work_favorites WHERE work_id NOT IN (SELECT id FROM edits)
                UNION ALL SELECT id FROM edits WHERE added IS NOT NULL
             ), affected AS (
                SELECT DISTINCT c.source_id FROM edits JOIN resources r ON r.work_id=edits.id
                JOIN catalog_roots c ON c.id=r.root_id WHERE edits.added IS NOT NULL
             )
             SELECT c.source_id FROM favorites f JOIN resources r ON r.work_id=f.work_id
             JOIN catalog_roots c ON c.id=r.root_id WHERE c.source_id IN (SELECT source_id FROM affected)
             GROUP BY c.source_id HAVING COUNT(DISTINCT f.work_id)>?2 ORDER BY c.source_id LIMIT 1",
            params![json!(edits).to_string(), limit], |r| r.get(0),
        ).optional()?;
        if let Some(source) = source {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The plan exceeds a source's favorites limit.",
            )
            .with_details(json!({"sourceId":source,"limit":limit}))
            .with_hint("Include the existing favorites to remove in this plan."));
        }
        Ok(())
    }

    pub fn overview(&self) -> Value {
        json!({"before":self.before,"after":self.after})
    }

    pub fn apply(&self, root: &Root, db: &Connection) -> Result<Value> {
        self.verify(db)?;
        self.check_favorite_capacity(root, db)?;
        for snapshot in &self.after {
            match snapshot {
                Snapshot::Favorite { identity, value } => {
                    let id = work_id(db, identity)?;
                    if let Some(value) = value {
                        db.execute("INSERT INTO work_favorites(work_id,created_at) VALUES (?,?) ON CONFLICT(work_id) DO UPDATE SET created_at=excluded.created_at", params![id, value])?;
                    } else {
                        db.execute("DELETE FROM work_favorites WHERE work_id=?", [id])?;
                    }
                }
                Snapshot::Collection {
                    id,
                    value: Some(value),
                } => {
                    db.execute(
                        "INSERT INTO film_collections(id,name,cover_work_id,poster_path,custom_path) VALUES (?,?,?,?,?)
                         ON CONFLICT(id) DO UPDATE SET name=excluded.name,cover_work_id=excluded.cover_work_id,
                         poster_path=excluded.poster_path,custom_path=excluded.custom_path",
                        params![id, value.name, value.cover_work_id, value.poster_path, value.custom_path],
                    )?;
                    db.execute("DELETE FROM collection_members WHERE collection_id=?", [id])?;
                    let mut insert = db.prepare_cached(
                        "INSERT INTO collection_members(collection_id,work_id) VALUES (?,?)",
                    )?;
                    for member in &value.members {
                        insert.execute(params![id, work_id(db, member)?])?;
                    }
                }
                Snapshot::Collection { id, value: None } => {
                    db.execute("DELETE FROM film_collections WHERE id=?", [id])?;
                }
            }
        }
        Ok(json!({"operationCount":self.after.len(),"targets":self.after}))
    }
}

fn decode<T: serde::de::DeserializeOwned>(value: Value) -> Result<T> {
    serde_json::from_value(value)
        .map_err(|_| Error::invalid("payload", "The favorite or collection payload is invalid."))
}

fn read_favorite(db: &Connection, identity: &str) -> Result<Option<i64>> {
    Ok(db
        .query_row(
            "SELECT created_at FROM work_favorites WHERE work_id=?",
            [work_id(db, identity)?],
            |r| r.get(0),
        )
        .optional()?)
}

fn require_custom(db: &Connection, id: &str) -> Result<()> {
    if !id.starts_with("custom:")
        || db.query_row(
            "SELECT EXISTS(SELECT 1 FROM film_collections WHERE id=? AND tmdb_id IS NOT NULL)",
            [id],
            |r| r.get::<_, bool>(0),
        )?
    {
        return Err(Error::new(
            "READ_ONLY",
            7,
            "Only custom StreamPath collections can be edited.",
        ));
    }
    Ok(())
}

fn read_collection(db: &Connection, id: &str) -> Result<Option<Collection>> {
    let mut value = db
        .query_row(
            "SELECT name,cover_work_id,poster_path,custom_path FROM film_collections WHERE id=?",
            [id],
            |r| {
                Ok(Collection {
                    name: r.get(0)?,
                    cover_work_id: r.get(1)?,
                    poster_path: r.get(2)?,
                    custom_path: r.get(3)?,
                    members: BTreeSet::new(),
                })
            },
        )
        .optional()?;
    if let Some(value) = &mut value {
        let mut query = db.prepare_cached("SELECT w.identity_key FROM collection_members c JOIN works w ON w.id=c.work_id WHERE c.collection_id=?")?;
        value.members = query
            .query_map([id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
    }
    Ok(value)
}

pub fn favorites(root: &Root, timeout: Duration, args: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "favorite list", Value::Null, args)?;
    let mut query = db.prepare(
        "SELECT w.identity_key,w.title,f.created_at FROM work_favorites f JOIN works w ON w.id=f.work_id
         WHERE w.identity_key>? ORDER BY w.identity_key LIMIT ?",
    )?;
    let items = query.query_map(params![page.after_text()?, page.limit()], |r| Ok(json!({
        "identity":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"createdAtMs":r.get::<_,i64>(2)?,
    })))?.collect::<rusqlite::Result<_>>()?;
    page.finish(
        items,
        "identity",
        &[
            ("identity", "Identity"),
            ("title", "Title"),
            ("createdAtMs", "Added (ms)"),
        ],
    )
}

pub fn collections(root: &Root, timeout: Duration, args: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "collection list", Value::Null, args)?;
    let mut query = db.prepare(
        "SELECT c.id,c.name,COUNT(m.work_id) FROM film_collections c LEFT JOIN collection_members m ON m.collection_id=c.id
         WHERE c.id LIKE 'custom:%' AND c.tmdb_id IS NULL AND c.id>? GROUP BY c.id ORDER BY c.id LIMIT ?",
    )?;
    let items = query.query_map(params![page.after_text()?, page.limit()], |r| Ok(json!({
        "id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"memberCount":r.get::<_,i64>(2)?,
    })))?.collect::<rusqlite::Result<_>>()?;
    page.finish(
        items,
        "id",
        &[("id", "ID"), ("name", "Name"), ("memberCount", "Members")],
    )
}

pub fn collection(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    require_custom(&db, id)?;
    let value = read_collection(&db, id)?
        .ok_or_else(|| Error::not_found("The collection does not exist."))?;
    Ok(Response {
        revision: revision(&db)?,
        ..Response::item(json!({"id":id,"name":value.name,"members":value.members}))
    })
}
