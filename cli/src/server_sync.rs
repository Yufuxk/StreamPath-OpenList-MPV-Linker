use std::{
    collections::{HashMap, HashSet},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use base64::{Engine, engine::general_purpose::URL_SAFE};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    media_server::Account,
    media_sources,
    protocol::{Error, Response, Result},
    source,
    store::{Root, revision},
};

struct Listing {
    works: Vec<Value>,
    seasons: Vec<Value>,
    episodes: Vec<Value>,
    libraries: Vec<(String, String, Vec<Value>)>,
    collections: Vec<(Value, Vec<Value>)>,
    playlists: Vec<(Value, Vec<Value>)>,
}

fn item_id(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|id| {
            !id.is_empty()
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
        .ok_or_else(|| Error::integrity("The server returned an invalid item identity."))
}

fn item_name(value: &Value) -> Result<&str> {
    value["Name"]
        .as_str()
        .ok_or_else(|| Error::integrity("The server item has no name."))
}

fn unique_ids(items: &[Value]) -> Result<HashSet<String>> {
    let mut ids = HashSet::with_capacity(items.len());
    for item in items {
        if !ids.insert(item_id(&item["Id"])?.to_owned()) {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The server listing contains repeated items.",
            ));
        }
    }
    Ok(ids)
}

impl Listing {
    fn pull(account: &Account, deadline: Instant) -> Result<Self> {
        let mut works = account.items("Movie,Series", None, true, deadline)?;
        let seasons = account.items("Season", None, true, deadline)?;
        let episodes = account.items("Episode", None, true, deadline)?;
        let mut known = unique_ids(&works)?;
        unique_ids(&seasons)?;
        unique_ids(&episodes)?;
        for episode in &episodes {
            let series = item_id(&episode["SeriesId"])?;
            if known.insert(series.to_owned()) {
                let work = account.item(series, deadline)?;
                if work["Id"] != series || work["Type"] != "Series" {
                    return Err(Error::integrity("The episode's parent series is invalid."));
                }
                works.push(work);
            }
        }
        let mut libraries = Vec::new();
        let mut view_ids = HashSet::new();
        for view in account.view_list(Some(deadline))? {
            if matches!(
                view.collection_type.as_deref(),
                None | Some("" | "movies" | "tvshows" | "mixed" | "homevideos")
            ) {
                let id = item_id(&json!(view.id))?.to_owned();
                if !view_ids.insert(id.clone()) {
                    return Err(Error::integrity(
                        "The server returned duplicate library IDs.",
                    ));
                }
                let members = account.items("Movie,Episode", Some(&id), true, deadline)?;
                unique_ids(&members)?;
                libraries.push((id, view.name, members));
            }
        }
        let sets = account.items("BoxSet", None, true, deadline)?;
        unique_ids(&sets)?;
        let mut collections = Vec::new();
        for set in sets {
            let members = account.items(
                "Movie,Series,Episode",
                Some(item_id(&set["Id"])?),
                false,
                deadline,
            )?;
            collections.push((set, members));
        }
        let lists = account.items("Playlist", None, true, deadline)?;
        unique_ids(&lists)?;
        let mut playlists = Vec::new();
        for list in lists {
            if list["MediaType"] == "Video" {
                let members = account.playlist_members(item_id(&list["Id"])?, deadline)?;
                playlists.push((list, members));
            }
        }
        Ok(Self {
            works,
            seasons,
            episodes,
            libraries,
            collections,
            playlists,
        })
    }
}

fn verify_account(db: &Connection, source_id: &str, account: &str) -> Result<()> {
    let stored: Option<String> = db
        .query_row(
            "SELECT json_extract(value_json,'$') FROM catalog_preferences WHERE key=?",
            [format!("server_identity:{source_id}")],
            |row| row.get(0),
        )
        .optional()?;
    if stored.is_some_and(|stored| stored != account) {
        return Err(Error::new(
            "CONFLICT",
            4,
            "Use a separate source for the new media server account.",
        ));
    }
    Ok(())
}

