use std::time::Duration;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use clap::Args;
use rusqlite::{Connection, OptionalExtension, Row, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    protocol::{Error, Response, Result},
    store::{ROOT_ENABLED, Root, revision},
};

const PLAYLIST_COLUMNS: &[(&str, &str)] = &[
    ("id", "ID"),
    ("name", "Name"),
    ("sourceName", "Source"),
    ("kind", "Kind"),
    ("itemCount", "Items"),
];
const PLAYLIST_ENTRY_COLUMNS: &[(&str, &str)] = &[
    ("position", "Position"),
    ("title", "Title"),
    ("season", "Season"),
    ("episode", "Episode"),
    ("versionCount", "Versions"),
    ("entryId", "Entry ID"),
];
const WORK_COLUMNS: &[(&str, &str)] = &[
    ("identity", "Identity"),
    ("title", "Title"),
    ("kind", "Kind"),
    ("year", "Year"),
];
const RESOURCE_COLUMNS: &[(&str, &str)] = &[
    ("id", "ID"),
    ("name", "Name"),
    ("sourceId", "Source"),
    ("season", "Season"),
    ("episode", "Episode"),
];
const EPISODE_COLUMNS: &[(&str, &str)] = &[
    ("season", "Season"),
    ("episode", "Episode"),
    ("availableVersions", "Available"),
    ("missingVersions", "Missing"),
];
const RELATION_COLUMNS: &[(&str, &str)] = &[
    ("identity", "Identity"),
    ("title", "Title"),
    ("kind", "Relation"),
];
const ROOT_COLUMNS: &[(&str, &str)] = &[
    ("id", "ID"),
    ("name", "Name"),
    ("sourceId", "Source"),
    ("kind", "Kind"),
    ("enabled", "Enabled"),
];

#[derive(Args, Default)]
pub struct PageArgs {
    #[arg(long, default_value_t = 50, value_parser = clap::value_parser!(u32).range(1..=200))]
    pub limit: u32,
    #[arg(long)]
    pub cursor: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct Cursor {
    snapshot: String,
    query: String,
    filter: Value,
    last: Value,
}

pub struct Page<'a> {
    snapshot: String,
    query: &'static str,
    filter: Value,
    boundary: Value,
    revision: Option<i64>,
    args: &'a PageArgs,
}

impl<'a> Page<'a> {
    pub fn start(
        root: &Root,
        db: &Connection,
        query: &'static str,
        filter: Value,
        args: &'a PageArgs,
    ) -> Result<Self> {
        let revision = revision(db)?;
        let snapshot = root.fingerprint(revision)?;
        let boundary = if let Some(encoded) = &args.cursor {
            let parse = || {
                if encoded.len() > 4096 {
                    return None;
                }
                let bytes = URL_SAFE_NO_PAD.decode(encoded).ok()?;
                serde_json::from_slice::<Cursor>(&bytes).ok()
            };
            let cursor =
                parse().ok_or_else(|| Error::invalid("cursor", "The paging cursor is invalid."))?;
            if cursor.snapshot != snapshot || cursor.query != query || cursor.filter != filter {
                return Err(Error::new(
                    "STALE_CURSOR",
                    4,
                    "The collection changed or the cursor belongs to a different query.",
                )
                .with_hint("Run the query again without a cursor."));
            }
            cursor.last
        } else {
            Value::Null
        };
        Ok(Self {
            snapshot,
            query,
            filter,
            boundary,
            revision,
            args,
        })
    }

    pub fn after_text(&self) -> Result<&str> {
        if self.boundary.is_null() {
            return Ok("");
        }
        self.boundary
            .as_str()
            .ok_or_else(|| Error::invalid("cursor", "The cursor key is invalid."))
    }

    pub fn after_id(&self) -> Result<i64> {
        if self.boundary.is_null() {
            return Ok(0);
        }
        self.boundary
            .as_i64()
            .filter(|id| *id > 0)
            .ok_or_else(|| Error::invalid("cursor", "The cursor key is invalid."))
    }

    pub fn limit(&self) -> u32 {
        self.args.limit + 1
    }

    pub fn finish(
        self,
        mut items: Vec<Value>,
        key: &str,
        columns: &'static [(&'static str, &'static str)],
    ) -> Result<Response> {
        let has_more = items.len() > self.args.limit as usize;
        let next = if has_more {
            items.pop();
            let last = items
                .last()
                .and_then(|row| row.get(key))
                .cloned()
                .ok_or_else(|| Error::integrity("The result has no pagination key."))?;
            let state = Cursor {
                snapshot: self.snapshot,
                query: self.query.to_owned(),
                filter: self.filter,
                last,
            };
            let bytes = serde_json::to_vec(&state)
                .map_err(|_| Error::integrity("Could not encode a paging cursor."))?;
            Some(URL_SAFE_NO_PAD.encode(bytes))
        } else {
            None
        };
        Ok(Response {
            revision: self.revision,
            ..Response::rows(
                json!({
                    "items": items,
                    "page": {"limit":self.args.limit,"hasMore":has_more,"nextCursor":next,"revision":self.revision}
                }),
                columns,
            )
        })
    }
}

