use std::{collections::BTreeMap, io::Read, thread, time::Duration};

use reqwest::{StatusCode, blocking::Client, redirect::Policy};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    credentials::credential,
    protocol::{Error, Response, Result},
    source::{direct_commit, direct_replay, utc_millis},
    store::{ROOT_ENABLED, Root},
    task::{Lease, Spec},
};

const TMDB: &str = "https://api.themoviedb.org/3";
const LIMIT: u64 = 4 * 1024 * 1024;
const COLUMNS: &[(&str, &str)] = &[
    ("identity", "Identity"),
    ("title", "Title"),
    ("kind", "Kind"),
    ("year", "Year"),
];

struct Tmdb {
    client: Client,
    token: String,
    origin: String,
}

impl Tmdb {
    fn new(timeout: Duration) -> Result<Self> {
        let raw = credential("StreamPath/tmdb")?.ok_or_else(|| {
            Error::new(
                "AUTH_REQUIRED",
                6,
                "Set the TMDB API read access token before querying TMDB.",
            )
        })?;
        let token = String::from_utf8(raw)
            .map_err(|_| Error::integrity("The TMDB credential is not UTF-8."))?;
        if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(Error::integrity("The TMDB credential is invalid."));
        }
        let client = Client::builder()
            .redirect(Policy::none())
            .timeout(timeout)
            .build()
            .map_err(|_| {
                Error::new(
                    "NETWORK_ERROR",
                    6,
                    "Could not initialize the TMDB connection.",
                )
            })?;
        Ok(Self {
            client,
            token,
            origin: TMDB.to_owned(),
        })
    }

    fn get(&self, endpoint: &str, query: &[(&str, &str)]) -> Result<Option<Value>> {
        let url = format!("{}/{endpoint}", self.origin);
        let mut retries = 0;
        let response = loop {
            let response = self
                .client
                .get(&url)
                .query(query)
                .bearer_auth(&self.token)
                .send()
                .map_err(|error| {
                    if error.is_timeout() {
                        Error::new("TIMEOUT", 5, "The TMDB request timed out.")
                    } else {
                        Error::new("NETWORK_ERROR", 6, "Could not reach the TMDB service.")
                    }
                })?;
            if response.status() == StatusCode::TOO_MANY_REQUESTS
                && retries < 1
                && let Some(delay) = response
                    .headers()
                    .get("Retry-After")
                    .and_then(|value| value.to_str().ok())
                    .and_then(|value| value.parse::<u64>().ok())
                    .filter(|delay| *delay <= 5)
            {
                thread::sleep(Duration::from_secs(delay));
                retries += 1;
                continue;
            }
            break response;
        };
        match response.status() {
            StatusCode::NOT_FOUND => return Ok(None),
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
                return Err(Error::new(
                    "AUTH_FAILED",
                    6,
                    "TMDB rejected the saved credential.",
                ));
            }
            StatusCode::OK => {}
            status => {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "TMDB returned an unsuccessful response.",
                )
                .with_details(json!({"httpStatus":status.as_u16()})));
            }
        }
        let mut bytes = Vec::new();
        response
            .take(LIMIT + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| Error::new("NETWORK_ERROR", 6, "The TMDB response could not be read."))?;
        if bytes.len() as u64 > LIMIT {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "The TMDB response exceeds the supported size.",
            ));
        }
        serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| Error::new("NETWORK_ERROR", 6, "The TMDB response is invalid JSON."))
    }
}

pub fn search(root: &Root, timeout: Duration, text: &str, kind: Option<&str>) -> Result<Response> {
    let text = text.trim();
    if text.is_empty() || text.chars().count() > 256 {
        return Err(Error::invalid(
            "query",
            "Enter a search title between 1 and 256 characters.",
        ));
    }
    if kind.is_some_and(|kind| !matches!(kind, "movie" | "tv")) {
        return Err(Error::invalid("type", "Select movie or tv."));
    }
    let db = root.catalog(timeout)?;
    let language: String = db.query_row(
        "SELECT metadata_language FROM catalog_settings WHERE id=1",
        [],
        |row| row.get(0),
    )?;
    let api = Tmdb::new(timeout)?;
    let endpoint = format!("search/{}", kind.unwrap_or("multi"));
    let reply = api
        .get(&endpoint, &[("query", text), ("language", &language)])?
        .ok_or_else(|| {
            Error::new(
                "NETWORK_ERROR",
                6,
                "TMDB did not provide a search response.",
            )
        })?;
    let entries = reply["results"]
        .as_array()
        .ok_or_else(|| Error::new("NETWORK_ERROR", 6, "TMDB did not return a result list."))?;
    let mut output = Vec::new();
    for entry in entries {
        let Some(media) = kind
            .or_else(|| entry["media_type"].as_str())
            .filter(|media| matches!(*media, "movie" | "tv"))
        else {
            continue;
        };
        if let Some(id) = entry["id"].as_i64().filter(|id| *id > 0)
            && let Some(work) = Work::parse(id, media, entry.clone())
        {
            output.push(json!({"identity":format!("tmdb:{}:{}",work.media,work.id),"title":work.title,
                "originalTitle":work.original,"kind":work.media,"year":work.year,"overview":work.overview,"source":"tmdb"}));
        }
    }
    Ok(Response::rows(
        json!({"items":output,"servicePage":reply["page"],"totalPages":reply["total_pages"]}),
        COLUMNS,
    ))
}