pub fn sync(root: &Root, timeout: Duration, id: &str, request: &str) -> Result<Response> {
    let deadline = Instant::now() + timeout;
    let digest = format!("{:x}", Sha256::digest(format!("source.sync:{id}")));
    let (head, config, secret) = {
        let (_lock, db) = root.writable_catalog(timeout)?;
        if let Some(receipt) = source::direct_replay(&db, request, &digest)? {
            return Ok(receipt);
        }
        let config = source::find_configured(root, &root.read_config()?, id)?;
        if !config["kind"]
            .as_str()
            .is_some_and(media_sources::server_kind)
        {
            return Err(Error::new(
                "UNSUPPORTED",
                2,
                "Select a Jellyfin or Emby source.",
            ));
        }
        if config["enabled"] == false {
            return Err(Error::new(
                "SOURCE_DISABLED",
                4,
                "The media server source is disabled.",
            ));
        }
        (revision(&db)?, config, media_sources::secret(id)?)
    };
    let account = Account::from_secret(&config, &secret, timeout)?;
    let server = account.verified_server(deadline)?;
    let identity = account
        .identity()
        .expect("Verified accounts include a server ID");
    verify_account(&root.catalog(timeout)?, id, &identity)?;
    let listing = Listing::pull(&account, deadline)?;
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(Error::new(
            "TIMEOUT",
            5,
            "The media server sync exceeded its time budget.",
        ));
    }
    let (_lock, mut db) = root.writable_catalog(remaining)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some(receipt) = source::direct_replay(&tx, request, &digest)? {
        return Ok(receipt);
    }
    if revision(&tx)? != head
        || source::find_configured(root, &root.read_config()?, id)? != config
        || media_sources::secret(id)? != secret
    {
        return Err(Error::new(
            "CONFLICT",
            4,
            "The source or catalog changed while fetching the server snapshot.",
        ));
    }
    verify_account(&tx, id, &identity)?;
    let now = i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| Error::integrity("The system clock is invalid."))?
            .as_millis(),
    )
    .map_err(|_| Error::integrity("The system clock is invalid."))?;
    let publisher = Publisher {
        db: &tx,
        source: id,
        kind: config["kind"].as_str().unwrap(),
        name: config["name"].as_str().unwrap(),
        server,
        now,
    };
    let result = publisher.publish(listing, &identity, config["includeInMainLibrary"] == true)?;
    if Instant::now() >= deadline {
        return Err(Error::new(
            "TIMEOUT",
            5,
            "The media server sync exceeded its time budget.",
        ));
    }
    let receipt = source::direct_commit(
        &tx,
        request,
        &digest,
        "source.sync",
        Value::Null,
        &result,
        &result,
    )?;
    tx.commit()?;
    Ok(receipt)
}

struct Publisher<'a> {
    db: &'a Connection,
    source: &'a str,
    kind: &'a str,
    name: &'a str,
    server: &'a str,
    now: i64,
}

