-- GUI 与 CLI 共享的目录库协调表。
CREATE TABLE cli_state (
  id INTEGER PRIMARY KEY CHECK(id=1),
  revision INTEGER NOT NULL CHECK(revision>=0),
  observe_external INTEGER NOT NULL DEFAULT 1 CHECK(observe_external IN (0,1))
);

INSERT INTO cli_state (id,revision) VALUES (1,0);

CREATE TABLE cli_commits (
  revision INTEGER PRIMARY KEY,
  commit_id TEXT NOT NULL UNIQUE,
  request_id TEXT NOT NULL UNIQUE,
  input_hash TEXT NOT NULL,
  actor TEXT NOT NULL CHECK(actor IN ('cli','gui','recovery')),
  kind TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
  before_json TEXT NOT NULL CHECK(json_valid(before_json)),
  after_json TEXT NOT NULL CHECK(json_valid(after_json)),
  result_json TEXT NOT NULL CHECK(json_valid(result_json))
);

CREATE TABLE cli_plans (
  plan_id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  body_json TEXT NOT NULL CHECK(json_valid(body_json)),
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  result_revision INTEGER REFERENCES cli_commits(revision)
);

CREATE TRIGGER cli_observe_film_playlists_insert AFTER INSERT ON film_playlists
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlists_update AFTER UPDATE ON film_playlists
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlists_delete AFTER DELETE ON film_playlists
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_items_insert AFTER INSERT ON film_playlist_items
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_items_update AFTER UPDATE ON film_playlist_items
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_items_delete AFTER DELETE ON film_playlist_items
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_scopes_insert AFTER INSERT ON film_playlist_scopes
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_scopes_update AFTER UPDATE ON film_playlist_scopes
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_film_playlist_scopes_delete AFTER DELETE ON film_playlist_scopes
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_works_insert AFTER INSERT ON works
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_works_update AFTER UPDATE ON works
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_works_delete AFTER DELETE ON works
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_resources_insert AFTER INSERT ON resources
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_resources_update AFTER UPDATE ON resources
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_resources_delete AFTER DELETE ON resources
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_roots_insert AFTER INSERT ON catalog_roots
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_roots_update AFTER UPDATE ON catalog_roots
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_roots_delete AFTER DELETE ON catalog_roots
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_preferences_insert AFTER INSERT ON catalog_preferences
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_preferences_update AFTER UPDATE ON catalog_preferences
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_catalog_preferences_delete AFTER DELETE ON catalog_preferences
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_season_metadata_insert AFTER INSERT ON season_metadata
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_season_metadata_update AFTER UPDATE ON season_metadata
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TRIGGER cli_observe_season_metadata_delete AFTER DELETE ON season_metadata
WHEN (SELECT observe_external FROM cli_state WHERE id=1)=1
BEGIN
  UPDATE cli_state SET revision=revision+1 WHERE id=1;
END;

CREATE TABLE cli_jobs (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  root_id INTEGER NOT NULL,
  limit_count INTEGER,
  state TEXT NOT NULL CHECK(state IN ('running','completed','failed','cancelled')),
  directories INTEGER NOT NULL DEFAULT 0,
  files INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
  updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
  result_json TEXT,
  error_json TEXT
);

PRAGMA user_version=20;
