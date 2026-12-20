use std::{collections::BTreeMap, io::Read, thread, time::Duration};

use reqwest::{StatusCode, blocking::Client, redirect::Policy};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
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
    hint: MatchHint,
    media: String,
    season: Option<i64>,
    episode: Option<i64>,
    requires_unique_movie_id: bool,
}

enum MatchHint {
    Explicit(i64),
    Title { title: String, year: Option<i32> },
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
        if !(matches!(kind.as_str(), "local" | "webdav")
            || crate::media_sources::native_kind(&kind))
            || !enabled
        {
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
        let mut inferred = Vec::new();
        let limit = limit as usize;
        let mut pending_count = 0;
        for row in rows {
            let (resource, path) = row?;
            pending_count += 1;
            if candidates.len() < limit
                && let Some(candidate) = candidate_for(resource, &path, &category)
            {
                if matches!(candidate.hint, MatchHint::Explicit(_)) {
                    candidates.push(candidate);
                } else if inferred.len() < limit {
                    inferred.push(candidate);
                }
            }
        }
        drop(query);
        let remaining = limit - candidates.len();
        candidates.extend(inferred.into_iter().take(remaining));
        if candidates.is_empty() {
            return Ok(Response {
                revision: crate::store::revision(&db)?,
                ..Response::item(json!({
                    "rootId":id,"matched":0,"pending":pending_count,"reviewRequired":0,"state":"awaiting_review",
                }))
            });
        }
        let tmdb = Tmdb::new(timeout)?;
        let mut details: BTreeMap<MatchKey, Option<WorkDetails>> = BTreeMap::new();
        let mut tv_ids = BTreeMap::new();
        let mut searches = BTreeMap::new();
        let mut eligible = Vec::new();
        for (index, item) in candidates.into_iter().enumerate() {
            task.check()?;
            task.progress(&db, 0, index)?;
            let (tmdb_id, needs_review) = match &item.hint {
                MatchHint::Explicit(id) => (*id, false),
                MatchHint::Title { title, year } => {
                    let query = (&item.media, title, *year);
                    let choice = match searches.entry((query.0.clone(), query.1.clone(), query.2)) {
                        std::collections::btree_map::Entry::Occupied(entry) => *entry.get(),
                        std::collections::btree_map::Entry::Vacant(entry) => {
                            let mut params =
                                vec![("query", title.as_str()), ("language", language.as_str())];
                            let year_text = year.map(|value| value.to_string());
                            if item.media == "movie"
                                && let Some(value) = &year_text
                            {
                                params.push(("year", value));
                            }
                            let data = tmdb
                                .get(&format!("search/{}", item.media), &params)?
                                .ok_or_else(|| {
                                    Error::new(
                                        "NETWORK_ERROR",
                                        6,
                                        "TMDB did not provide a search response.",
                                    )
                                })?;
                            let results = data["results"].as_array().ok_or_else(|| {
                                Error::new("NETWORK_ERROR", 6, "TMDB did not return a result list.")
                            })?;
                            *entry.insert(rank_title(title, *year, &item.media, results))
                        }
                    };
                    let Some(id) = choice else {
                        continue;
                    };
                    (id, true)
                }
            };
            let key = (item.media.clone(), tmdb_id, item.season);
            if !details.contains_key(&key) {
                let overview = tmdb
                    .get(
                        &format!("{}/{}", item.media, tmdb_id),
                        &[("language", &language)],
                    )?
                    .and_then(|data| Work::parse(tmdb_id, &item.media, data));
                let season = if overview.is_some()
                    && let Some(season) = item.season
                {
                    tmdb.get(
                        &format!("tv/{tmdb_id}/season/{season}"),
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
                if item.requires_unique_movie_id {
                    // 混合根中的数字 ID 可能同时指向电影与剧集。
                    let exists = match tv_ids.entry(tmdb_id) {
                        std::collections::btree_map::Entry::Occupied(entry) => *entry.get(),
                        std::collections::btree_map::Entry::Vacant(entry) => *entry.insert(
                            tmdb.get(&format!("tv/{tmdb_id}"), &[("language", &language)])?
                                .is_some(),
                        ),
                    };
                    if exists {
                        continue;
                    }
                }
                eligible.push((item, key, needs_review));
            }
        }
        if eligible.is_empty() {
            return Ok(Response {
                revision: crate::store::revision(&db)?,
                ..Response::item(json!({
                    "rootId":id,"matched":0,"pending":pending_count,"reviewRequired":0,"state":"awaiting_review",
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
        let mut review_required = 0;
        for (item, key, needs_review) in &eligible {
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
            let work_id = work.save(&tx, &identity, &language, now)?;
            if let (Some(number), Some(data)) = (item.season, season) {
                save_season(&tx, work_id, number, data, &language, now)?;
            }
            let count = tx.execute(
                "UPDATE resources SET work_id=?,binding_origin=?,binding_version=binding_version+1,
                 season_number=?,episode_number=?,episode_mapping_origin=?,review_required=?
             WHERE id=? AND root_id=? AND work_id IS NULL",
                params![
                    work_id,
                    if *needs_review { "search" } else { "explicit" },
                    item.season,
                    item.episode,
                    if item.season.is_some() {
                        "filename"
                    } else {
                        "unset"
                    },
                    needs_review,
                    item.resource,
                    id
                ],
            )?;
            matched += count;
            if *needs_review {
                review_required += count;
            }
        }
        let pending: i64 = tx.query_row(
            "SELECT count(*) FROM resources WHERE root_id=? AND work_id IS NULL AND availability='present'",
            [id],
            |row| row.get(0),
        )?;
        let data = json!({"jobId":request,"rootId":id,"matched":matched,"pending":pending,
            "reviewRequired":review_required,"state":"completed"});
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
    let lower = path.to_ascii_lowercase();
    let mut numbers = lower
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
    let id = numbers.next();
    if numbers.any(|candidate| Some(candidate) != id) {
        return None;
    }
    let name = lower.rsplit('/').next()?;
    let episode = name.match_indices('s').find_map(|(index, _)| {
        let rest = &name[index + 1..];
        let season_end = rest.bytes().take_while(u8::is_ascii_digit).count();
        let season = rest[..season_end].parse::<i64>().ok()?;
        let remainder = rest[season_end..].strip_prefix('e')?;
        let episode_end = remainder.bytes().take_while(u8::is_ascii_digit).count();
        let suffix = &remainder[episode_end..];
        if suffix.starts_with('e')
            || suffix
                .strip_prefix('-')
                .is_some_and(|tail| tail.as_bytes().first().is_some_and(u8::is_ascii_digit))
        {
            return None;
        }
        let episode = remainder[..episode_end].parse::<i64>().ok()?;
        (episode > 0).then_some((index, season, episode))
    });
    let requires_unique_movie_id = category == "mixed" && episode.is_none() && id.is_some();
    let (hint, title_year) = if let Some(id) = id {
        (MatchHint::Explicit(id), None)
    } else {
        // 有季集号或括号年份的文件名才具有足够的查询证据。
        let (parent, name) = path.rsplit_once('/').unwrap_or(("", path));
        let stem = name.rsplit_once('.')?.0;
        let query = episode
            .map_or(stem, |(index, _, _)| &name[..index])
            .trim_end_matches([' ', '.', '_', '-']);
        let query = match episode {
            Some((_, season, _)) if query.is_empty() => tv_folder_title(parent, season)?,
            _ => query,
        };
        let (title, year) = query
            .strip_suffix(')')
            .and_then(|text| text.rsplit_once('('))
            .and_then(|(title, year)| {
                (year.len() == 4)
                    .then(|| year.parse::<i32>().ok())
                    .flatten()
                    .filter(|year| (1870..=2100).contains(year))
                    .map(|year| (title, Some(year)))
            })
            .unwrap_or((query, None));
        if (episode.is_none() && year.is_none())
            || lower.contains("tmdb-")
            || lower.contains("tmdbid-")
        {
            return None;
        }
        let title = title.replace(['.', '_'], " ").trim().to_owned();
        if !(3..=256).contains(&title.chars().filter(|c| c.is_alphanumeric()).count()) {
            return None;
        }
        (MatchHint::Title { title, year }, year)
    };
    let media = match (category, episode) {
        ("movie", None) => "movie",
        ("mixed", None) if title_year.is_some() || requires_unique_movie_id => "movie",
        ("tv" | "mixed", Some(_)) => "tv",
        _ => return None,
    };
    let (season, episode) = episode
        .map(|(_, season, episode)| (season, episode))
        .unzip();
    Some(Candidate {
        resource,
        hint,
        media: media.to_owned(),
        season,
        episode,
        requires_unique_movie_id,
    })
}

fn tv_folder_title(parent: &str, season: i64) -> Option<&str> {
    let mut folders = parent.rsplit('/');
    let mut folder = folders.next()?.trim();
    let canonical = folder.to_ascii_lowercase();
    if let Some(number) = canonical
        .strip_prefix("season ")
        .or_else(|| canonical.strip_prefix("season."))
        .or_else(|| canonical.strip_prefix('s'))
        .and_then(|number| number.trim().parse::<i64>().ok())
    {
        if number != season {
            return None;
        }
        folder = folders.next()?.trim();
    }
    (![
        "",
        "tv",
        "shows",
        "season",
        "specials",
        "extras",
        "电视剧",
        "剧集",
        "特典",
    ]
    .iter()
    .any(|generic| folder.eq_ignore_ascii_case(generic)))
    .then_some(folder)
}

fn rank_title(title: &str, year: Option<i32>, media: &str, results: &[Value]) -> Option<i64> {
    let title_field = if media == "movie" { "title" } else { "name" };
    let original_field = if media == "movie" {
        "original_title"
    } else {
        "original_name"
    };
    let query = title_key(title);
    let mut ranks = BTreeMap::<i64, f64>::new();
    for result in results {
        let Some(id) = result["id"].as_i64().filter(|id| *id > 0) else {
            continue;
        };
        if media == "movie"
            && let Some(year) = year
            && result["release_date"]
                .as_str()
                .and_then(|date| date.get(..4))
                .and_then(|date| date.parse().ok())
                != Some(year)
        {
            continue;
        }
        let score = [title_field, original_field]
            .into_iter()
            .filter_map(|field| result[field].as_str())
            .map(|candidate| title_similarity(&query, &title_key(candidate)))
            .fold(0.0_f64, f64::max);
        ranks
            .entry(id)
            .and_modify(|current| *current = current.max(score))
            .or_insert(score);
    }
    let mut ranks: Vec<_> = ranks.into_iter().collect();
    ranks.sort_by(|a, b| b.1.total_cmp(&a.1));
    let &(best, score) = ranks.first()?;
    let next = ranks.get(1).map_or(0.0, |entry| entry.1);
    (score >= 0.85 && score - next >= 0.08).then_some(best)
}

fn title_key(title: &str) -> Vec<char> {
    title
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .take(257)
        .collect()
}

fn title_similarity(query: &[char], candidate: &[char]) -> f64 {
    if query == candidate {
        return 1.0;
    }
    let len = query.len().max(candidate.len());
    if query.len().min(candidate.len()) < 5
        || len > 256
        || !query
            .iter()
            .filter(|c| c.is_ascii_digit())
            .eq(candidate.iter().filter(|c| c.is_ascii_digit()))
    {
        return 0.0;
    }
    // 相邻字符颠倒按一次编辑计，与桌面匹配的基础距离一致。
    let mut older = vec![0; candidate.len() + 1];
    let mut previous: Vec<_> = (0..=candidate.len()).collect();
    let mut current = vec![0; candidate.len() + 1];
    for (i, first) in query.iter().enumerate() {
        current[0] = i + 1;
        for (j, second) in candidate.iter().enumerate() {
            current[j + 1] = (previous[j + 1] + 1)
                .min(current[j] + 1)
                .min(previous[j] + usize::from(first != second));
            if i > 0 && j > 0 && query[i - 1] == *second && candidate[j - 1] == *first {
                current[j + 1] = current[j + 1].min(older[j - 1] + 1);
            }
        }
        std::mem::swap(&mut older, &mut previous);
        std::mem::swap(&mut previous, &mut current);
    }
    1.0 - previous[candidate.len()] as f64 / len as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prepared_tv_seasons_survive_untagged_plan_deserialization() {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Stored {
            Imported { work: FetchedWork },
        }

        let work = FetchedWork {
            work: Work::parse(1399, "tv", json!({"id":1399,"name":"Game of Thrones"})).unwrap(),
            language: "en".to_owned(),
            seasons: BTreeMap::from([(1, json!({"episodes":[{"episode_number":1}]}))]),
        };
        let raw = json!({"work":work}).to_string();
        let Stored::Imported { work } = serde_json::from_str(&raw).unwrap();
        assert_eq!(work.seasons[&1]["episodes"][0]["episode_number"], 1);
    }

    #[test]
    fn inferred_matches_need_filename_evidence_and_a_clear_candidate() {
        let movie = candidate_for(1, "Movies/Interstllar (2014).mkv", "mixed").unwrap();
        let MatchHint::Title { title, year } = movie.hint else {
            panic!("Expected a title hint")
        };
        let known = json!({"id":157336,"title":"Interstellar","release_date":"2014-11-05"});
        let remake = json!({"id":2,"title":"Interstllar","release_date":"2024-11-05"});
        assert_eq!(
            rank_title(&title, year, &movie.media, &[known.clone(), remake]),
            Some(157336)
        );
        let ambiguous = json!({"id":3,"title":"Interstellar","release_date":"2014-03-01"});
        assert_eq!(
            rank_title(&title, year, &movie.media, &[known, ambiguous]),
            None
        );
        assert_eq!(
            title_similarity(&title_key("Long Tale 2"), &title_key("Long Tale 3")),
            0.0
        );

        let show = candidate_for(2, "剧集/星空物語.S01E04.mkv", "mixed").unwrap();
        assert_eq!(
            (show.media.as_str(), show.season, show.episode),
            ("tv", Some(1), Some(4))
        );
        assert!(candidate_for(3, "未确认的影片.mkv", "movie").is_none());
        assert!(candidate_for(4, "Long Tale S01E04-05.mkv", "tv").is_none());
        assert!(matches!(
            candidate_for(5, "[tmdb-123]/S01E04.mkv", "tv")
                .unwrap()
                .hint,
            MatchHint::Explicit(123)
        ));
        let explicit = candidate_for(6, "Inception [tmdb-272].mp4", "mixed").unwrap();
        assert!(matches!(explicit.hint, MatchHint::Explicit(272)));
        assert_eq!(explicit.media, "movie");
        assert!(explicit.requires_unique_movie_id);
        let movie_root = candidate_for(6, "Inception [tmdb-272].mp4", "movie").unwrap();
        assert!(!movie_root.requires_unique_movie_id);
        let folder_show =
            candidate_for(7, "TV/Breaking Bad/Season 01/S01E01.mkv", "mixed").unwrap();
        assert!(matches!(
            folder_show.hint,
            MatchHint::Title { title, year: None } if title == "Breaking Bad"
        ));
        assert_eq!(
            (folder_show.season, folder_show.episode),
            (Some(1), Some(1))
        );
        assert!(candidate_for(8, "Breaking Bad/Season 02/S01E01.mkv", "tv").is_none());
        assert!(candidate_for(9, "Season 01/S01E01.mkv", "tv").is_none());
    }
}

#[derive(Serialize, Deserialize)]
pub struct FetchedWork {
    work: Work,
    language: String,
    #[serde(deserialize_with = "deserialize_seasons")]
    seasons: BTreeMap<i64, Value>,
}

fn deserialize_seasons<'de, D>(
    deserializer: D,
) -> std::result::Result<BTreeMap<i64, Value>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    // JSON 对象的季号键在无标签计划变体中以字符串传入。
    BTreeMap::<String, Value>::deserialize(deserializer)?
        .into_iter()
        .map(|(number, details)| {
            let number = number.parse().map_err(serde::de::Error::custom)?;
            Ok((number, details))
        })
        .collect()
}

impl FetchedWork {
    pub fn parse_identity(identity: &str) -> Result<(&str, i64)> {
        let (kind, id) = identity
            .strip_prefix("tmdb:")
            .and_then(|value| value.split_once(':'))
            .filter(|(kind, _)| matches!(*kind, "movie" | "tv"))
            .and_then(|(kind, value)| Some((kind, value.parse::<i64>().ok()?)))
            .filter(|(kind, id)| *id > 0 && format!("tmdb:{kind}:{id}") == identity)
            .ok_or_else(|| {
                Error::invalid(
                    "targetWorkIdentity",
                    "Use a canonical TMDB movie or TV identity.",
                )
            })?;
        Ok((kind, id))
    }

    pub fn lookup(
        db: &rusqlite::Connection,
        timeout: Duration,
        kind: &str,
        id: i64,
    ) -> Result<Self> {
        let language = db.query_row(
            "SELECT metadata_language FROM catalog_settings WHERE id=1",
            [],
            |row| row.get::<_, String>(0),
        )?;
        let work = Tmdb::new(timeout)?
            .get(&format!("{kind}/{id}"), &[("language", &language)])?
            .ok_or_else(|| Error::not_found("The selected TMDB work does not exist."))?;
        let work = Work::parse(id, kind, work)
            .ok_or_else(|| Error::new("NETWORK_ERROR", 6, "TMDB returned invalid work details."))?;
        Ok(Self {
            work,
            language,
            seasons: BTreeMap::new(),
        })
    }

    pub fn fetch_episode(&mut self, timeout: Duration, season: i64, episode: i64) -> Result<()> {
        if let std::collections::btree_map::Entry::Vacant(entry) = self.seasons.entry(season) {
            let data = Tmdb::new(timeout)?
                .get(
                    &format!("tv/{}/season/{season}", self.work.id),
                    &[("language", &self.language)],
                )?
                .ok_or_else(|| Error::not_found("The selected TMDB season does not exist."))?;
            entry.insert(data);
        }
        let episodes = self.seasons[&season]["episodes"]
            .as_array()
            .ok_or_else(|| {
                Error::new("NETWORK_ERROR", 6, "TMDB returned invalid season details.")
            })?;
        if !episodes
            .iter()
            .any(|entry| entry["episode_number"].as_i64() == Some(episode))
        {
            return Err(Error::not_found(
                "The selected TMDB episode does not exist.",
            ));
        }
        Ok(())
    }

    pub fn titles(&self) -> [&str; 2] {
        [&self.work.title, &self.work.original]
    }

    pub fn summary(&self, identity: &str) -> Value {
        json!({"identity":identity,"title":self.work.title,"originalTitle":self.work.original,
            "year":self.work.year,"language":self.language,"seasons":self.seasons.keys().collect::<Vec<_>>()})
    }

    pub fn save(&self, db: &rusqlite::Connection, identity: &str, now: i64) -> Result<i64> {
        let id = self.work.save(db, identity, &self.language, now)?;
        for (&number, data) in &self.seasons {
            save_season(db, id, number, data, &self.language, now)?;
        }
        Ok(id)
    }
}

fn save_season(
    db: &rusqlite::Connection,
    work_id: i64,
    number: i64,
    data: &Value,
    language: &str,
    now: i64,
) -> Result<()> {
    db.execute(
        "INSERT INTO season_metadata (work_id,season_number,metadata_json,metadata_language,metadata_fetched_at)
         VALUES (?,?,?,?,?) ON CONFLICT(work_id,season_number) DO NOTHING",
        params![work_id, number, data.to_string(), language, now],
    )?;
    Ok(())
}

#[derive(Serialize, Deserialize)]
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
    fn save(
        &self,
        db: &rusqlite::Connection,
        identity: &str,
        language: &str,
        now: i64,
    ) -> Result<i64> {
        db.execute(
            "INSERT INTO works (media_type,tmdb_id,identity_key,title,original_title,overview,year,
              poster_path,backdrop_path,metadata_json,metadata_language,metadata_fetched_at)
             VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(identity_key) DO NOTHING",
            params![
                self.media,
                self.id,
                identity,
                self.title,
                self.original,
                self.overview,
                self.year,
                self.poster,
                self.backdrop,
                self.content.to_string(),
                language,
                now
            ],
        )?;
        Ok(db.query_row(
            "SELECT id FROM works WHERE identity_key=?",
            [identity],
            |row| row.get(0),
        )?)
    }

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