impl Publisher<'_> {
    fn root(&self, path: &str, label: &str, kind: &str) -> Result<(i64, i64)> {
        Ok(self.db.query_row(
            "INSERT INTO catalog_roots(source_id,source_kind,root_path,root_path_key,display_name,
                media_type,created_at,scan_generation,scan_status,last_success_at)
             VALUES (?1,?2,?3,?3,?4,?5,?6,1,'completed',?6)
             ON CONFLICT(source_id,root_path_key) DO UPDATE SET display_name=excluded.display_name,
               scan_generation=scan_generation+1,scan_status='completed',last_success_at=excluded.last_success_at,last_error=NULL
             RETURNING id,scan_generation",
            params![self.source,self.kind,path,label,kind,self.now],
            |row|Ok((row.get(0)?,row.get(1)?)),
        )?)
    }

    fn publish(&self, listing: Listing, account: &str, main: bool) -> Result<Value> {
        let movies = self.root("movies", self.name, "movie")?;
        let series = self.root("series", self.name, "tv")?;
        let language: String = self.db.query_row(
            "SELECT metadata_language FROM catalog_settings WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        let mut works = HashMap::new();
        for item in &listing.works {
            let id = item_id(&item["Id"])?;
            let (kind, dir) = match item["Type"].as_str() {
                Some("Movie") => ("movie", "movies"),
                Some("Series") => ("tv", "series"),
                _ => {
                    return Err(Error::integrity(
                        "The server returned an unexpected work type.",
                    ));
                }
            };
            let work = self.work(item, id, kind, &language)?;
            works.insert(id, work);
            if kind == "movie" {
                self.resources(movies, dir, item, work, None)?;
            }
        }
        let mut season_query = self.db.prepare(
            "SELECT work_id,season_number,data_json FROM server_season_metadata WHERE source_id=?",
        )?;
        let mut previous = season_query
            .query_map([self.source], |row| {
                Ok((
                    (row.get::<_, i64>(0)?, row.get::<_, i64>(1)?),
                    row.get::<_, String>(2)?,
                ))
            })?
            .map(|row| {
                let (key, raw) = row?;
                Ok((key, parse_metadata(&raw)?))
            })
            .collect::<Result<HashMap<_, _>>>()?;
        let mut seasons = HashMap::<(i64, i64), Value>::new();
        for item in &listing.seasons {
            let parent = item["SeriesId"]
                .as_str()
                .or_else(|| item["ParentId"].as_str());
            if let Some((&work, number)) = parent
                .and_then(|parent| works.get(parent))
                .zip(item["IndexNumber"].as_i64().filter(|number| *number >= 0))
            {
                seasons.insert(
                    (work, number),
                    json!({
                        "season_number":number,"name":item_name(item)?,
                        "overview":item["Overview"].as_str().unwrap_or_default(),
                        "poster_path":self.image(item,"Primary"),"episodes":[]
                    }),
                );
            }
        }
        for item in &listing.episodes {
            let parent = item_id(&item["SeriesId"])?;
            let number = episode_number(item);
            let work = works[parent];
            self.resources(series, "series", item, work, number)?;
            if let Some((season, episode)) = number {
                let data = seasons
                    .entry((work, season))
                    .or_insert_with(|| json!({"season_number":season,"episodes":[]}));
                let episodes = data["episodes"]
                    .as_array_mut()
                    .expect("Season data includes episodes");
                episodes.retain(|value| value["episode_number"] != episode);
                episodes.push(json!({
                    "id":item["Id"],"name":item_name(item)?,"overview":item["Overview"].as_str().unwrap_or_default(),
                    "season_number":season,"episode_number":episode,"runtime":runtime(item),
                    "still_path":self.image(item,"Primary").or_else(||self.image(item,"Thumb")),
                }));
            }
        }
        for ((work, season), mut data) in seasons {
            if let Some(old) = previous.remove(&(work, season)) {
                if let (Some(episodes), Some(old_episodes)) =
                    (data["episodes"].as_array_mut(), old["episodes"].as_array())
                {
                    for old_episode in old_episodes {
                        if let Some(episode) = episodes
                            .iter_mut()
                            .find(|ep| ep["episode_number"] == old_episode["episode_number"])
                        {
                            preserve_season_edit(episode, old_episode, true);
                        } else if old_episode["_manual"]["patch"].is_object() {
                            episodes.push(old_episode.clone());
                        }
                    }
                }
                preserve_season_edit(&mut data, &old, false);
            }
            self.db.execute(
                "INSERT INTO server_season_metadata VALUES(?,?,?,?)
                 ON CONFLICT(source_id,work_id,season_number) DO UPDATE SET data_json=excluded.data_json",
                params![self.source, work, season, data.to_string()],
            )?;
        }
        for ((work, season), old) in previous {
            if !old["_manual"]["patch"].is_object()
                && !old["episodes"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|ep| ep["_manual"]["patch"].is_object())
            {
                self.db.execute("DELETE FROM server_season_metadata WHERE source_id=? AND work_id=? AND season_number=?",
                    params![self.source,work,season])?;
            }
        }
        for (root, generation) in [movies, series] {
            self.db.execute(
                "UPDATE resources SET availability='missing' WHERE root_id=? AND last_seen_generation<>? AND availability='present'",
                params![root,generation],
            )?;
        }
        self.libraries(&listing.libraries)?;
        self.collections(&listing.collections, &works)?;
        self.playlists(&listing.playlists, account)?;
        for (key, value) in [
            ("server_identity", json!(account)),
            ("server_enabled", json!(true)),
            ("server_main", json!(main)),
        ] {
            self.db.execute(
                "INSERT INTO catalog_preferences(key,value_json) VALUES(?,?)
                 ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json",
                params![format!("{key}:{}", self.source), value.to_string()],
            )?;
        }
        Ok(
            json!({"sourceId":self.source,"workCount":works.len(),"episodeCount":listing.episodes.len(),
            "libraryCount":listing.libraries.len(),"collectionCount":listing.collections.len(),"playlistCount":listing.playlists.len()}),
        )
    }

    fn image(&self, item: &Value, kind: &str) -> Option<String> {
        let tag = if kind == "Backdrop" {
            &item["BackdropImageTags"][0]
        } else {
            &item["ImageTags"][kind]
        };
        let id = item["Id"].as_str()?;
        if !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        {
            return None;
        }
        Some(format!(
            "sp-image:{}",
            URL_SAFE.encode(
                json!({
                    "origin":"server","source":self.source,"path":id,
                    "type":kind,"tag":tag.as_str()?,"index":(kind=="Backdrop").then_some("0"),
                })
                .to_string()
            )
        ))
    }

    fn work(&self, item: &Value, id: &str, kind: &str, language: &str) -> Result<i64> {
        let identity = format!("server:{}:{id}", self.server);
        let title = item_name(item)?;
        let tmdb = item["ProviderIds"]["Tmdb"]
            .as_i64()
            .or_else(|| item["ProviderIds"]["Tmdb"].as_str()?.parse::<i64>().ok())
            .filter(|id| *id > 0);
        let poster = self.image(item, "Primary");
        let backdrop = self.image(item, "Backdrop");
        let logo = self.image(item, "Logo");
        let cast = item["People"].as_array().into_iter().flatten().map(|person|
            json!({"id":person["Id"],"name":person["Name"],"character":person["Role"],"job":person["Type"],
            "identity":person["Id"].as_str().map(|id|format!("server:{}:{id}", self.server))}));
        let (actors, crew): (Vec<_>, Vec<_>) = cast.partition(|person| person["job"] == "Actor");
        let mut metadata = json!({
            "server_item_id":id,"server_source_id":self.source,"logo_path":logo,
            "poster_candidates":poster.iter().map(|path| json!({"path":path})).collect::<Vec<_>>(),
            "backdrop_candidates":backdrop.iter().map(|path| json!({"path":path})).collect::<Vec<_>>(),
            "logo_candidates":logo.iter().map(|path| json!({"path":path})).collect::<Vec<_>>(),
            "certification":item["OfficialRating"],"vote_average":item["CommunityRating"],
            "release_date":item["PremiereDate"].as_str().map(|value|value.split('T').next().unwrap_or(value)),
            "server_date_created":item["DateCreated"],"runtime":runtime(item),
            "genres":item["Genres"].as_array().into_iter().flatten().map(|genre|json!({"name":genre})).collect::<Vec<_>>(),
            "production_countries":item["ProductionLocations"].as_array().into_iter().flatten().map(|country|json!({"name":country})).collect::<Vec<_>>(),
            "origin_country":item["ProductionLocations"].as_array().cloned().unwrap_or_default(),
            "credits":{"cast":actors,"crew":crew},
        });
        if title.trim().is_empty() {
            return Err(Error::integrity("The server work has no title."));
        }
        if let Some(raw) = self.db.query_row(
            "SELECT json_extract(data_json,'$.metadata_json') FROM server_work_metadata WHERE source_id=? AND item_id=?",
            params![self.source,id], |row|row.get::<_,String>(0),
        ).optional()? {
            let previous = parse_metadata(&raw)?;
            for (field, key) in [("OfficialRating","certification"),("CommunityRating","vote_average"),
                ("Genres","genres"),("PremiereDate","release_date")]
            {
                if item.get(field).is_none() && let Some(value) = previous.get(key) {
                    metadata[key] = value.clone();
                }
            }
        }
        let fields = [
            "title",
            "original_title",
            "year",
            "overview",
            "poster_path",
            "backdrop_path",
        ];
        let data = json!({"identity_key":identity,"media_type":kind,"metadata_origin":"server","tmdb_id":tmdb,
            "title":title,"original_title":item["OriginalTitle"].as_str().unwrap_or(title),"year":item["ProductionYear"].as_i64(),
            "overview":item["Overview"].as_str().unwrap_or_default(),"poster_path":poster,"backdrop_path":backdrop,
            "metadata_json":metadata.to_string(),"metadata_language":language,"metadata_fetched_at":self.now});
        let previous = self
            .db
            .query_row(
                "SELECT id,metadata_json FROM works WHERE identity_key=?",
                [&identity],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)),
            )
            .optional()?;
        let work = if let Some((work, raw)) = previous {
            let previous = parse_metadata(&raw)?;
            if previous["server_source_id"] == self.source {
                let mut values = metadata;
                for field in fields {
                    values[field] = data[field].clone();
                }
                let mut effective = apply_manual(values, &previous);
                let db_values: Vec<_> = fields
                    .iter()
                    .map(|field| effective[*field].clone())
                    .collect();
                for field in fields {
                    effective
                        .as_object_mut()
                        .expect("Work metadata is an object")
                        .remove(field);
                }
                self.db.execute(
                    "UPDATE works SET title=?1,original_title=?2,year=?3,overview=?4,poster_path=?5,backdrop_path=?6,
                       metadata_json=?7,metadata_language=?8,metadata_fetched_at=?9 WHERE id=?10",
                    params![db_values[0].as_str(),db_values[1].as_str(),db_values[2].as_i64(),
                        db_values[3].as_str().unwrap_or_default(),db_values[4].as_str(),db_values[5].as_str(),
                        effective.to_string(),language,self.now,work],
                )?;
                self.people(work, &effective)?;
            }
            work
        } else {
            // 服务器身份独立于全局 TMDB 唯一键，来源投影保留 TMDB ID。
            let work = self.db.query_row(
                "INSERT INTO works(identity_key,media_type,metadata_origin,title,original_title,year,
                     overview,poster_path,backdrop_path,metadata_json,metadata_language,metadata_fetched_at)
                 VALUES(?,?,'server',?,?,?,?,?,?,?,?,?) RETURNING id",
                params![identity,kind,title,data["original_title"].as_str(),data["year"].as_i64(),
                    data["overview"].as_str(),poster,backdrop,metadata.to_string(),language,self.now],
                |row|row.get(0),
            )?;
            self.people(work, &metadata)?;
            work
        };
        self.db.execute(
            "INSERT INTO server_work_metadata VALUES(?,?,?,?) ON CONFLICT(source_id,item_id)
             DO UPDATE SET work_id=excluded.work_id,data_json=excluded.data_json",
            params![self.source, id, work, data.to_string()],
        )?;
        Ok(work)
    }

    fn people(&self, work: i64, metadata: &Value) -> Result<()> {
        self.db
            .execute("DELETE FROM work_people WHERE work_id=?", [work])?;
        for field in ["cast", "crew"] {
            for person in metadata["credits"][field].as_array().into_iter().flatten() {
                if let Some((name, id)) = person["name"].as_str().zip(
                    person["identity"].as_str().map(str::to_owned).or_else(|| {
                        (!person["id"].is_null()).then(|| format!("tmdb:{}", person["id"]))
                    }),
                ) {
                    self.db.execute(
                        "INSERT OR IGNORE INTO work_people VALUES(?,?,?)",
                        params![work, id, name],
                    )?;
                }
            }
        }
        Ok(())
    }

    fn resources(
        &self,
        (root, generation): (i64, i64),
        dir: &str,
        item: &Value,
        work: i64,
        number: Option<(i64, i64)>,
    ) -> Result<()> {
        let id = item_id(&item["Id"])?;
        let default = [json!({"Id":"","Container":item["Container"]})];
        let versions = item["MediaSources"]
            .as_array()
            .filter(|v| !v.is_empty())
            .map_or(default.as_slice(), Vec::as_slice);
        let mut version_ids = HashSet::new();
        for version in versions {
            let remote = if version["Id"] == "" {
                ""
            } else {
                item_id(&version["Id"])?
            };
            if !version_ids.insert(remote) {
                return Err(Error::integrity(
                    "The server returned a duplicate media version.",
                ));
            }
            let key = if remote.is_empty() { id } else { remote };
            let container = version["Container"].as_str().unwrap_or("mkv");
            if container.is_empty() || !container.bytes().all(|b| b.is_ascii_alphanumeric()) {
                return Err(Error::integrity(
                    "The server returned an invalid media container.",
                ));
            }
            let parent = format!("{dir}/{id}/{key}");
            let name = format!("{key}.{container}");
            let path = format!("{parent}/{name}");
            let (season, episode) = number.map_or((None, None), |(s, e)| (Some(s), Some(e)));
            let resource: i64 = self.db.query_row(
                "INSERT INTO resources(root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,
                    work_id,binding_origin,season_number,episode_number,episode_mapping_origin,created_at)
                 VALUES (?1,?2,?2,?3,?4,'video',?5,?6,'server',?7,?8,CASE WHEN ?7 IS NULL THEN 'unset' ELSE 'server' END,?9)
                 ON CONFLICT(root_id,path_key) DO UPDATE SET availability='present',last_seen_generation=excluded.last_seen_generation,
                    work_id=CASE WHEN binding_origin='manual' THEN work_id ELSE excluded.work_id END,
                    binding_origin=CASE WHEN binding_origin='manual' THEN binding_origin ELSE 'server' END,
                    season_number=CASE WHEN binding_origin='manual' OR (work_id=excluded.work_id AND episode_mapping_origin='manual')
                        THEN season_number ELSE excluded.season_number END,
                    episode_number=CASE WHEN binding_origin='manual' OR (work_id=excluded.work_id AND episode_mapping_origin='manual')
                        THEN episode_number ELSE excluded.episode_number END,
                    episode_mapping_origin=CASE WHEN binding_origin='manual' OR (work_id=excluded.work_id AND episode_mapping_origin='manual')
                        THEN episode_mapping_origin ELSE excluded.episode_mapping_origin END
                 RETURNING id", params![root,path,parent,name,generation,work,season,episode,self.now], |row|row.get(0),
            )?;
            let data = item["UserData"].as_object().map_or_else(
                || "{}".to_owned(),
                |data| {
                    json!(
                        [
                            "Played",
                            "IsFavorite",
                            "PlaybackPositionTicks",
                            "LastPlayedDate",
                            "PlayCount"
                        ]
                        .into_iter()
                        .filter_map(|key| data
                            .get(key)
                            .map(|value| (key.to_owned(), value.clone())))
                        .collect::<serde_json::Map<_, _>>()
                    )
                    .to_string()
                },
            );
            let streams = version["MediaStreams"].as_array().or_else(|| {
                (versions.len() == 1)
                    .then(|| item["MediaStreams"].as_array())
                    .flatten()
            });
            let subtitles: Vec<_> = streams.into_iter().flatten().filter_map(|stream| {
                let codec = stream["Codec"].as_str()?;
                if stream["Type"] != "Subtitle" || !matches!(codec,"srt"|"subrip"|"ass"|"ssa"|"vtt"|"webvtt") {
                    return None;
                }
                let language = stream["Language"].as_str()
                    .filter(|value|value.bytes().all(|b|b.is_ascii_alphanumeric() || b==b'-')).unwrap_or("und");
                let format = match codec {"subrip"=>"srt","webvtt"=>"vtt",other=>other};
                Some(json!({"index":stream["Index"].as_u64()?,"language":language,"format":format}))
            }).collect();
            self.db.execute(
                "INSERT INTO server_items(source_id,item_id,resource_id,media_source_id,user_data_json,subtitles_json)
                 VALUES(?,?,?,?,?,?) ON CONFLICT(source_id,item_id,media_source_id) DO UPDATE SET
                   resource_id=excluded.resource_id, subtitles_json=excluded.subtitles_json,
                   user_data_json=CASE WHEN excluded.user_data_json='{}' THEN user_data_json ELSE excluded.user_data_json END",
                params![self.source,id,resource,remote,data,json!(subtitles).to_string()],
            )?;
        }
        Ok(())
    }

    fn libraries(&self, libraries: &[(String, String, Vec<Value>)]) -> Result<()> {
        self.db.execute(
            "DELETE FROM server_library_members WHERE root_id IN (
            SELECT id FROM catalog_roots WHERE source_id=? AND root_path LIKE 'libraries/%')",
            [self.source],
        )?;
        self.db.execute("UPDATE catalog_roots SET scan_status='idle' WHERE source_id=? AND root_path LIKE 'libraries/%'", [self.source])?;
        for (id, name, members) in libraries {
            let (root, _) = self.root(
                &format!("libraries/{id}"),
                &format!("{} · {name}", self.name),
                "mixed",
            )?;
            for item in members {
                self.db.execute(
                    "INSERT OR IGNORE INTO server_library_members SELECT ?1,s.resource_id FROM server_items s
                     JOIN resources r ON r.id=s.resource_id WHERE s.source_id=?2 AND s.item_id=?3 AND r.availability='present'",
                    params![root,self.source,item_id(&item["Id"])?],
                )?;
            }
        }
        Ok(())
    }

    fn collections(
        &self,
        collections: &[(Value, Vec<Value>)],
        works: &HashMap<&str, i64>,
    ) -> Result<()> {
        let prefix = format!("server:{}:", self.source);
        let mut seen = HashSet::new();
        for (item, members) in collections {
            let id = format!("{prefix}{}", item_id(&item["Id"])?);
            self.db.execute(
                "INSERT INTO film_collections(id,name,poster_path) VALUES(?,?,?) ON CONFLICT(id)
                 DO UPDATE SET name=excluded.name,poster_path=excluded.poster_path",
                params![id, item_name(item)?, self.image(item, "Primary")],
            )?;
            self.db.execute(
                "DELETE FROM collection_members WHERE collection_id=?",
                [&id],
            )?;
            for member in members {
                let field = if member["Type"] == "Episode" {
                    "SeriesId"
                } else {
                    "Id"
                };
                if let Some(work) = works.get(item_id(&member[field])?) {
                    self.db.execute(
                        "INSERT OR IGNORE INTO collection_members VALUES(?,?)",
                        params![id, work],
                    )?;
                }
            }
            seen.insert(id);
        }
        let mut query = self
            .db
            .prepare("SELECT id FROM film_collections WHERE substr(id,1,length(?1))=?1")?;
        for id in query
            .query_map([&prefix], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
        {
            if !seen.contains(&id) {
                self.db
                    .execute("DELETE FROM film_collections WHERE id=?", [&id])?;
            }
        }
        Ok(())
    }

    fn playlists(&self, playlists: &[(Value, Vec<Value>)], account: &str) -> Result<()> {
        let mut seen = HashSet::new();
        for (list, members) in playlists {
            let remote = item_id(&list["Id"])?;
            let id = format!("server:{account}:{}:{remote}", self.source);
            self.db.execute(
                "INSERT INTO film_playlists(id,name,source_id,source_kind,source_name,kind,server_identity,remote_id,created_at)
                 VALUES(?,?,?,?,?,'server',?,?,?) ON CONFLICT(id)
                 DO UPDATE SET name=excluded.name,source_name=excluded.source_name,error=NULL",
                params![id,item_name(list)?,self.source,self.kind,self.name,account,remote,self.now],
            )?;
            self.db
                .execute("DELETE FROM film_playlist_items WHERE playlist_id=?", [&id])?;
            let mut occurrences = HashMap::new();
            for (position, member) in members.iter().enumerate() {
                let item = item_id(&member["Id"])?;
                let occurrence = occurrences.entry(item).or_insert(0);
                let resource = self.db.query_row(
                    "SELECT r.work_id,r.season_number,r.episode_number FROM server_items s JOIN resources r ON r.id=s.resource_id
                     WHERE s.source_id=? AND s.item_id=? AND r.availability='present' ORDER BY r.relative_path LIMIT 1",
                    params![self.source,item], |row|Ok((row.get::<_,Option<i64>>(0)?,row.get::<_,Option<i64>>(1)?,row.get::<_,Option<i64>>(2)?)),
                ).optional()?;
                let (work, season, episode) = resource.unwrap_or_else(|| {
                    episode_number(member)
                        .map_or((None, None, None), |(s, e)| (None, Some(s), Some(e)))
                });
                let mut query = self.db.prepare("SELECT r.relative_path,r.name FROM server_items s JOIN resources r ON r.id=s.resource_id
                    WHERE s.source_id=? AND s.item_id=? AND r.availability='present' ORDER BY r.relative_path")?;
                let mut versions = query
                    .query_map(params![self.source, item], |row| {
                        Ok(json!({"path":row.get::<_,String>(0)?,"name":row.get::<_,String>(1)?}))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                let name = member["Name"].as_str().unwrap_or(item);
                if versions.is_empty() {
                    versions.push(json!({"path":format!("missing/{item}"),"name":name}));
                }
                let display = json!({"title":member["SeriesName"].as_str().unwrap_or(name),
                    "episodeTitle":(member["Type"]=="Episode").then_some(name),
                    "year":member["ProductionYear"].as_i64(),"artwork":self.image(member,"Primary"),
                    "episodeArtwork":member["Type"]=="Episode"});
                self.db.execute(
                     "INSERT INTO film_playlist_items(id,playlist_id,target_key,server_item_id,work_id,season_number,
                         episode_number,position,versions_json,display_json) VALUES(?,?,?,?,?,?,?,?,?,?)",
                     params![format!("{id}:{item}:{occurrence}"),id,format!("server:{item}:{occurrence}"),
                         item,work,season,episode,position as i64,json!(versions).to_string(),display.to_string()],
                )?;
                *occurrence += 1;
            }
            seen.insert(id);
        }
        let mut query = self
            .db
            .prepare("SELECT id FROM film_playlists WHERE source_id=? AND kind='server'")?;
        for id in query
            .query_map([self.source], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
        {
            if !seen.contains(&id) {
                self.db
                    .execute("DELETE FROM film_playlists WHERE id=?", [&id])?;
            }
        }
        Ok(())
    }
}

fn parse_metadata(raw: &str) -> Result<Value> {
    serde_json::from_str(raw)
        .map_err(|_| Error::integrity("Existing media server metadata is invalid."))
}

fn apply_manual(mut values: Value, old: &Value) -> Value {
    if let Some(patch) = old["_manual"]["patch"]
        .as_object()
        .filter(|patch| !patch.is_empty())
    {
        let source = values.clone();
        values
            .as_object_mut()
            .expect("Metadata is an object")
            .extend(patch.clone());
        values["_manual"] = json!({"source":source,"patch":patch});
    }
    values
}

fn preserve_season_edit(value: &mut Value, old: &Value, episode: bool) {
    if old["_manual"]["patch"].is_object() {
        value["title"] = value["name"].clone();
        value["release_date"] = value["air_date"].clone();
        if episode {
            value["poster_path"] = value["still_path"].clone();
        }
        *value = apply_manual(value.clone(), old);
        value["name"] = value["title"].clone();
        value["air_date"] = value["release_date"].clone();
        if episode {
            value["still_path"] = value["poster_path"].clone();
        }
    }
}

fn episode_number(item: &Value) -> Option<(i64, i64)> {
    item["ParentIndexNumber"]
        .as_i64()
        .filter(|n| *n >= 0)
        .zip(item["IndexNumber"].as_i64().filter(|n| *n > 0))
}

fn runtime(item: &Value) -> u64 {
    ((item["RunTimeTicks"].as_u64().unwrap_or_default() as f64) / 600_000_000.0).round() as u64
}