pub fn playlists(
    root: &Root,
    timeout: Duration,
    source: Option<&str>,
    page: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "playlist list", json!({"sourceId":source}), page)?;
    let mut query = db.prepare(
        "SELECT p.id,p.name,p.source_id,p.source_name,p.kind,
         (SELECT COUNT(*) FROM film_playlist_items i WHERE i.playlist_id=p.id AND i.excluded=0)
         FROM film_playlists p
         WHERE (?1 IS NULL OR p.source_id=?1) AND p.id>?2
           AND NOT EXISTS (SELECT 1 FROM catalog_preferences q
             WHERE q.key='server_enabled:' || p.source_id AND q.value_json='false')
         ORDER BY p.id LIMIT ?3",
    )?;
    let rows = query
        .query_map(
            params![source, page.after_text()?, page.limit()],
            playlist_header,
        )?
        .collect::<rusqlite::Result<_>>()?;
    page.finish(rows, "id", PLAYLIST_COLUMNS)
}

fn playlist_header(row: &Row<'_>) -> rusqlite::Result<Value> {
    let kind: String = row.get(4)?;
    Ok(json!({
        "id":row.get::<_, String>(0)?, "name":row.get::<_, String>(1)?,
        "sourceId":row.get::<_, String>(2)?, "sourceName":row.get::<_, String>(3)?,
        "kind":kind, "readOnly":kind=="server", "itemCount":row.get::<_, i64>(5)?,
    }))
}

