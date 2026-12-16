-- 由 Flutter FilmCatalogStore v19 空库生成。

CREATE TABLE catalog_roots (id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_id TEXT NOT NULL, source_kind TEXT NOT NULL CHECK(source_kind IN ('local','webdav','smb','ftp','nfs','jellyfin','emby')),
      root_path TEXT NOT NULL, root_path_key TEXT NOT NULL,
      media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv','mixed')), display_name TEXT NOT NULL,
      scan_generation INTEGER NOT NULL DEFAULT 0, scan_status TEXT NOT NULL DEFAULT 'idle'
      CHECK(scan_status IN ('idle','running','completed','failed','cancelled')),
      last_success_at INTEGER, last_error TEXT, created_at INTEGER NOT NULL,
      UNIQUE(source_id, root_path_key));

CREATE TABLE works (id INTEGER PRIMARY KEY AUTOINCREMENT,
      media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv')), tmdb_id INTEGER CHECK(tmdb_id > 0),
      identity_key TEXT NOT NULL UNIQUE, metadata_origin TEXT NOT NULL DEFAULT 'network',
      title TEXT NOT NULL, original_title TEXT NOT NULL, year INTEGER, overview TEXT NOT NULL,
      poster_path TEXT, backdrop_path TEXT, metadata_json TEXT NOT NULL,
      metadata_language TEXT NOT NULL, metadata_fetched_at INTEGER NOT NULL, UNIQUE(media_type, tmdb_id));

CREATE TABLE resources (id INTEGER PRIMARY KEY AUTOINCREMENT,
      root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      relative_path TEXT NOT NULL, path_key TEXT NOT NULL, parent_path TEXT NOT NULL,
      name TEXT NOT NULL, media_kind TEXT NOT NULL CHECK(media_kind IN ('video','strm','iso','bdmv')),
      size_bytes INTEGER, modified_at INTEGER, last_seen_generation INTEGER NOT NULL,
      availability TEXT NOT NULL DEFAULT 'present' CHECK(availability IN ('present','missing')),
      work_id INTEGER REFERENCES works(id), binding_origin TEXT NOT NULL DEFAULT 'unset'
      CHECK(binding_origin IN ('unset','explicit','folder','search','manual','nfo','server')), binding_version INTEGER NOT NULL DEFAULT 0,
      season_number INTEGER CHECK(season_number >= 0), episode_number INTEGER CHECK(episode_number > 0),
      episode_mapping_origin TEXT NOT NULL DEFAULT 'unset' CHECK(episode_mapping_origin IN ('unset','filename','manual','nfo','server')),
      created_at INTEGER NOT NULL, extra_kind TEXT, extra_origin TEXT NOT NULL DEFAULT 'unset' CHECK(extra_origin IN ('unset','filename','folder','manual')), extra_status TEXT NOT NULL DEFAULT 'unknown' CHECK(extra_status IN ('unknown','extra','non_extra')), extra_rule_version INTEGER NOT NULL DEFAULT 0, extra_evidence_json TEXT NOT NULL DEFAULT '{}', review_required INTEGER NOT NULL DEFAULT 0 CHECK(review_required IN (0,1)), metadata_override_json TEXT NOT NULL DEFAULT '{}', UNIQUE(root_id,path_key),
      CHECK((season_number IS NULL AND episode_number IS NULL) OR (season_number IS NOT NULL AND episode_number IS NOT NULL)),
      CHECK((work_id IS NULL AND binding_origin = 'unset') OR (work_id IS NOT NULL AND binding_origin <> 'unset')),
      CHECK((episode_mapping_origin = 'unset' AND season_number IS NULL) OR (episode_mapping_origin <> 'unset' AND season_number IS NOT NULL)),
      CHECK(season_number IS NULL OR work_id IS NOT NULL));

CREATE TABLE series_bindings (root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      directory_path TEXT NOT NULL, directory_path_key TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id),
      confirmed_at INTEGER NOT NULL, PRIMARY KEY(root_id,directory_path_key));