type MatchKey = (String, i64, Option<i64>);
type WorkDetails = (Work, Option<Value>);

struct Candidate {
    resource: i64,
    id: i64,
    media: String,
    season: Option<i64>,
    episode: Option<i64>,
}

pub fn scrape(
    root: &Root,
    timeout: Duration,
    id: i64,
    limit: u32,
    request: &str,
    resume: bool,
    started: impl FnOnce(),
) -> Result<Response> {
    let digest = format!(
        "{:x}",
        Sha256::digest(
            json!({"kind":"library.scrape","rootId":id,"limit":limit})
                .to_string()
                .as_bytes()
        )
    );
    let (_owner, mut db) = root.writable_catalog(timeout)?;
    if let Some(result) = direct_replay(&db, request, &digest)? {
        return Ok(result);
    }
    let task = Lease::start(
        root,
        &db,
        Spec {
            id: request,
            kind: "library.scrape",
            catalog_root: id,
            limit: Some(limit),
            resume,
        },
    )?;
    started();
    let result = (|| {
        let (kind,category,enabled,generation):(String,String,bool,i64)=db.query_row(
        &format!("SELECT c.source_kind,c.media_type,({ROOT_ENABLED}),c.scan_generation FROM catalog_roots c WHERE c.id=?"),
        [id],|row|Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?)),
    ).optional()?.ok_or_else(||Error::not_found("The catalog root does not exist."))?;
        if !matches!(kind.as_str(), "local" | "webdav") || !enabled {
            return Err(Error::new(
                "READ_ONLY",
                7,
                "This catalog root is disabled or read-only.",
            ));
        }
        let language: String = db.query_row(
            "SELECT metadata_language FROM catalog_settings WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        let mut query=db.prepare("SELECT id,relative_path FROM resources WHERE root_id=? AND availability='present' AND work_id IS NULL ORDER BY id")?;
        let rows = query.query_map([id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
        let mut candidates = Vec::new();
        let mut pending_count = 0;
        for row in rows {
            let (resource, path) = row?;
            pending_count += 1;
            if candidates.len() < limit as usize
                && let Some(candidate) = candidate_for(resource, &path, &category)
            {
                candidates.push(candidate);
            }
        }
        drop(query);
        if candidates.is_empty() {
            return Ok(Response {
                revision: crate::store::revision(&db)?,
                ..Response::item(json!({
                    "rootId":id,"matched":0,"pending":pending_count,"state":"awaiting_review",
                }))
            });
        }
        let tmdb = Tmdb::new(timeout)?;
        let mut details: BTreeMap<MatchKey, Option<WorkDetails>> = BTreeMap::new();
        let mut eligible = Vec::new();
        for (index, item) in candidates.into_iter().enumerate() {
            task.check()?;
            task.progress(&db, 0, index)?;
            let key = (item.media.clone(), item.id, item.season);
            if !details.contains_key(&key) {
                let overview = tmdb
                    .get(
                        &format!("{}/{}", item.media, item.id),
                        &[("language", &language)],
                    )?
                    .and_then(|data| Work::parse(item.id, &item.media, data));
                let season = if overview.is_some()
                    && let Some(season) = item.season
                {
                    tmdb.get(
                        &format!("tv/{}/season/{season}", item.id),
                        &[("language", &language)],
                    )?
                } else {
                    None
                };
                details.insert(key.clone(), overview.map(|work| (work, season)));
            }
            if let Some(Some((_, season))) = details.get(&key)
                && (item.media == "movie"
                    || season
                        .as_ref()
                        .and_then(|doc| doc["episodes"].as_array())
                        .is_some_and(|episodes| {
                            episodes
                                .iter()
                                .any(|episode| episode["episode_number"].as_i64() == item.episode)
                        }))
            {
                eligible.push((item, key));
            }
        }
        if eligible.is_empty() {
            return Ok(Response {
                revision: crate::store::revision(&db)?,
                ..Response::item(json!({
                    "rootId":id,"matched":0,"pending":pending_count,"state":"awaiting_review",
                }))
            });
        }

        task.check()?;
        let now = utc_millis()?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let unchanged: bool = tx.query_row(
            &format!(
                "SELECT EXISTS(SELECT 1 FROM catalog_roots c WHERE id=? AND
              media_type=? AND scan_generation=? AND ({ROOT_ENABLED}))"
            ),
            params![id, category, generation],
            |row| row.get(0),
        )?;
        if !unchanged {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The scrape root changed during lookup.",
            ));
        }
        tx.execute("UPDATE cli_state SET observe_external=0 WHERE id=1", [])?;
        let mut matched = 0;
        for (item, key) in &eligible {
            let available: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM resources WHERE id=? AND root_id=? AND work_id IS NULL AND availability='present')",
                params![item.resource, id],
                |row| row.get(0),
            )?;
            if !available {
                continue;
            }
            let (work, season) = details[key].as_ref().unwrap();
            let identity = format!("tmdb:{}:{}", work.media, work.id);
            tx.execute(
            "INSERT INTO works (media_type,tmdb_id,identity_key,title,original_title,overview,year,
              poster_path,backdrop_path,metadata_json,metadata_language,metadata_fetched_at)
             VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(identity_key) DO NOTHING",
            params![
                work.media,
                work.id,
                identity,
                work.title,
                work.original,
                work.overview,
                work.year,
                work.poster,
                work.backdrop,
                work.content.to_string(),
                language,
                now
            ],
        )?;
            let work_id: i64 = tx.query_row(
                "SELECT id FROM works WHERE identity_key=?",
                [&identity],
                |row| row.get(0),
            )?;
            if let (Some(number), Some(data)) = (item.season, season) {
                tx.execute(
                "INSERT INTO season_metadata (work_id,season_number,metadata_json,metadata_language,metadata_fetched_at)
                 VALUES (?,?,?,?,?) ON CONFLICT(work_id,season_number) DO NOTHING",
                params![work_id,number,data.to_string(),language,now],
            )?;
            }
            matched += tx.execute(
            "UPDATE resources SET work_id=?,binding_origin='explicit',binding_version=binding_version+1,
                 season_number=?,episode_number=?,episode_mapping_origin=?,review_required=0
             WHERE id=? AND root_id=? AND work_id IS NULL",
            params![work_id,item.season,item.episode,if item.season.is_some(){"filename"}else{"unset"},item.resource,id],
        )?;
        }
        let pending: i64 = tx.query_row(
            "SELECT count(*) FROM resources WHERE root_id=? AND work_id IS NULL AND availability='present'",
            [id],
            |row| row.get(0),
        )?;
        let data = json!({"jobId":request,"rootId":id,"matched":matched,"pending":pending,"state":"completed"});
        let result = direct_commit(
            &tx,
            request,
            &digest,
            "library.scrape",
            Value::Null,
            &data,
            &data,
        )?;
        task.check()?;
        tx.commit()?;
        Ok(result)
    })();
    task.finish(&db, result)
}