pub fn playlist(root: &Root, timeout: Duration, id: &str, page: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "playlist get", json!({"id":id}), page)?;
    let header = db
        .query_row(
            "SELECT p.id,p.name,p.source_id,p.source_name,p.kind,
         (SELECT COUNT(*) FROM film_playlist_items i WHERE i.playlist_id=p.id AND i.excluded=0)
         FROM film_playlists p WHERE p.id=?",
            [id],
            playlist_header,
        )
        .optional()?
        .ok_or_else(|| Error::not_found("The playlist does not exist."))?;
    let mut query = db.prepare(
        "SELECT i.id,i.position,i.target_key,w.identity_key,i.season_number,i.episode_number,
           json_extract(i.display_json,'$.title'),json_array_length(i.versions_json),i.pinned_path
         FROM film_playlist_items i LEFT JOIN works w ON w.id=i.work_id
         WHERE i.playlist_id=?1 AND i.excluded=0
           AND (i.position>?2 OR (i.position=?2 AND i.id>?3))
         ORDER BY i.position,i.id LIMIT ?4",
    )?;
    let (position, entry) = if page.boundary.is_null() {
        (i64::MIN, "")
    } else {
        (
            page.boundary
                .get(0)
                .and_then(Value::as_i64)
                .ok_or_else(|| Error::invalid("cursor", "The entry position is invalid."))?,
            page.boundary
                .get(1)
                .and_then(Value::as_str)
                .ok_or_else(|| Error::invalid("cursor", "The entry ID is invalid."))?,
        )
    };
    let rows = query
        .query_map(params![id, position, entry, page.limit()], |row| {
            let id: String = row.get(0)?;
            let position: i64 = row.get(1)?;
            Ok(json!({
                "entryId":id,"position":position,"workIdentity":row.get::<_,Option<String>>(3)?,
                "season":row.get::<_,Option<i64>>(4)?,"episode":row.get::<_,Option<i64>>(5)?,
                "title":row.get::<_,Option<String>>(6)?,"versionCount":row.get::<_,i64>(7)?,
                "target":row.get::<_,String>(2)?,"pinnedPath":row.get::<_,Option<String>>(8)?,
                "cursorKey":[position,id]
            }))
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut result = page.finish(rows, "cursorKey", PLAYLIST_ENTRY_COLUMNS)?;
    result.data["playlist"] = header;
    if let Some(items) = result.data["items"].as_array_mut() {
        for item in items {
            item.as_object_mut()
                .expect("Playlist entries are built as objects.")
                .remove("cursorKey");
        }
    }
    Ok(result)
}

pub fn episodes(
    root: &Root,
    timeout: Duration,
    identity: &str,
    source: Option<&str>,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let work = work_id(&db, identity)?;
    let page = Page::start(
        root,
        &db,
        "episode list",
        json!({"identity":identity,"source":source}),
        args,
    )?;
    let (season, episode) = if page.boundary.is_null() {
        (-1, 0)
    } else {
        let numbers = |index| page.boundary.get(index).and_then(Value::as_i64);
        numbers(0usize)
            .zip(numbers(1))
            .ok_or_else(|| Error::invalid("cursor", "The episode cursor is invalid."))?
    };
    let mut query = db.prepare(&format!(
        "SELECT r.season_number,r.episode_number,
                SUM(r.availability='present' AND ({ROOT_ENABLED})),
                SUM(r.availability='missing')
         FROM resources r JOIN catalog_roots c ON c.id=r.root_id
         WHERE r.work_id=?1 AND (?2 IS NULL OR c.source_id=?2)
           AND (r.season_number>?3 OR (r.season_number=?3 AND r.episode_number>?4))
         GROUP BY r.season_number,r.episode_number
         ORDER BY r.season_number,r.episode_number LIMIT ?5"
    ))?;
    let rows = query
        .query_map(
            params![work, source, season, episode, page.limit()],
            |row| {
                let season: i64 = row.get(0)?;
                let episode: i64 = row.get(1)?;
                Ok(
                    json!({"season": season, "episode": episode, "special":season==0,
            "availableVersions":row.get::<_,i64>(2)?, "missingVersions":row.get::<_,i64>(3)?,
            "episodeKey":[season,episode]}),
                )
            },
        )?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut result = page.finish(rows, "episodeKey", EPISODE_COLUMNS)?;
    for item in result.data["items"]
        .as_array_mut()
        .expect("Episode list is an array.")
    {
        item.as_object_mut()
            .expect("An episode is an object.")
            .remove("episodeKey");
    }
    Ok(result)
}

pub fn relations(
    root: &Root,
    timeout: Duration,
    identity: &str,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    work_id(&db, identity)?;
    let page = Page::start(
        root,
        &db,
        "relation list",
        json!({"identity":identity}),
        args,
    )?;
    let mut query = db.prepare(
        "SELECT neighbor,w.title,type,auto_override,reversed FROM (
           SELECT second_identity AS neighbor,type,auto_override,0 AS reversed FROM film_relation_edges
           WHERE first_identity=?1 AND second_identity>?2
           UNION ALL
           SELECT first_identity,type,auto_override,1 FROM film_relation_edges
           WHERE second_identity=?1 AND first_identity>?2
         ) AS edges LEFT JOIN works w ON w.identity_key=edges.neighbor
         ORDER BY neighbor LIMIT ?3"
    )?;
    let rows = query
        .query_map(params![identity, page.after_text()?, page.limit()], |row| {
            let kind: String = row.get(2)?;
            let kind = if row.get::<_, bool>(4)? {
                match kind.as_str() {
                    "sequel" => "prequel",
                    "prequel" => "sequel",
                    "sideStory" => "mainStory",
                    "mainStory" => "sideStory",
                    "summary" => "original",
                    "original" => "summary",
                    _ => &kind,
                }
            } else {
                &kind
            };
            Ok(
                json!({"identity":row.get::<_,String>(0)?, "title":row.get::<_,Option<String>>(1)?,
            "kind":kind, "autoOverride":row.get::<_,bool>(3)?}),
            )
        })?
        .collect::<rusqlite::Result<_>>()?;
    page.finish(rows, "identity", RELATION_COLUMNS)
}

fn work_id(db: &Connection, identity: &str) -> Result<i64> {
    db.query_row(
        "SELECT id FROM works WHERE identity_key=?",
        [identity],
        |row| row.get(0),
    )
    .optional()?
    .ok_or_else(|| Error::not_found("The work does not exist."))
}

pub fn roots(
    root: &Root,
    timeout: Duration,
    source: Option<&str>,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let page = Page::start(root, &db, "root list", json!({"sourceId":source}), args)?;
    let mut query = db.prepare(&format!(
        "SELECT c.id,c.source_id,c.source_kind,c.root_path,c.media_type,c.display_name,({ROOT_ENABLED}),c.scan_status
         FROM catalog_roots c WHERE (?1 IS NULL OR c.source_id=?1) AND c.id>?2 ORDER BY c.id LIMIT ?3",
    ))?;
    let values = query.query_map(params![source,page.after_id()?,page.limit()], |row| {
        Ok(json!({
            "id":row.get::<_,i64>(0)?,"sourceId":row.get::<_,String>(1)?,"sourceKind":row.get::<_,String>(2)?,
            "path":row.get::<_,String>(3)?,"kind":row.get::<_,String>(4)?,"name":row.get::<_,String>(5)?,
            "enabled":row.get::<_,bool>(6)?,"scanStatus":row.get::<_,String>(7)?,
        }))
    })?.collect::<rusqlite::Result<_>>()?;
    page.finish(values, "id", ROOT_COLUMNS)
}