CREATE TABLE season_metadata (work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
      season_number INTEGER NOT NULL CHECK(season_number >= 0), metadata_json TEXT NOT NULL,
      metadata_language TEXT NOT NULL, metadata_fetched_at INTEGER NOT NULL, PRIMARY KEY(work_id,season_number));

CREATE TABLE scan_entries (root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      generation INTEGER NOT NULL, relative_path TEXT NOT NULL, path_key TEXT NOT NULL,
      parent_path TEXT NOT NULL, name TEXT NOT NULL, media_kind TEXT NOT NULL CHECK(media_kind IN ('video','strm','iso','bdmv')),
      size_bytes INTEGER, modified_at INTEGER, PRIMARY KEY(root_id,generation,path_key));

CREATE TABLE catalog_settings (id INTEGER PRIMARY KEY CHECK(id = 1), metadata_language TEXT NOT NULL, probe_mode TEXT NOT NULL DEFAULT 'playback' CHECK(probe_mode IN ('playback','full')));

CREATE TABLE work_favorites (work_id INTEGER PRIMARY KEY REFERENCES works(id) ON DELETE CASCADE, created_at INTEGER NOT NULL);

CREATE TABLE resource_probes (resource_id INTEGER PRIMARY KEY REFERENCES resources(id) ON DELETE CASCADE, metadata_json TEXT NOT NULL, fetched_at INTEGER NOT NULL);

CREATE TABLE root_covers (root_id INTEGER PRIMARY KEY REFERENCES catalog_roots(id) ON DELETE CASCADE, work_id INTEGER REFERENCES works(id) ON DELETE CASCADE, custom_path TEXT);

CREATE TABLE catalog_preferences (key TEXT PRIMARY KEY, value_json TEXT NOT NULL);

CREATE INDEX resources_work ON resources(work_id,availability);

CREATE INDEX resources_root_state ON resources(root_id,availability);

CREATE INDEX works_title ON works(title);

CREATE TABLE normal_scrape_jobs (
    root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
    path_key TEXT NOT NULL, path TEXT NOT NULL, parent TEXT NOT NULL,
    name TEXT NOT NULL, media_kind TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending',
    PRIMARY KEY(root_id,path_key));

CREATE TABLE film_watch_state (
    source_id TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    season_number INTEGER NOT NULL, episode_number INTEGER NOT NULL,
    watched INTEGER NOT NULL DEFAULT 0, position_ms INTEGER NOT NULL DEFAULT 0,
    duration_ms INTEGER, observed_at INTEGER NOT NULL DEFAULT 0,
    manual_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(source_id, work_id, season_number, episode_number));

CREATE TABLE film_disc_watch_state (
    resource_id INTEGER NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    watched INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(resource_id, work_id));

CREATE TABLE film_resource_versions (
 resource_id INTEGER PRIMARY KEY REFERENCES resources(id) ON DELETE CASCADE,
 family_key TEXT NOT NULL, family_name TEXT NOT NULL, origin TEXT NOT NULL);

CREATE TABLE fast_tasks (id INTEGER PRIMARY KEY CHECK(id=1),
    status TEXT NOT NULL, scrape_only INTEGER NOT NULL, incremental INTEGER NOT NULL,
    created_at INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL DEFAULT 0,
    directories INTEGER NOT NULL DEFAULT 0, discovered_directories INTEGER NOT NULL DEFAULT 0,
    files INTEGER NOT NULL DEFAULT 0, processed INTEGER NOT NULL DEFAULT 0,
    total INTEGER NOT NULL DEFAULT 0, matched INTEGER NOT NULL DEFAULT 0,
    error TEXT, path TEXT NOT NULL DEFAULT '');

CREATE TABLE fast_task_roots (root_id INTEGER PRIMARY KEY REFERENCES catalog_roots(id),
    task_id INTEGER NOT NULL REFERENCES fast_tasks(id) ON DELETE CASCADE,
    ordinal INTEGER NOT NULL, generation INTEGER NOT NULL, scope TEXT,
    scan_complete INTEGER NOT NULL, seeded INTEGER NOT NULL DEFAULT 0,
    after_id INTEGER NOT NULL DEFAULT 0, snapshot TEXT NOT NULL);