fn candidate_for(resource: i64, path: &str, category: &str) -> Option<Candidate> {
    let path = path.to_ascii_lowercase();
    let mut numbers = path
        .match_indices(['[', '{'])
        .filter_map(|(index, bracket)| {
            let tail = &path[index + 1..];
            let tail = tail
                .strip_prefix("tmdb-")
                .or_else(|| tail.strip_prefix("tmdbid-"))?;
            tail.split_once(if bracket == "[" { ']' } else { '}' })?
                .0
                .parse::<i64>()
                .ok()
                .filter(|id| *id > 0)
        });
    let id = numbers.next()?;
    if numbers.any(|candidate| candidate != id) {
        return None;
    }
    let name = path.rsplit('/').next()?;
    let episode = name.match_indices('s').find_map(|(index, _)| {
        let rest = &name[index + 1..];
        let season_end = rest.bytes().take_while(u8::is_ascii_digit).count();
        let season = rest[..season_end].parse::<i64>().ok()?;
        let remainder = rest[season_end..].strip_prefix('e')?;
        let episode_end = remainder.bytes().take_while(u8::is_ascii_digit).count();
        if remainder[episode_end..].starts_with('e') {
            return None;
        }
        let episode = remainder[..episode_end].parse::<i64>().ok()?;
        (episode > 0).then_some((season, episode))
    });
    let media = match (category, episode) {
        ("movie", None) => "movie",
        ("tv" | "mixed", Some(_)) => "tv",
        _ => return None,
    };
    let (season, episode) = episode.unzip();
    Some(Candidate {
        resource,
        id,
        media: media.to_owned(),
        season,
        episode,
    })
}

struct Work {
    id: i64,
    media: String,
    title: String,
    original: String,
    overview: String,
    year: Option<i32>,
    poster: Option<String>,
    backdrop: Option<String>,
    content: Value,
}

impl Work {
    fn parse(id: i64, media: &str, content: Value) -> Option<Self> {
        if content["id"].as_i64() != Some(id) {
            return None;
        }
        let (movie_title, movie_original, date) = if media == "movie" {
            ("title", "original_title", "release_date")
        } else {
            ("name", "original_name", "first_air_date")
        };
        let title = content[movie_title].as_str()?.trim();
        if title.is_empty() {
            return None;
        }
        let image = |key: &str| {
            content[key]
                .as_str()
                .filter(|path| {
                    path.starts_with('/')
                        && !path.starts_with("//")
                        && !path.contains(['\\', '?', '#', ':'])
                })
                .map(str::to_owned)
        };
        Some(Self {
            id,
            media: media.to_owned(),
            title: title.to_owned(),
            original: content[movie_original].as_str().unwrap_or(title).to_owned(),
            overview: content["overview"].as_str().unwrap_or_default().to_owned(),
            year: content[date]
                .as_str()
                .and_then(|date| date.get(..4))
                .and_then(|year| year.parse().ok()),
            poster: image("poster_path"),
            backdrop: image("backdrop_path"),
            content,
        })
    }
}