pub fn works(
    root: &Root,
    timeout: Duration,
    text: Option<&str>,
    source: Option<&str>,
    root_id: Option<i64>,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let query_name = if text.is_some() {
        "library search"
    } else {
        "library list"
    };
    let page = Page::start(
        root,
        &db,
        query_name,
        json!({"sourceId":source,"rootId":root_id,"text":text}),
        args,
    )?;
    let mut query = db.prepare(&format!(
        "SELECT w.id,w.identity_key,w.media_type,w.title,w.original_title,w.year,w.metadata_origin
         FROM works w WHERE w.id>?1 AND (?2 IS NULL OR instr(lower(w.title),lower(?2))>0
            OR instr(lower(w.original_title),lower(?2))>0)
         AND EXISTS(SELECT 1 FROM resources r JOIN catalog_roots c ON c.id=r.root_id
           WHERE r.work_id=w.id AND r.availability='present' AND {ROOT_ENABLED}
             AND (?3 IS NULL OR c.source_id=?3) AND (?4 IS NULL OR c.id=?4))
         ORDER BY w.id LIMIT ?5",
    ))?;
    let values = query
        .query_map(
            params![page.after_id()?, text, source, root_id, page.limit()],
            work_record,
        )?
        .collect::<rusqlite::Result<_>>()?;
    page.finish(values, "id", WORK_COLUMNS)
}

fn work_record(row: &Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "id":row.get::<_,i64>(0)?,"identity":row.get::<_,String>(1)?,"kind":row.get::<_,String>(2)?,
        "title":row.get::<_,String>(3)?,"originalTitle":row.get::<_,String>(4)?,
        "year":row.get::<_,Option<i64>>(5)?,"metadataOrigin":row.get::<_,String>(6)?,
    }))
}

pub fn work(root: &Root, timeout: Duration, identity: &str) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    let mut data = db.query_row(
        "SELECT id,identity_key,media_type,title,original_title,year,metadata_origin FROM works WHERE identity_key=?",
        [identity], work_record,
    ).optional()?.ok_or_else(|| Error::not_found("The work does not exist."))?;
    data["overview"] = json!(db.query_row(
        "SELECT overview FROM works WHERE identity_key=?",
        [identity],
        |row| row.get::<_, String>(0)
    )?);
    Ok(Response {
        revision: revision(&db)?,
        ..Response::item(data)
    })
}

pub fn resources(
    root: &Root,
    timeout: Duration,
    identity: Option<&str>,
    source: Option<&str>,
    root_id: Option<i64>,
    pending: bool,
    args: &PageArgs,
) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    if let Some(identity) = identity {
        let exists: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM works WHERE identity_key=?)",
            [identity],
            |row| row.get(0),
        )?;
        if !exists {
            return Err(Error::not_found("The work does not exist."));
        }
    }
    let page = Page::start(
        root,
        &db,
        if pending {
            "library pending"
        } else {
            "resource list"
        },
        json!({"identity":identity,"sourceId":source,"rootId":root_id}),
        args,
    )?;
    let mut query = db.prepare(&format!(
        "SELECT r.id,r.root_id,c.source_id,r.name,r.relative_path,r.media_kind,r.availability,
            w.identity_key,r.season_number,r.episode_number,r.binding_origin,r.review_required
         FROM resources r JOIN catalog_roots c ON c.id=r.root_id LEFT JOIN works w ON w.id=r.work_id
         WHERE r.id>?1 AND (?2 IS NULL OR w.identity_key=?2) AND (?3 IS NULL OR c.source_id=?3)
           AND (?4 IS NULL OR c.id=?4)
           AND (?5=0 OR ({ROOT_ENABLED} AND r.availability='present' AND
              (r.work_id IS NULL OR r.review_required=1 OR
               (COALESCE(w.media_type,c.media_type)='tv' AND r.season_number IS NULL))))
         ORDER BY r.id LIMIT ?6",
    ))?;
    let values = query.query_map(params![page.after_id()?,identity,source,root_id,pending,page.limit()], |row| {
        Ok(json!({
            "id":row.get::<_,i64>(0)?,"rootId":row.get::<_,i64>(1)?,"sourceId":row.get::<_,String>(2)?,
            "name":row.get::<_,String>(3)?,"path":row.get::<_,String>(4)?,"kind":row.get::<_,String>(5)?,
            "availability":row.get::<_,String>(6)?,"workIdentity":row.get::<_,Option<String>>(7)?,
            "season":row.get::<_,Option<i64>>(8)?,"episode":row.get::<_,Option<i64>>(9)?,
            "bindingOrigin":row.get::<_,String>(10)?,"reviewRequired":row.get::<_,bool>(11)?,
        }))
    })?.collect::<rusqlite::Result<_>>()?;
    page.finish(values, "id", RESOURCE_COLUMNS)
}