CREATE TABLE fast_task_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT,
    root_id INTEGER NOT NULL REFERENCES fast_task_roots(root_id) ON DELETE CASCADE,
    kind TEXT NOT NULL, path TEXT NOT NULL, path_key TEXT NOT NULL,
    parent TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '',
    media_kind TEXT NOT NULL DEFAULT '', state TEXT NOT NULL DEFAULT 'pending',
    UNIQUE(root_id,kind,path_key));

CREATE INDEX fast_jobs_pending ON fast_task_jobs(kind,state,id);

CREATE TABLE film_collections (id TEXT PRIMARY KEY, name TEXT NOT NULL,
    tmdb_id INTEGER UNIQUE, poster_path TEXT, custom_path TEXT,
    cover_work_id INTEGER REFERENCES works(id) ON DELETE SET NULL);

CREATE TABLE collection_members (collection_id TEXT NOT NULL REFERENCES film_collections(id) ON DELETE CASCADE,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    PRIMARY KEY(collection_id,work_id));

CREATE TABLE work_people (work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    person_id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(work_id,person_id));

CREATE INDEX work_people_person ON work_people(person_id,work_id);

CREATE TABLE server_items (source_id TEXT NOT NULL, item_id TEXT NOT NULL,
    resource_id INTEGER REFERENCES resources(id) ON DELETE CASCADE,
    media_source_id TEXT NOT NULL, user_data_json TEXT NOT NULL DEFAULT '{}', subtitles_json TEXT NOT NULL DEFAULT '[]',
    PRIMARY KEY(source_id,item_id,media_source_id));

CREATE TABLE server_sync_pending (
    source_id TEXT NOT NULL, account TEXT NOT NULL, item_id TEXT NOT NULL,
    state_json TEXT NOT NULL, PRIMARY KEY(source_id,account,item_id));

CREATE TABLE server_work_metadata (
    source_id TEXT NOT NULL, item_id TEXT NOT NULL,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    data_json TEXT NOT NULL, PRIMARY KEY(source_id,item_id));

CREATE INDEX server_work_by_work ON server_work_metadata(work_id,source_id,item_id);

CREATE TABLE server_season_metadata (
    source_id TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    season_number INTEGER NOT NULL, data_json TEXT NOT NULL,
    PRIMARY KEY(source_id,work_id,season_number));

CREATE TABLE server_library_members (
    root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
    resource_id INTEGER NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    PRIMARY KEY(root_id,resource_id));

CREATE INDEX server_library_by_resource ON server_library_members(resource_id,root_id);

CREATE TABLE film_playlists (id TEXT PRIMARY KEY, name TEXT NOT NULL,
    source_id TEXT NOT NULL, source_kind TEXT NOT NULL, source_name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('custom','server')), server_identity TEXT,
    remote_id TEXT, created_at INTEGER NOT NULL, error TEXT);

CREATE TABLE film_playlist_items (id TEXT PRIMARY KEY,
    playlist_id TEXT NOT NULL REFERENCES film_playlists(id) ON DELETE CASCADE,
    target_key TEXT NOT NULL, work_id INTEGER, season_number INTEGER, episode_number INTEGER,
    pinned_path TEXT, server_item_id TEXT, position INTEGER NOT NULL,
    excluded INTEGER NOT NULL DEFAULT 0, versions_json TEXT NOT NULL, display_json TEXT NOT NULL);

CREATE TABLE film_playlist_scopes (playlist_id TEXT NOT NULL REFERENCES film_playlists(id) ON DELETE CASCADE,
    work_id INTEGER NOT NULL, season_number INTEGER NOT NULL, position INTEGER NOT NULL,
    PRIMARY KEY(playlist_id,work_id,season_number));

CREATE INDEX playlist_items_order ON film_playlist_items(playlist_id,position);

CREATE INDEX film_series_collection_work ON collection_members(work_id, collection_id);

