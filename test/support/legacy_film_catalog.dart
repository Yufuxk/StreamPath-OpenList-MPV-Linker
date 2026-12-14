import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> restoreVersion18Fixture(Database db) async {
  await db.execute('ALTER TABLE server_items DROP COLUMN subtitles_json');
  for (final table in [
    'server_library_members',
    'server_season_metadata',
    'server_work_metadata',
  ]) {
    await db.execute('DROP TABLE $table');
  }
  await db.execute(
    'ALTER TABLE server_sync_pending RENAME TO server_sync_pending_v19',
  );
  await db.execute('''CREATE TABLE server_sync_pending (
    source_id TEXT NOT NULL, item_id TEXT NOT NULL,
    state_json TEXT NOT NULL, PRIMARY KEY(source_id,item_id))''');
  await db.execute('DROP TABLE server_sync_pending_v19');
}

Future<void> restoreVersion15Fixture(Database db) async {
  await restoreVersion18Fixture(db);
  for (final table in [
    'film_discovery_entities',
    'film_discovery_mappings',
    'film_discovery_claims',
    'film_discovery_jobs',
    'film_relation_rejections',
    'film_discovery_choices',
  ]) {
    await db.execute('DROP TABLE $table');
  }
  await db.execute('ALTER TABLE film_relation_edges DROP COLUMN auto_override');
}

Future<void> restoreVersion14Fixture(Database db) async {
  await restoreVersion15Fixture(db);
  await db.execute('DROP INDEX IF EXISTS film_series_collection_work');
  for (final table in [
    'film_relation_edges',
    'film_series_members',
    'film_series_guides',
    'film_series',
  ]) {
    await db.execute('DROP TABLE $table');
  }
}

/// 移除 v10 之后的表和字段，构造旧库。
Future<void> restoreVersion10Fixture(Database db) async {
  await restoreVersion14Fixture(db);
  await db.execute('DROP TABLE normal_scrape_jobs');
  await db.execute('DROP TABLE film_resource_watch_state');
  for (final field in [
    'metadata_override_json',
    'extra_kind',
    'extra_origin',
    'extra_status',
    'extra_rule_version',
    'extra_evidence_json',
    'review_required',
  ]) {
    await db.execute('ALTER TABLE resources DROP COLUMN $field');
  }
}

/// 旧版本迁移夹具使用 v6 的作品约束，且不包含第五阶段表。
Future<void> restoreVersion6Fixture(Database db) async {
  await restoreVersion10Fixture(db);
  await db.execute('PRAGMA foreign_keys=OFF');
  for (final table in [
    'fast_task_jobs',
    'fast_task_roots',
    'fast_tasks',
    'film_resource_versions',
    'film_playlist_scopes',
    'film_playlist_items',
    'film_playlists',
    'collection_members',
    'work_people',
    'server_items',
    'server_sync_pending',
    'film_collections',
  ]) {
    await db.execute('DROP TABLE $table');
  }
  await db.execute(
    '''CREATE TABLE works_v6 (id INTEGER PRIMARY KEY AUTOINCREMENT,
    media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv')), tmdb_id INTEGER NOT NULL CHECK(tmdb_id > 0),
    title TEXT NOT NULL, original_title TEXT NOT NULL, year INTEGER, overview TEXT NOT NULL,
    poster_path TEXT, backdrop_path TEXT, metadata_json TEXT NOT NULL,
    metadata_language TEXT NOT NULL, metadata_fetched_at INTEGER NOT NULL, UNIQUE(media_type,tmdb_id))''',
  );
  const fields =
      'id,media_type,tmdb_id,title,original_title,year,overview,poster_path,backdrop_path,metadata_json,metadata_language,metadata_fetched_at';
  await db.execute('INSERT INTO works_v6 ($fields) SELECT $fields FROM works');
  await db.execute('DROP TABLE works');
  await db.execute('ALTER TABLE works_v6 RENAME TO works');
  await db.execute('CREATE INDEX works_title ON works(title)');
  await db.execute('PRAGMA foreign_keys=ON');
}

Future<void> restoreVersion17Fixture(Database db) async {
  await restoreVersion18Fixture(db);
  await db.execute(
    "DELETE FROM catalog_preferences WHERE key LIKE '%discovery_due:%'",
  );
  await db.execute(
    'ALTER TABLE film_discovery_jobs RENAME TO film_discovery_jobs_v18',
  );
  await db.execute('DROP INDEX film_discovery_jobs_due');
  await db.execute('''CREATE TABLE film_discovery_jobs (
    identity TEXT PRIMARY KEY, state TEXT NOT NULL, attempts INTEGER NOT NULL,
    due_at INTEGER NOT NULL, priority INTEGER NOT NULL, generation INTEGER NOT NULL,
    error TEXT)''');
  await db.execute('''INSERT INTO film_discovery_jobs
    SELECT identity,state,attempts,due_at,priority,generation,error
    FROM film_discovery_jobs_v18 WHERE provider='wikidata' ''');
  await db.execute('DROP TABLE film_discovery_jobs_v18');
  await db.execute(
    'CREATE INDEX film_discovery_jobs_due ON film_discovery_jobs(state,due_at,priority)',
  );
  await db.execute('DROP INDEX film_discovery_choice_identity');
  await db.execute('ALTER TABLE film_discovery_choices DROP COLUMN scope_key');
  await db.execute(
    'CREATE UNIQUE INDEX film_discovery_choice_identity ON film_discovery_choices(provider,identity) WHERE accepted=1',
  );
  await db.execute('ALTER TABLE film_discovery_mappings DROP COLUMN scope_key');
  await db.execute(
    'ALTER TABLE film_discovery_mappings DROP COLUMN mapping_version',
  );
}
