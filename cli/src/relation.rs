use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    catalog::{Page, PageArgs, work_id},
    protocol::{Error, Response, Result, request_id},
    store::{Root, revision},
};

pub const KIND: &str = "relation.update";
pub const REVERT_KIND: &str = "relation.revert";

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Kind {
    Sequel,
    Prequel,
    SideStory,
    MainStory,
    SameSeries,
    Alternative,
    Summary,
    Original,
    Other,
}

impl Kind {
    fn stored(self, reverse: bool) -> &'static str {
        match (self, reverse) {
            (Self::Sequel, false) | (Self::Prequel, true) => "sequel",
            (Self::Prequel, false) | (Self::Sequel, true) => "prequel",
            (Self::SideStory, false) | (Self::MainStory, true) => "sideStory",
            (Self::MainStory, false) | (Self::SideStory, true) => "mainStory",
            (Self::Summary, false) | (Self::Original, true) => "summary",
            (Self::Original, false) | (Self::Summary, true) => "original",
            (Self::SameSeries, _) => "sameSeries",
            (Self::Alternative, _) => "alternative",
            (Self::Other, _) => "other",
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
enum Operation {
    #[serde(rename = "edge.set")]
    Set {
        first: String,
        second: String,
        kind: Kind,
    },
    #[serde(rename = "edge.remove")]
    Remove { first: String, second: String },
    #[serde(rename = "series.put")]
    Series {
        id: Option<String>,
        name: String,
        members: Vec<String>,
        order: Option<Vec<String>>,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    operations: Vec<Operation>,
}

#[derive(Clone, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Edge {
    kind: String,
    auto_override: bool,
}

#[derive(Clone, Deserialize, PartialEq, Serialize)]
pub struct Series {
    name: String,
    members: BTreeMap<String, bool>,
    order: Option<Vec<String>>,
}

#[derive(Clone, Deserialize, PartialEq, Serialize)]
#[serde(tag = "target", rename_all = "camelCase")]
pub enum Snapshot {
    Edge {
        first: String,
        second: String,
        value: Option<Edge>,
    },
    Series {
        id: String,
        value: Option<Series>,
    },
}

#[derive(Deserialize, Serialize)]
pub struct Batch {
    pub before: Vec<Snapshot>,
    pub after: Vec<Snapshot>,
}

impl Batch {
    pub fn prepare(db: &Connection, payload: Value) -> Result<Self> {
        let input: Input = serde_json::from_value(payload).map_err(|_| {
            Error::invalid("payload", "Supply a valid relationship operations array.")
        })?;
        if input.operations.is_empty() {
            return Err(Error::invalid(
                "operations",
                "Supply at least one operation.",
            ));
        }
        let mut edges = BTreeSet::new();
        let mut series = BTreeSet::new();
        let mut batch = Self {
            before: Vec::new(),
            after: Vec::new(),
        };
        for operation in input.operations {
            let (before, after) = match operation {
                Operation::Set {
                    first,
                    second,
                    kind,
                } => {
                    work_id(db, &first)?;
                    work_id(db, &second)?;
                    edge_change(db, first, second, Some(kind), &mut edges)?
                }
                Operation::Remove { first, second } => {
                    edge_change(db, first, second, None, &mut edges)?
                }
                Operation::Series {
                    id,
                    name,
                    members,
                    order,
                } => series_change(db, id, name, members, order, &mut series)?,
            };
            batch.before.push(before);
            batch.after.push(after);
        }
        Ok(batch)
    }

    pub fn reverse(db: &Connection, commit: &Value) -> Result<Self> {
        let parse = |key: &str| {
            serde_json::from_value(commit[key].clone()).map_err(|_| {
                Error::integrity("The relationship commit contains invalid snapshots.")
            })
        };
        let batch = Self {
            before: parse("after")?,
            after: parse("before")?,
        };
        batch.verify(db)?;
        Ok(batch)
    }

    fn verify(&self, db: &Connection) -> Result<()> {
        for expected in &self.before {
            let actual = match expected {
                Snapshot::Edge { first, second, .. } => read_edge(db, first, second)?,
                Snapshot::Series { id, .. } => read_series(db, id)?,
            };
            if actual != *expected {
                return Err(
                    Error::new("CONFLICT", 4, "The relationship or series changed.")
                        .with_details(json!({"expected":expected,"actual":actual})),
                );
            }
        }
        Ok(())
    }

    pub fn overview(&self) -> Value {
        json!({"before":self.before,"after":self.after,"operationCount":self.after.len()})
    }

    pub fn apply(&self, db: &Connection) -> Result<Value> {
        self.verify(db)?;
        for target in &self.after {
            match target {
                Snapshot::Edge {
                    first,
                    second,
                    value: Some(edge),
                } => {
                    work_id(db, first)?;
                    work_id(db, second)?;
                    db.execute(
                        "INSERT INTO film_relation_edges(first_identity,second_identity,type,auto_override)
                         VALUES (?,?,?,?) ON CONFLICT(first_identity,second_identity) DO UPDATE
                         SET type=excluded.type,auto_override=excluded.auto_override",
                        params![first, second, edge.kind, edge.auto_override],
                    )?;
                }
                Snapshot::Edge {
                    first,
                    second,
                    value: None,
                } => {
                    db.execute(
                        "DELETE FROM film_relation_edges WHERE first_identity=? AND second_identity=?",
                        params![first, second],
                    )?;
                }
                Snapshot::Series { id, value } => {
                    db.execute("DELETE FROM film_series_guides WHERE series_id=?", [id])?;
                    db.execute("DELETE FROM film_series_members WHERE series_id=?", [id])?;
                    if let Some(value) = value {
                        db.execute(
                            "INSERT INTO film_series(id,name) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                            params![id, value.name],
                        )?;
                        let mut insert = db.prepare_cached(
                            "INSERT INTO film_series_members(series_id,work_identity,excluded) VALUES (?,?,?)",
                        )?;
                        for (identity, excluded) in &value.members {
                            insert.execute(params![id, identity, excluded])?;
                        }
                        if let Some(order) = &value.order {
                            let order = serde_json::to_string(order)
                                .map_err(|_| Error::integrity("Invalid series order."))?;
                            db.execute(
                                "INSERT INTO film_series_guides(series_id,work_order_json) VALUES (?,?)",
                                params![id, order],
                            )?;
                        }
                    } else {
                        db.execute("DELETE FROM film_series WHERE id=?", [id])?;
                    }
                }
            }
        }
        Ok(json!({"relationChanged":true,"operationCount":self.after.len(),"targets":self.after}))
    }
}

fn read_edge(db: &Connection, first: &str, second: &str) -> Result<Snapshot> {
    let value = db.query_row(
        "SELECT type,auto_override FROM film_relation_edges WHERE first_identity=? AND second_identity=?",
        params![first, second],
        |row| Ok(Edge { kind: row.get(0)?, auto_override: row.get(1)? }),
    ).optional()?;
    Ok(Snapshot::Edge {
        first: first.to_owned(),
        second: second.to_owned(),
        value,
    })
}

fn edge_change(
    db: &Connection,
    first: String,
    second: String,
    kind: Option<Kind>,
    seen: &mut BTreeSet<(String, String)>,
) -> Result<(Snapshot, Snapshot)> {
    if first == second {
        return Err(Error::invalid(
            "second",
            "A relationship must connect two different works.",
        ));
    }
    let reverse = first.encode_utf16().cmp(second.encode_utf16()).is_gt();
    let (first, second) = if reverse {
        (second, first)
    } else {
        (first, second)
    };
    if !seen.insert((first.clone(), second.clone())) {
        return Err(Error::invalid(
            "operations",
            "Each work pair may be edited once per plan.",
        ));
    }
    let before = read_edge(db, &first, &second)?;
    let Snapshot::Edge { value, .. } = &before else {
        unreachable!()
    };
    if kind.is_none() && value.is_none() {
        return Err(Error::not_found("The manual relationship does not exist."));
    }
    let after = Snapshot::Edge {
        first,
        second,
        value: kind.map(|kind| Edge {
            kind: kind.stored(reverse).to_owned(),
            auto_override: value.as_ref().is_some_and(|edge| edge.auto_override),
        }),
    };
    Ok((before, after))
}

fn read_series(db: &Connection, id: &str) -> Result<Snapshot> {
    let name: Option<String> = db
        .query_row("SELECT name FROM film_series WHERE id=?", [id], |r| {
            r.get(0)
        })
        .optional()?;
    let value = if let Some(name) = name {
        let mut query = db.prepare_cached(
            "SELECT work_identity,excluded FROM film_series_members WHERE series_id=?",
        )?;
        let members = query
            .query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        let order = db
            .query_row(
                "SELECT work_order_json FROM film_series_guides WHERE series_id=?",
                [id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .map(|text| {
                serde_json::from_str(&text)
                    .map_err(|_| Error::integrity("The saved series order is invalid."))
            })
            .transpose()?;
        Some(Series {
            name,
            members,
            order,
        })
    } else {
        None
    };
    Ok(Snapshot::Series {
        id: id.to_owned(),
        value,
    })
}

fn series_change(
    db: &Connection,
    id: Option<String>,
    name: String,
    members: Vec<String>,
    order: Option<Vec<String>>,
    seen: &mut BTreeSet<String>,
) -> Result<(Snapshot, Snapshot)> {
    let name = name.trim();
    if name.is_empty() {
        return Err(Error::invalid("name", "The series name must not be empty."));
    }
    let creating = id.is_none();
    let id = match id {
        Some(id) => id,
        None => format!("manual:{}", request_id(None)?),
    };
    if !seen.insert(id.clone()) {
        return Err(Error::invalid(
            "operations",
            "Each series may be edited once per plan.",
        ));
    }
    let before = read_series(db, &id)?;
    let Snapshot::Series { value, .. } = &before else {
        unreachable!()
    };
    if !creating && value.is_none() {
        return Err(Error::not_found("The manual series does not exist."));
    }
    let mut new_members = BTreeMap::new();
    for identity in members {
        work_id(db, &identity)?;
        if new_members.insert(identity, false).is_some() {
            return Err(Error::invalid(
                "members",
                "The series contains duplicate members.",
            ));
        }
    }
    let order = match order {
        Some(order) => {
            let distinct: BTreeSet<_> = order.iter().collect();
            if distinct.len() != order.len() || order.iter().any(|id| !new_members.contains_key(id))
            {
                return Err(Error::invalid(
                    "order",
                    "The series order must reference distinct members.",
                ));
            }
            order
        }
        None => value
            .as_ref()
            .and_then(|old| old.order.as_ref())
            .into_iter()
            .flatten()
            .filter(|id| new_members.contains_key(*id))
            .cloned()
            .collect(),
    };
    let after = Snapshot::Series {
        id,
        value: Some(Series {
            name: name.to_owned(),
            members: new_members,
            order: (!order.is_empty()).then_some(order),
        }),
    };
    Ok((before, after))
}

pub fn list_series(root: &Root, timeout: Duration, args: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "relation series-list", Value::Null, args)?;
    let mut query = db.prepare(
        "SELECT s.id,s.name,COUNT(m.work_identity) FROM film_series s LEFT JOIN film_series_members m
         ON s.id=m.series_id AND m.excluded=0 WHERE s.id>? GROUP BY s.id ORDER BY s.id LIMIT ?",
    )?;
    let rows = query.query_map(params![page.after_text()?, page.limit()], |r| Ok(json!({
        "id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"memberCount":r.get::<_,i64>(2)?,
    })))?.collect::<rusqlite::Result<_>>()?;
    page.finish(
        rows,
        "id",
        &[("id", "ID"), ("name", "Name"), ("memberCount", "Members")],
    )
}

pub fn get_series(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let Snapshot::Series {
        value: Some(series),
        ..
    } = read_series(&db, id)?
    else {
        return Err(Error::not_found("The manual series does not exist."));
    };
    Ok(Response {
        revision: revision(&db)?,
        ..Response::item(json!({
            "id":id,"name":series.name,"order":series.order.unwrap_or_default(),
            "members":series.members.keys().collect::<Vec<_>>(),
        }))
    })
}