CREATE TABLE film_relation_edges (
    first_identity TEXT NOT NULL,
    second_identity TEXT NOT NULL,
    type TEXT NOT NULL, auto_override INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(first_identity, second_identity),
    CHECK(first_identity <> second_identity)
  );

CREATE INDEX film_relation_edges_second ON film_relation_edges(second_identity);

CREATE TABLE film_series (id TEXT PRIMARY KEY, name TEXT NOT NULL);

CREATE TABLE film_series_members (
    series_id TEXT NOT NULL,
    work_identity TEXT NOT NULL,
    excluded INTEGER NOT NULL CHECK(excluded IN (0,1)),
    PRIMARY KEY(series_id, work_identity)
  );

CREATE INDEX film_series_members_work ON film_series_members(work_identity, excluded);

CREATE TABLE film_series_guides (
    series_id TEXT PRIMARY KEY,
    work_order_json TEXT NOT NULL
  );

CREATE TABLE film_discovery_entities (
    provider TEXT NOT NULL, external_id TEXT NOT NULL, revision INTEGER NOT NULL,
    series_label TEXT, checked_at INTEGER NOT NULL, labels_json TEXT,
    PRIMARY KEY(provider,external_id));

CREATE TABLE film_discovery_mappings (
    provider TEXT NOT NULL, identity TEXT NOT NULL, external_id TEXT NOT NULL,
    verified INTEGER NOT NULL, year INTEGER, scope_key TEXT NOT NULL DEFAULT 'wholeWork', mapping_version TEXT,
    PRIMARY KEY(provider,identity,external_id));

CREATE INDEX film_discovery_mappings_external ON film_discovery_mappings(provider,external_id,identity);

CREATE TABLE film_discovery_claims (
    provider TEXT NOT NULL, owner TEXT NOT NULL, statement TEXT NOT NULL,
    target TEXT NOT NULL, fact TEXT NOT NULL, property TEXT NOT NULL,
    rank TEXT NOT NULL, qualified INTEGER NOT NULL, reference TEXT,
    PRIMARY KEY(provider,owner,statement));

CREATE INDEX film_discovery_claims_target ON film_discovery_claims(provider,target,fact);

CREATE INDEX film_discovery_claims_fact ON film_discovery_claims(fact,provider,owner);

CREATE TABLE film_relation_rejections (
    first_identity TEXT NOT NULL, second_identity TEXT NOT NULL,
    PRIMARY KEY(first_identity,second_identity), CHECK(first_identity < second_identity));

CREATE INDEX film_relation_rejections_second ON film_relation_rejections(second_identity);

CREATE TABLE film_discovery_choices (
    provider TEXT NOT NULL, identity TEXT NOT NULL, external_id TEXT NOT NULL,
    accepted INTEGER NOT NULL CHECK(accepted IN (0,1)), scope_key TEXT NOT NULL DEFAULT 'wholeWork',
    PRIMARY KEY(provider,identity,external_id));

CREATE UNIQUE INDEX film_discovery_choice_external ON film_discovery_choices(provider,external_id) WHERE accepted=1;

CREATE UNIQUE INDEX film_discovery_choice_identity ON film_discovery_choices(provider,identity,scope_key) WHERE accepted=1;

CREATE TABLE film_discovery_jobs (
    provider TEXT NOT NULL, identity TEXT NOT NULL, state TEXT NOT NULL,
    attempts INTEGER NOT NULL, due_at INTEGER NOT NULL, priority INTEGER NOT NULL,
    generation INTEGER NOT NULL, error TEXT, PRIMARY KEY(provider,identity));

CREATE INDEX film_discovery_jobs_due ON film_discovery_jobs(provider,state,due_at,priority);

CREATE TABLE film_resource_watch_state (
  resource_id INTEGER NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
  work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
  watched INTEGER NOT NULL DEFAULT 0, position_ms INTEGER NOT NULL DEFAULT 0,
  duration_ms INTEGER, observed_at INTEGER NOT NULL DEFAULT 0,
  manual_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(resource_id,work_id));

INSERT INTO catalog_settings (id, metadata_language, probe_mode) VALUES (1, 'zh-CN', 'playback');

PRAGMA user_version = 19;
