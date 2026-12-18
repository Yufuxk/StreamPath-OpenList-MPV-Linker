use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
    sync::atomic::{AtomicUsize, Ordering},
};

use rusqlite::Connection;
use serde_json::{Value, json};

static COUNT: AtomicUsize = AtomicUsize::new(0);

struct Fixture {
    base: PathBuf,
    root: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let top = std::env::var_os("STREAMPATH_TEST_TEMP")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let seq = COUNT.fetch_add(1, Ordering::Relaxed);
        let base = top.join(format!("stream-path-cli-{}-{seq}", std::process::id()));
        fs::create_dir_all(&base).unwrap();
        Self {
            root: base.join("隔离 テスト").join("stream_path_data"),
            base,
        }
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_stream-path"))
            .args(["--data-dir", self.root.to_str().unwrap()])
            .args(args)
            .output()
            .unwrap()
    }

    fn json(&self, args: &[&str], code: i32) -> Value {
        let args: Vec<_> = args.iter().copied().chain(["--json"]).collect();
        let output = self.run(&args);
        assert_eq!(
            output.status.code(),
            Some(code),
            "args={args:?} stdout={} stderr={}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(output.stderr.is_empty());
        serde_json::from_slice(&output.stdout).unwrap()
    }

    fn init(&self) {
        assert_eq!(self.json(&["init"], 0)["data"]["catalogVersion"], 20);
    }

    fn db(&self) -> Connection {
        Connection::open(self.root.join("library").join("film_catalog.db")).unwrap()
    }

    fn seed(&self) {
        self.db().execute_batch("
            UPDATE cli_state SET observe_external=0 WHERE id=1;
            INSERT INTO catalog_roots (id,source_id,source_kind,root_path,root_path_key,media_type,display_name,created_at)
              VALUES (1,'local:sample','local','Shows','shows','mixed','动画 テスト',0),
                     (2,'webdav:test','webdav','/Shows','shows','mixed','WebDAV',0);
            INSERT INTO works (id,media_type,identity_key,title,original_title,overview,metadata_json,metadata_language,metadata_fetched_at)
              VALUES (1,'tv','tmdb:tv:123','第01話 テスト','Fixture','Overview','{}','en',0),
                     (2,'movie','tmdb:movie:999','长篇动画','Fixture Movie','Overview','{}','en',0);
            INSERT INTO resources (id,root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,
                 work_id,binding_origin,season_number,episode_number,episode_mapping_origin,created_at)
              VALUES (1,1,'Shows/第一话.mkv','shows/第一话.mkv','Shows','第一话.mkv','video',1,1,'manual',1,1,'manual',0),
                     (2,1,'Shows/特典.mkv','shows/特典.mkv','Shows','特典.mkv','video',1,1,'manual',0,1,'manual',0),
                     (3,2,'Shows/远程.mkv','shows/远程.mkv','Shows','远程.mkv','video',1,1,'manual',1,1,'manual',0),
                     (4,1,'Shows/长篇.mkv','shows/长篇.mkv','Shows','长篇.mkv','video',1,2,'nfo',NULL,NULL,'unset',0);
            UPDATE cli_state SET observe_external=1 WHERE id=1;
        ").unwrap();
    }

    fn document(&self, name: &str, value: Value) -> PathBuf {
        let path = self.base.join(name);
        fs::write(&path, value.to_string()).unwrap();
        path
    }

    fn plan(&self, path: &Path) -> Value {
        self.json(&["playlist", "plan", "--file", path.to_str().unwrap()], 0)["data"].clone()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.base);
    }
}

fn create_plan(revision: i64) -> Value {
    json!({
        "schemaVersion":1,"kind":"playlist.create","baseRevision":revision,
        "payload":{"name":"剧情观看顺序","sourceId":"local:sample","items":[
            {"kind":"episode","workIdentity":"tmdb:tv:123","season":1,"episode":1},
            {"kind":"movie","workIdentity":"tmdb:movie:999"},
            {"kind":"resource","rootId":1,"resourceId":2,"note":"OVA"}
        ]}
    })
}

fn scan_fixture() -> (Fixture, PathBuf, String) {
    let fixture = Fixture::new();
    fixture.init();
    let media = fixture.base.join("批次 テスト");
    fs::create_dir(&media).unwrap();
    let source = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "local",
            "--name",
            "Batch",
            "--path",
            media.to_str().unwrap(),
        ],
        0,
    );
    let root = fixture.json(
        &[
            "root",
            "add",
            "--source",
            source["data"]["id"].as_str().unwrap(),
            "--name",
            "Library",
            "--path",
            "/",
        ],
        0,
    );
    (fixture, media, root["data"]["id"].to_string())
}

#[test]
fn scan_resume_and_group_revert_preserve_prior_availability_and_manual_bindings() {
    let (fixture, media, root) = scan_fixture();
    for i in 0..300 {
        fs::write(media.join(format!("old_{i:03}.mkv")), b"old").unwrap();
    }
    let initial = fixture.json(&["library", "scan", "--root", &root], 0);
    assert_eq!(initial["data"]["batches"], 2);
    for i in 0..300 {
        fs::remove_file(media.join(format!("old_{i:03}.mkv"))).unwrap();
    }
    for i in 0..515 {
        fs::write(media.join(format!("new_{i:03}.mkv")), b"new").unwrap();
    }
    let db = fixture.db();
    db.execute_batch(
        "CREATE TRIGGER batch_io BEFORE INSERT ON resources WHEN NEW.name='new_256.mkv'
                      BEGIN SELECT RAISE(ABORT,'test batch failure'); END;",
    )
    .unwrap();
    let id = "6b4ca0c4-d54b-4e51-99c4-62e8d3a8b10d";
    let stopped = fixture.json(
        &["--request-id", id, "library", "scan", "--root", &root],
        10,
    );
    assert_eq!(stopped["error"]["code"], "PARTIAL_FAILURE");
    let partial = fixture.json(&["task", "get", id], 0);
    assert_eq!(partial["data"]["state"], "failed");
    assert_eq!(partial["data"]["result"]["publishedFiles"], 256);
    assert_eq!(partial["data"]["result"]["newlyMissing"], 0);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        556
    );
    db.execute_batch("DROP TRIGGER batch_io").unwrap();
    let changed = media.join("new_extra.mkv");
    fs::write(&changed, b"new").unwrap();
    assert_eq!(
        fixture.json(&["task", "resume", id], 4)["error"]["code"],
        "CONFLICT"
    );
    fs::remove_file(changed).unwrap();
    let completed = fixture.json(&["task", "resume", id], 0);
    assert_eq!(completed["data"]["publishedFiles"], 515);
    assert_eq!(completed["data"]["newlyMissing"], 300);
    assert_eq!(completed["data"]["batches"], 4);
    assert_eq!(
        fixture.json(&["--request-id", id, "library", "scan", "--root", &root], 0)["commitId"],
        completed["commitId"]
    );
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        515
    );

    let (resource, source): (i64,String) = db.query_row(
        "SELECT r.id,c.source_id FROM resources r JOIN catalog_roots c ON c.id=r.root_id WHERE r.name='new_000.mkv'",
        [], |row| Ok((row.get(0)?,row.get(1)?)),
    ).unwrap();
    let draft = fixture.document("manual-after-scan.json",json!({"schemaVersion":1,"kind":"metadata.manual-create",
        "baseRevision":completed["revision"],"payload":{"type":"movie","title":"手工保留",
        "resources":[{"sourceId":source,"rootId":root.parse::<i64>().unwrap(),"resourceId":resource}]}}));
    fixture.json(
        &[
            "metadata",
            "manual-create",
            "--file",
            draft.to_str().unwrap(),
        ],
        0,
    );
    let preview = fixture.json(&["history", "revert", id, "--dry-run"], 0);
    assert_eq!(preview["data"]["impact"]["batches"], 4);
    assert_eq!(preview["data"]["impact"]["resourcesRetained"], 1);
    let reverse = fixture.json(
        &["history", "revert", completed["commitId"].as_str().unwrap()],
        0,
    );
    let plan = reverse["data"]["planId"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "apply", plan], 7)["error"]["code"],
        "CONFIRMATION_REQUIRED"
    );
    let confirmed = reverse["data"]["confirmationDigest"].as_str().unwrap();
    let result = fixture.json(&["plan", "apply", plan, "--confirm", confirmed], 0);
    assert_eq!(result["data"]["resourcesRestored"], 814);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        301
    );
    assert_eq!(
        db.query_row(
            "SELECT binding_origin FROM resources WHERE id=? AND availability='present'",
            [resource],
            |row| row.get::<_, String>(0)
        )
        .unwrap(),
        "manual"
    );
    assert_eq!(
        fixture.json(&["task", "get", id], 0)["data"]["result"]["reverted"],
        true
    );
    assert_eq!(
        fixture.json(&["history", "revert", id], 4)["error"]["code"],
        "CONFLICT"
    );
}

#[test]
fn partial_scan_can_be_reverted_but_a_superseded_generation_cannot() {
    let (fixture, media, root) = scan_fixture();
    fs::write(media.join("keep.mkv"), b"existing").unwrap();
    let earlier = fixture.json(&["library", "scan", "--root", &root], 0);
    for i in 0..270 {
        fs::write(media.join(format!("part_{i:03}.mkv")), b"fixture").unwrap();
    }
    let db = fixture.db();
    db.execute_batch(
        "CREATE TRIGGER fail_batch BEFORE INSERT ON resources WHEN NEW.name='part_255.mkv'
          BEGIN SELECT RAISE(ABORT,'test batch failure'); END;",
    )
    .unwrap();
    let id = "9b05d19b-6eb1-4f88-a9ab-af9ffc7a6ae4";
    assert_eq!(
        fixture.json(
            &["--request-id", id, "library", "scan", "--root", &root],
            10
        )["error"]["code"],
        "PARTIAL_FAILURE"
    );
    assert_eq!(
        fixture.json(
            &["history", "revert", earlier["commitId"].as_str().unwrap()],
            4
        )["error"]["code"],
        "CONFLICT"
    );
    let reverse = fixture.json(&["history", "revert", id], 0);
    let plan = reverse["data"]["planId"].as_str().unwrap();
    let digest = reverse["data"]["confirmationDigest"].as_str().unwrap();
    let reverted = fixture.json(&["plan", "apply", plan, "--confirm", digest], 0);
    assert_eq!(reverted["data"]["batches"], 1);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        1
    );
    assert_eq!(
        fixture.json(&["task", "resume", id], 4)["error"]["code"],
        "CONFLICT"
    );
    db.execute_batch("DROP TRIGGER fail_batch").unwrap();
    let fresh = fixture.json(&["library", "scan", "--root", &root], 0);
    assert_eq!(fresh["data"]["files"], 271);
    assert_eq!(
        fresh["data"]["generation"].as_i64().unwrap(),
        reverted["data"]["generation"].as_i64().unwrap() + 1
    );
}

#[test]
fn cancellation_and_process_exit_leave_only_durable_batches_and_resume_the_same_generation() {
    use std::{
        process::Stdio,
        thread,
        time::{Duration, Instant},
    };
    for kill in [false, true] {
        let (fixture, media, root) = scan_fixture();
        for i in 0..270 {
            fs::write(media.join(format!("part_{i:03}.mkv")), b"fixture").unwrap();
        }
        let db = fixture.db();
        db.pragma_update(None, "journal_mode", "WAL").unwrap();
        // 延长第二批中的事务，便于从独立读连接观察首批提交并发送取消或终止进程。
        db.execute_batch(
            "CREATE TRIGGER slow_batch BEFORE INSERT ON resources WHEN NEW.name='part_256.mkv'
          BEGIN SELECT sum(n) FROM (WITH RECURSIVE steps(n) AS
          (SELECT 1 UNION ALL SELECT n+1 FROM steps WHERE n<16000000) SELECT n FROM steps); END;",
        )
        .unwrap();
        let id = "51ea424a-2177-4644-a228-a814fd803d10";
        let mut scan = Command::new(env!("CARGO_BIN_EXE_stream-path"))
            .args([
                "--data-dir",
                fixture.root.to_str().unwrap(),
                "--request-id",
                id,
                "--json",
                "library",
                "scan",
                "--root",
                &root,
            ])
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        let published = loop {
            let count = db
                .query_row("SELECT count(*) FROM resources", [], |row| {
                    row.get::<_, i64>(0)
                })
                .unwrap();
            if count == 256 || Instant::now() >= deadline || scan.try_wait().unwrap().is_some() {
                break count;
            }
            thread::sleep(Duration::from_millis(5));
        };
        if kill || published != 256 {
            let _ = scan.kill();
        } else {
            // 直接发送取消标记，避免另一个 CLI 进程的启动延迟占用批次间的窗口。
            let marker = fixture
                .root
                .join(".streampath-cli")
                .join("jobs")
                .join(format!("{id}.cancel"));
            fs::write(marker, b"cancel\n").unwrap();
        }
        let code = scan.wait().unwrap().code();
        assert_eq!(
            published, 256,
            "the first batch must be durable before exercising the boundary"
        );
        if !kill {
            assert_eq!(code, Some(10));
        }
        let status = fixture.json(&["task", "get", id], 0);
        assert_eq!(
            status["data"]["state"],
            if kill { "interrupted" } else { "cancelled" }
        );
        assert_eq!(status["data"]["result"]["publishedFiles"], 256);
        assert_eq!(
            fixture.json(&["library", "stats"], 0)["data"]["available"],
            256
        );
        db.execute_batch("DROP TRIGGER slow_batch").unwrap();
        let resumed = fixture.json(&["task", "resume", id], 0);
        assert_eq!(resumed["data"]["publishedFiles"], 270);
        assert_eq!(
            resumed["data"]["generation"],
            status["data"]["result"]["generation"]
        );
        assert_eq!(resumed["data"]["batches"], 2);
    }
}

fn edit_plan(fixture: &Fixture, domain: &str, revision: i64, id: Value, changes: Value) -> PathBuf {
    fixture.document(
        "edit.json",
        json!({"schemaVersion":1,"kind":format!("{domain}.update"),"baseRevision":revision,
            "payload":{"id":id,"changes":changes}}),
    )
}

fn review_fixture(fixture: &Fixture) {
    fixture
        .db()
        .execute_batch(
            "UPDATE cli_state SET observe_external=0;
         UPDATE resources SET review_required=1,binding_origin='search' WHERE id IN (1,3);
         UPDATE cli_state SET observe_external=1;",
        )
        .unwrap();
}

fn review_plan(fixture: &Fixture, revision: i64, ids: &[i64]) -> PathBuf {
    fixture.document(
        "review.json",
        json!({"schemaVersion":1,"kind":"metadata.confirm",
        "baseRevision":revision,"payload":{"resourceIds":ids}}),
    )
}

#[test]
fn metadata_correct_keeps_source_values_and_reconciles_pinned_and_followed_episodes() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let db = fixture.db();
    db.execute_batch(
        "UPDATE cli_state SET observe_external=0;
         INSERT INTO works(id,media_type,identity_key,tmdb_id,title,original_title,overview,metadata_json,metadata_language,metadata_fetched_at)
           VALUES(3,'tv','tmdb:tv:456',456,'Candidate','Candidate','Candidate overview','{}','en',0);
         UPDATE works SET year=2020,poster_path='/old.jpg',metadata_json='{\"release_date\":\"2020-01-02\",\"tagline\":\"Network bonus\"}' WHERE id=1;
         INSERT INTO film_playlists (id,name,source_id,source_kind,source_name,kind,created_at)
           VALUES ('follows','Follows','local:sample','local','Fixture','custom',0);
         INSERT INTO film_playlist_scopes VALUES ('follows',1,-1,0);
         UPDATE cli_state SET observe_external=1;",
    ).unwrap();
    let pin = fixture.document("pinned.json",json!({"schemaVersion":1,"kind":"playlist.create","baseRevision":0,
        "payload":{"name":"Pinned","sourceId":"local:sample","items":[{"kind":"resource","rootId":1,"resourceId":1,"note":"Keep"}]}}));
    let pin = fixture.plan(&pin);
    let pin = fixture.json(&["plan", "apply", pin["planId"].as_str().unwrap()], 0);
    let pinned = pin["data"]["playlistId"].as_str().unwrap();
    let document = |revision: i64, fields: Value, mappings: Value, replace: Value| {
        fixture.document("correct.json",json!({"schemaVersion":1,"kind":"metadata.correct","baseRevision":revision,
            "payload":{"workIdentity":"tmdb:tv:123","fields":fields,"episodeMappings":mappings,"replaceMatches":replace}}))
    };
    let invalid_date = document(
        1,
        json!({"year":2024,"release_date":"2024-02-30"}),
        json!([]),
        json!([]),
    );
    assert_eq!(
        fixture.json(
            &["metadata", "plan", "--file", invalid_date.to_str().unwrap()],
            2
        )["error"]["code"],
        "INVALID_ARGUMENT"
    );
    let correction = document(
        1,
        json!({"title":"校正版","year":2024,"release_date":"2024-02-29","tagline":null}),
        json!([{"resourceId":1,"season":2,"episode":3}]),
        json!([]),
    );
    let preview = fixture.json(
        &[
            "metadata",
            "plan",
            "--file",
            correction.to_str().unwrap(),
            "--dry-run",
        ],
        0,
    );
    assert_eq!(preview["data"]["planId"], Value::Null);
    assert_eq!(
        fixture.json(&["playlist", "get", pinned], 0)["data"]["items"][0]["season"],
        1
    );
    let plan = fixture.json(
        &["metadata", "plan", "--file", correction.to_str().unwrap()],
        0,
    );
    let applied = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(applied["revision"], 2);
    assert_eq!(applied["data"]["playlistsChanged"], 2);
    let pinned_items = &fixture.json(&["playlist", "get", pinned], 0)["data"]["items"];
    assert_eq!(pinned_items[0]["season"], 2);
    assert_eq!(pinned_items[0]["episode"], 3);
    assert_eq!(pinned_items[0]["title"], "校正版");
    let follows = fixture.json(&["playlist", "get", "follows"], 0);
    assert!(
        follows["data"]["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["season"] == 2 && item["episode"] == 3)
    );
    let meta: String = db
        .query_row("SELECT metadata_json FROM works WHERE id=1", [], |row| {
            row.get(0)
        })
        .unwrap();
    let meta: Value = serde_json::from_str(&meta).unwrap();
    assert_eq!(meta["_manual"]["source"]["year"], 2020);
    assert_eq!(meta["_manual"]["source"]["tagline"], "Network bonus");
    assert!(
        meta["_manual"]["patch"]
            .as_object()
            .unwrap()
            .contains_key("tagline")
    );
    assert_eq!(
        db.query_row("SELECT poster_path FROM works WHERE id=1", [], |row| row
            .get::<_, String>(
            0
        ))
        .unwrap(),
        "/old.jpg"
    );
    // 退回资源映射时保留后续同作品的无关资料编辑。
    let notes = document(2, json!({"overview":"后来编辑"}), json!([]), json!([]));
    let notes = fixture.json(&["metadata", "plan", "--file", notes.to_str().unwrap()], 0);
    fixture.json(
        &["plan", "apply", notes["data"]["planId"].as_str().unwrap()],
        0,
    );
    let reverse = fixture.json(
        &["history", "revert", applied["commitId"].as_str().unwrap()],
        0,
    );
    fixture.json(
        &["plan", "apply", reverse["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(
        fixture.json(&["playlist", "get", pinned], 0)["data"]["items"][0]["episode"],
        1
    );
    assert_eq!(
        db.query_row("SELECT overview FROM works WHERE id=1", [], |row| row
            .get::<_, String>(0))
            .unwrap(),
        "后来编辑"
    );

    let replace = document(
        4,
        json!({}),
        json!([]),
        json!([{"resourceId":1,"targetWorkIdentity":"tmdb:tv:456","season":3,"episode":1}]),
    );
    let replacement = fixture.json(
        &["metadata", "plan", "--file", replace.to_str().unwrap()],
        0,
    );
    let result = fixture.json(
        &[
            "plan",
            "apply",
            replacement["data"]["planId"].as_str().unwrap(),
        ],
        0,
    );
    assert_eq!(
        result["data"]["resources"][0]["workIdentity"],
        "tmdb:tv:456"
    );
    assert_eq!(result["data"]["resources"][0]["bindingOrigin"], "manual");
    assert_eq!(
        fixture.json(&["playlist", "get", pinned], 0)["data"]["items"][0]["workIdentity"],
        "tmdb:tv:456"
    );
    assert_eq!(
        db.query_row("SELECT work_id FROM resources WHERE id=3", [], |row| row
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    let undo = fixture.json(
        &["history", "revert", result["commitId"].as_str().unwrap()],
        0,
    );
    fixture.json(
        &["plan", "apply", undo["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(
        fixture.json(&["playlist", "get", pinned], 0)["data"]["items"][0]["workIdentity"],
        "tmdb:tv:123"
    );
}

#[test]
fn confirms_pending_matches_without_changing_their_episode_and_can_undo() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    review_fixture(&fixture);
    let invalid = review_plan(&fixture, 0, &[1, 2]);
    assert_eq!(
        fixture.json(
            &["metadata", "plan", "--file", invalid.to_str().unwrap()],
            4
        )["error"]["code"],
        "CONFLICT"
    );
    let file = review_plan(&fixture, 0, &[1, 3]);
    let plan = fixture.json(&["metadata", "plan", "--file", file.to_str().unwrap()], 0);
    let revised = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(revised["revision"], 1);
    assert_eq!(revised["data"]["resources"][0]["bindingOrigin"], "manual");
    assert_eq!(revised["data"]["resources"][1]["reviewRequired"], false);
    let db = fixture.db();
    let row = db.query_row(
        "SELECT work_id,season_number,episode_number,binding_version,review_required FROM resources WHERE id=1",
        [], |row| Ok((row.get::<_,i64>(0)?,row.get::<_,i64>(1)?,row.get::<_,i64>(2)?,
            row.get::<_,i64>(3)?,row.get::<_,bool>(4)?)),
    ).unwrap();
    assert_eq!(row, (1, 1, 1, 1, false));
    let inverse = fixture.json(
        &["history", "revert", revised["commitId"].as_str().unwrap()],
        0,
    );
    let result = fixture.json(
        &["plan", "apply", inverse["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(result["data"]["resources"][0]["bindingOrigin"], "search");
    assert_eq!(result["data"]["resources"][0]["reviewRequired"], true);
    assert_eq!(result["data"]["resources"][0]["bindingVersion"], 2);
    assert_eq!(
        fixture.json(
            &["history", "revert", revised["commitId"].as_str().unwrap()],
            4
        )["error"]["code"],
        "CONFLICT",
    );
}

#[test]
fn correction_imports_prepared_tmdb_details_atomically_and_reverts_the_binding() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let db = fixture.db();
    let draft = |target: &str, fetch: bool| {
        fixture.document(
            "replace.json",
            json!({
                "schemaVersion":1,"kind":"metadata.correct","baseRevision":0,
                "payload":{"workIdentity":"tmdb:tv:123","replaceMatches":[{
                    "resourceId":1,"targetWorkIdentity":target,"fetchMissingTmdb":fetch
                }]}
            }),
        )
    };
    for (target, fetch, exit, code) in [
        ("tmdb:movie:456", false, 3, "NOT_FOUND"),
        ("tmdb:movie:+456", true, 2, "INVALID_ARGUMENT"),
    ] {
        let file = draft(target, fetch);
        let result = fixture.json(
            &[
                "metadata",
                "plan",
                "--file",
                file.to_str().unwrap(),
                "--dry-run",
            ],
            exit,
        );
        assert_eq!(result["error"]["code"], code);
    }
    let local = draft("tmdb:movie:999", false);
    let plan = fixture.json(&["metadata", "plan", "--file", local.to_str().unwrap()], 0);
    let id = plan["data"]["planId"].as_str().unwrap();
    let body: String = db
        .query_row(
            "SELECT body_json FROM cli_plans WHERE plan_id=?",
            [id],
            |row| row.get(0),
        )
        .unwrap();
    let mut body: Value = serde_json::from_str(&body).unwrap();
    // 注入保存于计划中的 TMDB 详情，覆盖持久化和提交路径。
    let change = &mut body["change"]["correction"];
    change["after"]["resources"][0]["workId"] = Value::Null;
    change["after"]["resources"][0]["workIdentity"] = json!("tmdb:movie:456");
    change["imports"] = json!({"tmdb:movie:456":{
        "work":{"id":456,"media":"movie","title":"新候補","original":"New Candidate","overview":"",
            "year":2026,"poster":null,"backdrop":null,"content":{"id":456,"title":"新候補"}},
        "language":"en","seasons":{}
    }});
    db.execute(
        "UPDATE cli_plans SET body_json=? WHERE plan_id=?",
        [body.to_string().as_str(), id],
    )
    .unwrap();
    let preview = fixture.json(&["plan", "get", id], 0);
    assert_eq!(
        preview["data"]["impact"]["importedWorks"][0]["title"],
        "新候補"
    );
    db.execute_batch(
        "CREATE TRIGGER fail_import_bind BEFORE UPDATE OF work_id ON resources
        BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;",
    )
    .unwrap();
    assert!(!fixture.run(&["plan", "apply", id]).status.success());
    let catalog_contains_work = || {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM works WHERE identity_key='tmdb:movie:456')",
            [],
            |row| row.get::<_, bool>(0),
        )
        .unwrap()
    };
    assert!(!catalog_contains_work());
    db.execute_batch("DROP TRIGGER fail_import_bind").unwrap();
    let result = fixture.json(&["plan", "apply", id], 0);
    assert!(catalog_contains_work());
    assert_eq!(result["revision"], 1);
    assert_eq!(
        result["data"]["resources"][0]["workIdentity"],
        "tmdb:movie:456"
    );
    assert!(result["data"]["resources"][0]["workId"].is_number());
    let undo = fixture.json(
        &["history", "revert", result["commitId"].as_str().unwrap()],
        0,
    );
    fixture.json(
        &["plan", "apply", undo["data"]["planId"].as_str().unwrap()],
        0,
    );
    let binding: i64 = db
        .query_row("SELECT work_id FROM resources WHERE id=1", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(binding, 1);
    assert!(catalog_contains_work());
}

#[test]
fn source_and_root_edits_recheck_dependencies_and_revert_changed_fields() {
    let fixture = Fixture::new();
    fixture.init();
    let media = fixture.base.join("media");
    fs::create_dir_all(media.join("shows")).unwrap();
    fs::create_dir(media.join("films")).unwrap();
    let result = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "local",
            "--name",
            "Media",
            "--path",
            media.to_str().unwrap(),
        ],
        0,
    );
    let source = &result["data"]["id"];
    let result = fixture.json(
        &[
            "root",
            "add",
            "--source",
            source.as_str().unwrap(),
            "--name",
            "Shows",
            "--path",
            "shows",
        ],
        0,
    );
    let root = &result["data"]["id"];
    let config_path = fixture.root.join("config/stream_path_config.json");
    let config_before = fs::read(&config_path).unwrap();
    let source_edit = edit_plan(
        &fixture,
        "source",
        2,
        source.clone(),
        json!({"name":"映像 テスト"}),
    );
    let file = source_edit.to_str().unwrap();
    let preview = fixture.json(&["source", "plan", "--file", file, "--dry-run"], 0);
    assert_eq!(preview["data"]["planId"], Value::Null);
    assert_eq!(fs::read(&config_path).unwrap(), config_before);
    let plan = fixture.json(&["source", "plan", "--file", file], 0);
    let id = plan["data"]["planId"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "get", id], 0)["data"]["impact"],
        preview["data"]["impact"]
    );
    let applied = fixture.json(&["plan", "apply", id], 0);
    assert_eq!(applied["revision"], 3);
    assert_eq!(
        fixture.json(&["plan", "apply", id], 0)["commitId"],
        applied["commitId"]
    );
    assert_eq!(
        fixture.json(&["source", "get", source.as_str().unwrap()], 0)["data"]["name"],
        "映像 テスト"
    );

    let root_edit = edit_plan(
        &fixture,
        "root",
        3,
        root.clone(),
        json!({"path":"/films","type":"movie","enabled":false}),
    );
    let plan = fixture.json(&["root", "plan", "--file", root_edit.to_str().unwrap()], 0);
    assert_eq!(plan["data"]["impact"]["requiresOffline"], true);
    let applied_root = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(applied_root["data"]["path"], "films");
    assert_eq!(applied_root["data"]["enabled"], false);
    let root_name = edit_plan(
        &fixture,
        "root",
        4,
        root.clone(),
        json!({"name":"New label"}),
    );
    let plan = fixture.json(&["root", "plan", "--file", root_name.to_str().unwrap()], 0);
    fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    for (applied, key, value) in [
        (&applied_root, "name", "New label"),
        (&applied, "name", "Media"),
    ] {
        let reversed = fixture.json(
            &["history", "revert", applied["commitId"].as_str().unwrap()],
            0,
        );
        let result = fixture.json(
            &[
                "plan",
                "apply",
                reversed["data"]["planId"].as_str().unwrap(),
            ],
            0,
        );
        assert_eq!(result["data"][key], value);
    }
    let root_state = &fixture.json(&["root", "list"], 0)["data"]["items"][0];
    assert_eq!(root_state["path"], "shows");
    assert_eq!(root_state["kind"], "mixed");
    assert_eq!(root_state["enabled"], true);
    let relocate = edit_plan(
        &fixture,
        "source",
        7,
        source.clone(),
        json!({"path":media.join("films")}),
    );
    assert_eq!(
        fixture.json(&["source", "plan", "--file", relocate.to_str().unwrap()], 4)["error"]["code"],
        "CONFLICT"
    );
    let overlapping = fixture.json(
        &[
            "root",
            "add",
            "--source",
            source.as_str().unwrap(),
            "--name",
            "Films",
            "--path",
            "films",
        ],
        0,
    );
    assert_eq!(overlapping["revision"], 8);
    let stale = edit_plan(&fixture, "root", 7, root.clone(), json!({"name":"Stale"}));
    assert_eq!(
        fixture.json(&["root", "plan", "--file", stale.to_str().unwrap()], 4)["error"]["code"],
        "CONFLICT"
    );
    let overlap = edit_plan(&fixture, "root", 8, root.clone(), json!({"path":"/"}));
    assert_eq!(
        fixture.json(&["root", "plan", "--file", overlap.to_str().unwrap()], 4)["error"]["code"],
        "CONFLICT"
    );

    fs::write(media.join("shows/example.mkv"), b"fixture").unwrap();
    fixture.json(&["library", "scan", "--root", &root.to_string()], 0);
    let retained = edit_plan(&fixture, "root", 9, root.clone(), json!({"type":"movie"}));
    assert_eq!(
        fixture.json(&["root", "plan", "--file", retained.to_str().unwrap()], 4)["error"]["code"],
        "CONFLICT"
    );
    assert_eq!(
        fixture
            .db()
            .query_row("SELECT count(*) FROM resources", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[cfg(windows)]
#[test]
fn windows_pipe_test_host() {
    use std::os::windows::ffi::OsStrExt;

    let Some(root) = std::env::var_os("STREAMPATH_BRIDGE_TEST_ROOT") else {
        return;
    };
    let units: Vec<_> = root.encode_wide().collect();
    assert_eq!(
        unsafe { streampath_cli::streampath_cli_claim(units.as_ptr(), units.len()) },
        1
    );
    assert_eq!(streampath_cli::streampath_cli_start(), 1);
    let dir = PathBuf::from(root).join(".streampath-cli");
    fs::write(dir.join("bridge-ready"), b"ready").unwrap();
    let mut config_locked = false;
    while !dir.join("bridge-stop").is_file() {
        let revision = streampath_cli::streampath_cli_revision();
        if revision > 0 {
            fs::write(dir.join(format!("bridge-revision-{revision}")), b"ready").unwrap();
        }
        let config_revision = streampath_cli::streampath_cli_config_revision();
        if config_revision > 0 {
            fs::write(
                dir.join(format!("bridge-config-revision-{config_revision}")),
                b"ready",
            )
            .unwrap();
        }
        let hold = dir.join("bridge-hold-config").is_file();
        if hold && !config_locked && streampath_cli::streampath_cli_begin_config() == 1 {
            config_locked = true;
            fs::write(dir.join("bridge-has-config"), b"ready").unwrap();
        } else if !hold && config_locked {
            config_locked = false;
            streampath_cli::streampath_cli_end_config();
            fs::write(dir.join("bridge-released-config"), b"ready").unwrap();
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

#[cfg(windows)]
#[test]
fn gui_owned_writes_share_history_signal_revisions_and_respect_the_config_gate() {
    use std::{
        process::Child,
        thread,
        time::{Duration, Instant},
    };

    struct Host(Child);
    impl Drop for Host {
        fn drop(&mut self) {
            if self.0.try_wait().ok().flatten().is_none() {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }
    }
    fn wait_for(path: &Path, child: &mut Child) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !path.is_file() {
            assert!(child.try_wait().unwrap().is_none(), "bridge host exited");
            assert!(Instant::now() < deadline, "timed out waiting for {path:?}");
            thread::sleep(Duration::from_millis(50));
        }
    }
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let dir = fixture.root.join(".streampath-cli");
    let mut host = Host(
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "windows_pipe_test_host"])
            .env("STREAMPATH_BRIDGE_TEST_ROOT", &fixture.root)
            .spawn()
            .unwrap(),
    );
    wait_for(&dir.join("bridge-ready"), &mut host.0);
    let draft = fixture.document("online.json", create_plan(0));
    let plan = fixture.plan(&draft);
    let id = plan["planId"].as_str().unwrap();
    let request = "6c16a630-0adc-48ff-af5f-dcbebcdb135d";
    let committed = fixture.json(&["--request-id", request, "plan", "apply", id], 0);
    assert_eq!(committed["guiSync"]["state"], "pending");
    assert_eq!(committed["revision"], 1);
    wait_for(&dir.join("bridge-revision-1"), &mut host.0);
    let retrieval = fixture.json(&["request", "get", request], 0);
    assert_eq!(retrieval["data"]["commitId"], committed["commitId"]);
    assert_eq!(
        fixture.json(&["--request-id", request, "plan", "apply", id], 0),
        committed
    );
    let list = fixture.json(&["playlist", "list"], 0);
    assert_eq!(list["data"]["items"][0]["name"], "剧情观看顺序");
    assert_eq!(list["data"]["items"][0]["itemCount"], 3);

    let reverse = fixture.json(
        &["history", "revert", committed["commitId"].as_str().unwrap()],
        0,
    );
    let inverse = reverse["data"]["planId"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "apply", inverse], 7)["error"]["code"],
        "CONFIRMATION_REQUIRED"
    );
    let digest = reverse["data"]["confirmationDigest"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "apply", inverse, "--confirm", digest], 0)["revision"],
        2
    );
    wait_for(&dir.join("bridge-revision-2"), &mut host.0);
    assert_eq!(
        fixture.json(&["playlist", "list"], 0)["data"]["items"],
        json!([])
    );

    let config = fixture.document(
        "online-config.json",
        json!({
            "schemaVersion":1,"kind":"config.update","baseRevision":2,
            "payload":{"changes":[{"key":"language","value":"ja"}]}
        }),
    );
    let plan = fixture.json(&["config", "plan", "--file", config.to_str().unwrap()], 0);
    let plan_id = plan["data"]["planId"].as_str().unwrap();
    fs::write(dir.join("bridge-hold-config"), b"hold").unwrap();
    wait_for(&dir.join("bridge-has-config"), &mut host.0);
    assert_eq!(
        fixture.json(&["plan", "apply", plan_id], 5)["error"]["code"],
        "DATA_BUSY"
    );
    fs::remove_file(dir.join("bridge-hold-config")).unwrap();
    wait_for(&dir.join("bridge-released-config"), &mut host.0);
    assert_eq!(fixture.json(&["plan", "apply", plan_id], 0)["revision"], 3);
    wait_for(&dir.join("bridge-config-revision-3"), &mut host.0);
    assert_eq!(
        fixture.json(&["config", "get", "language"], 0)["data"]["value"],
        "ja"
    );

    let media = fixture.base.join("动画 テスト");
    fs::create_dir(&media).unwrap();
    fs::write(media.join("第三话.mkv"), b"fixture").unwrap();
    let source = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "local",
            "--name",
            "Fixture",
            "--path",
            media.to_str().unwrap(),
        ],
        0,
    );
    wait_for(&dir.join("bridge-config-revision-4"), &mut host.0);
    let added = fixture.json(
        &[
            "root",
            "add",
            "--source",
            source["data"]["id"].as_str().unwrap(),
            "--path",
            "/",
            "--name",
            "Fixture",
        ],
        0,
    );
    let root = added["data"]["id"].as_i64().unwrap().to_string();
    let accepted = fixture.json(&["library", "scan", "--root", &root], 0);
    assert_eq!(accepted["status"], "accepted");
    let job = accepted["data"]["jobId"].as_str().unwrap();
    let result = fixture.json(&["task", "wait", job], 0);
    assert_eq!(result["data"]["result"]["files"], 1);
    wait_for(&dir.join("bridge-revision-6"), &mut host.0);

    // 使用一次性档案验证在线凭据、回执脱敏及清理。
    use std::{io::Write, process::Stdio};
    let remote = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "webdav",
            "--name",
            "One-time fixture",
            "--url",
            "http://127.0.0.1:1/",
            "--username",
            "test",
        ],
        0,
    );
    let source = remote["data"]["id"].as_str().unwrap();
    struct DeleteCredential(String);
    impl Drop for DeleteCredential {
        fn drop(&mut self) {
            let _ = Command::new("cmdkey.exe")
                .arg(format!("/delete:StreamPath/server-profile/{}", self.0))
                .output();
        }
    }
    let _cleanup = DeleteCredential(source.to_owned());
    let mut process = Command::new(env!("CARGO_BIN_EXE_stream-path"))
        .args([
            "--data-dir",
            fixture.root.to_str().unwrap(),
            "--json",
            "secret",
            "set",
            "--source",
            source,
            "--stdin",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let password = b"one-time-fixture-secret";
    process.stdin.take().unwrap().write_all(password).unwrap();
    let output = process.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout)
    );
    let response: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(response["guiSync"]["state"], "pending");
    wait_for(&dir.join("bridge-config-revision-8"), &mut host.0);
    let receipt = fixture.json(
        &["request", "get", response["requestId"].as_str().unwrap()],
        0,
    );
    assert!(
        !receipt
            .to_string()
            .contains(std::str::from_utf8(password).unwrap())
    );
    assert_eq!(
        fixture.json(&["secret", "status", "--source", source], 0)["data"]["exists"],
        true
    );

    let edit = edit_plan(
        &fixture,
        "source",
        8,
        json!(source),
        json!({"name":"在线配置"}),
    );
    let plan = fixture.json(&["source", "plan", "--file", edit.to_str().unwrap()], 0);
    let result = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(result["guiSync"]["state"], "pending");
    wait_for(&dir.join("bridge-config-revision-9"), &mut host.0);
    let rename = edit_plan(
        &fixture,
        "root",
        9,
        json!(root.parse::<i64>().unwrap()),
        json!({"name":"在线扫描根"}),
    );
    let plan = fixture.json(&["root", "plan", "--file", rename.to_str().unwrap()], 0);
    let result = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(result["revision"], 10);
    wait_for(&dir.join("bridge-revision-10"), &mut host.0);
    let disable = edit_plan(
        &fixture,
        "source",
        10,
        json!(source),
        json!({"enabled":false}),
    );
    let plan = fixture.json(&["source", "plan", "--file", disable.to_str().unwrap()], 0);
    assert_eq!(plan["data"]["impact"]["requiresOffline"], true);
    assert_eq!(
        fixture.json(
            &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
            5
        )["error"]["code"],
        "DATA_BUSY"
    );

    let checkpoint = fixture.json(&["history", "checkpoint", "--name", "online"], 0);
    assert_eq!(checkpoint["revision"], 10);
    let archive = fixture.base.join("在线备份.zip");
    let archive = archive.to_str().unwrap();
    fs::write(dir.join("bridge-hold-config"), b"hold").unwrap();
    wait_for(&dir.join("bridge-has-config"), &mut host.0);
    assert_eq!(
        fixture.json(&["backup", "create", "--file", archive], 5)["error"]["code"],
        "DATA_BUSY"
    );
    assert!(!Path::new(archive).exists());
    fs::remove_file(dir.join("bridge-hold-config")).unwrap();
    let db = fixture.db();
    db.execute_batch("BEGIN IMMEDIATE; UPDATE catalog_roots SET display_name='Uncommitted'")
        .unwrap();
    let snapshot = fixture.json(&["backup", "create", "--file", archive], 0);
    db.execute_batch("ROLLBACK").unwrap();
    assert_eq!(snapshot["revision"], 10);
    assert_eq!(
        fixture.json(&["backup", "verify", archive], 0)["data"]["verified"],
        true
    );
    let mut zip = zip::ZipArchive::new(fs::File::open(archive).unwrap()).unwrap();
    let mut config = String::new();
    use std::io::Read;
    zip.by_name("config.json")
        .unwrap()
        .read_to_string(&mut config)
        .unwrap();
    assert!(config.contains("在线配置"));
    assert!(!config.contains(std::str::from_utf8(password).unwrap()));
    let catalog = fixture.base.join("snapshot.db");
    std::io::copy(
        &mut zip.by_name("catalog.db").unwrap(),
        &mut fs::File::create(&catalog).unwrap(),
    )
    .unwrap();
    let copied = Connection::open(catalog).unwrap();
    assert_eq!(
        copied
            .query_row(
                "SELECT display_name FROM catalog_roots WHERE id=?",
                [root.parse::<i64>().unwrap()],
                |row| row.get::<_, String>(0)
            )
            .unwrap(),
        "在线扫描根"
    );
    review_fixture(&fixture);
    let plan = review_plan(&fixture, 10, &[1, 3]);
    let plan = fixture.json(&["metadata", "plan", "--file", plan.to_str().unwrap()], 0);
    let result = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(result["guiSync"]["state"], "pending");
    wait_for(&dir.join("bridge-revision-11"), &mut host.0);
    assert_eq!(result["data"]["resources"][0]["bindingOrigin"], "manual");

    fs::write(dir.join("bridge-stop"), b"stop").unwrap();
    assert!(host.0.wait().unwrap().success());
}

#[test]
fn independent_playlist_lifecycle_preserves_order_and_revision() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let payload = fixture.document("create.json", create_plan(0));
    let preview = fixture.json(
        &[
            "playlist",
            "plan",
            "--dry-run",
            "--file",
            payload.to_str().unwrap(),
        ],
        0,
    );
    assert_eq!(preview["status"], "validated");
    assert_eq!(preview["data"]["impact"]["after"]["itemCount"], 3);
    let pending: i64 = fixture
        .db()
        .query_row("SELECT COUNT(*) FROM cli_plans", [], |r| r.get(0))
        .unwrap();
    assert_eq!(pending, 0);

    let plan = fixture.plan(&payload);
    let plan_id = plan["planId"].as_str().unwrap();
    let request = "37ef31f3-f6e2-4eb6-8de9-f147394290ac";
    let apply = fixture.json(&["--request-id", request, "plan", "apply", plan_id], 0);
    assert_eq!(apply["revision"], 1);
    assert_eq!(apply["status"], "committed");
    assert_eq!(
        apply,
        fixture.json(&["--request-id", request, "plan", "apply", plan_id], 0)
    );
    let commit = apply["commitId"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["request", "get", request], 0)["data"]["commitId"],
        commit
    );

    let id = apply["data"]["playlistId"].as_str().unwrap();
    let exported = fixture.base.join("exported.json");
    let target = exported.to_str().unwrap();
    assert_eq!(
        fixture.json(&["playlist", "export", id, "--file", target], 0)["data"]["itemCount"],
        3
    );
    assert_eq!(
        fixture.json(&["playlist", "export", id, "--file", target], 4)["error"]["code"],
        "CONFLICT"
    );
    let saved: Value = serde_json::from_slice(&fs::read(&exported).unwrap()).unwrap();
    assert_eq!(saved["payload"]["items"][0]["episode"], 1);
    assert_eq!(saved["payload"]["items"][1]["kind"], "movie");
    assert_eq!(saved["payload"]["items"][2]["note"], "OVA");
    assert_eq!(
        fixture.json(&["playlist", "plan", "--file", target, "--dry-run"], 0)["status"],
        "validated"
    );
    let first = fixture.json(&["playlist", "get", id, "--limit", "1"], 0);
    assert_eq!(first["data"]["items"][0]["episode"], 1);
    let cursor = first["data"]["page"]["nextCursor"].as_str().unwrap();
    let second = fixture.json(
        &["playlist", "get", id, "--limit", "1", "--cursor", cursor],
        0,
    );
    assert_eq!(second["data"]["items"][0]["workIdentity"], "tmdb:movie:999");
    let all = fixture.json(&["playlist", "get", id], 0);
    assert!(
        all["data"]["items"][2]["pinnedPath"]
            .as_str()
            .unwrap()
            .ends_with("特典.mkv")
    );
    let text = fixture.run(&["playlist", "list", "--output", "table"]);
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(text.contains("Name") && text.contains("剧情观看顺序") && text.contains("动画 テスト"));

    let reverse = fixture.json(&["history", "revert", commit], 0);
    let reverse_id = reverse["data"]["planId"].as_str().unwrap();
    let hash = reverse["data"]["confirmationDigest"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "apply", reverse_id], 7)["error"]["code"],
        "CONFIRMATION_REQUIRED"
    );
    let outcome = fixture.json(&["plan", "apply", reverse_id, "--confirm", hash], 0);
    assert_eq!(outcome["revision"], 2);
    assert!(outcome["data"]["deleted"].as_bool().unwrap());
    assert_eq!(
        fixture.json(&["playlist", "list"], 0)["data"]["items"],
        json!([])
    );
    assert_eq!(
        fixture.json(&["history", "log"], 0)["data"]["items"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
}

#[test]
fn episode_and_relation_queries_use_catalog_identity_and_direction() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    fixture.db().execute(
        "INSERT INTO film_relation_edges(first_identity,second_identity,type) VALUES ('tmdb:movie:999','tmdb:tv:123','sequel')",
        [],
    ).unwrap();
    let first = fixture.json(&["episode", "list", "tmdb:tv:123", "--limit", "1"], 0);
    assert_eq!(first["data"]["items"][0]["special"], true);
    assert_eq!(first["data"]["items"][0]["availableVersions"], 1);
    let cursor = first["data"]["page"]["nextCursor"].as_str().unwrap();
    let next = fixture.json(
        &[
            "episode",
            "list",
            "tmdb:tv:123",
            "--limit",
            "1",
            "--cursor",
            cursor,
        ],
        0,
    );
    assert_eq!(next["data"]["items"][0]["season"], 1);
    assert_eq!(next["data"]["items"][0]["availableVersions"], 2);
    let local = fixture.json(
        &["episode", "list", "tmdb:tv:123", "--source", "local:sample"],
        0,
    );
    assert_eq!(local["data"]["items"][1]["availableVersions"], 1);
    let links = fixture.json(&["relation", "list", "tmdb:tv:123"], 0);
    assert_eq!(links["data"]["items"][0]["kind"], "prequel");
    assert_eq!(links["data"]["items"][0]["identity"], "tmdb:movie:999");
    let missing = fixture.json(&["relation", "list", "tmdb:tv:124"], 3);
    assert_eq!(missing["error"]["code"], "NOT_FOUND");
}

#[test]
fn cross_source_and_stale_plans_fail_without_side_effects() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let mut bad = create_plan(0);
    bad["payload"]["items"][0] = json!({"kind":"resource","rootId":2,"resourceId":3});
    let file = fixture.document("wrong-source.json", bad);
    assert_eq!(
        fixture.json(&["playlist", "plan", "--file", file.to_str().unwrap()], 4)["error"]["code"],
        "SOURCE_MISMATCH"
    );
    let first = fixture.document("first.json", create_plan(0));
    let one = fixture.plan(&first);
    let two = fixture.plan(&first);
    fixture.json(&["plan", "apply", one["planId"].as_str().unwrap()], 0);
    assert_eq!(
        fixture.json(&["plan", "apply", two["planId"].as_str().unwrap()], 4)["error"]["code"],
        "CONFLICT"
    );
    assert_eq!(
        fixture.json(&["playlist", "list"], 0)["data"]["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn root_lock_prevents_writes_and_cli_refuses_future_schema() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let file = fixture.document("create.json", create_plan(0));
    let owner = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(fixture.root.join(".streampath-cli").join("owner.lock"))
        .unwrap();
    owner.try_lock().unwrap();
    assert_eq!(
        fixture.json(&["playlist", "plan", "--file", file.to_str().unwrap()], 5)["error"]["code"],
        "DATA_BUSY"
    );
    drop(owner);
    let db = fixture.db();
    db.pragma_update(None, "user_version", 21).unwrap();
    assert_eq!(
        fixture.json(&["playlist", "list"], 8)["error"]["code"],
        "INCOMPATIBLE_SCHEMA"
    );
}

#[test]
fn missing_root_and_alias_outputs() {
    let fixture = Fixture::new();
    let lookup = fixture.json(&["playlist", "list"], 3);
    assert_eq!(lookup["error"]["code"], "DATA_ROOT_NOT_FOUND");
    assert!(!fixture.root.exists());
    let args = [
        "--request-id",
        "30459b04-d15d-4673-8c14-ea4027211538",
        "app",
        "version",
        "--output",
        "json",
    ];
    let run = |binary| Command::new(binary).args(args).output().unwrap();
    let a = run(env!("CARGO_BIN_EXE_stream-path"));
    let b = run(env!("CARGO_BIN_EXE_spc"));
    assert_eq!(a.stdout, b.stdout);
    assert!(a.status.success() && b.status.success());
    let raw = fixture.run(&["completion", "powershell"]);
    assert!(raw.status.success());
    let script = String::from_utf8(raw.stdout).unwrap();
    assert!(script.contains("Register-ArgumentCompleter"));
    assert!(script.contains("-CommandName 'stream-path','spc'"));
    assert_eq!(
        fixture.json(&["completion", "powershell"], 0)["data"]["script"],
        script
    );
}

#[cfg(all(windows, feature = "shared-cli"))]
#[test]
fn packaged_launcher_only_loads_its_adjacent_library() {
    let fixture = Fixture::new();
    let built = Path::new(env!("CARGO_BIN_EXE_spc"));
    let library = built.with_file_name("streampath_cli.dll");
    let launcher = fixture.base.join("spc.exe");
    fs::copy(built, &launcher).unwrap();
    let run = || {
        Command::new(&launcher)
            .current_dir(built.parent().unwrap())
            .arg("--version")
            .output()
            .unwrap()
    };
    let missing = run();
    assert_eq!(missing.status.code(), Some(8));
    assert!(String::from_utf8_lossy(&missing.stderr).contains("streampath_cli.dll"));

    fs::copy(library, fixture.base.join("streampath_cli.dll")).unwrap();
    let paired = run();
    assert!(paired.status.success());
    assert!(String::from_utf8_lossy(&paired.stdout).contains(env!("CARGO_PKG_VERSION")));
}

#[test]
fn webdav_scan_cancellation_preserves_catalog_and_resume_uses_the_same_job() {
    use std::{
        io::{BufRead, BufReader, Read, Write},
        net::{TcpListener, TcpStream},
        process::Stdio,
        thread,
        time::{Duration, Instant},
    };

    fn receive(listener: &TcpListener) -> TcpStream {
        let deadline = Instant::now() + Duration::from_secs(10);
        let stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(Instant::now() < deadline, "missing WebDAV scan request");
                    thread::sleep(Duration::from_millis(20));
                }
                Err(error) => panic!("{error}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut reader = BufReader::new(&stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(line.starts_with("PROPFIND /dav/ "));
        let mut length = 0;
        loop {
            line.clear();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if line == "\r\n" {
                break;
            }
            if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                length = value.trim().parse().unwrap();
            }
        }
        reader.read_exact(&mut vec![0; length]).unwrap();
        stream
    }

    fn respond(mut stream: TcpStream) {
        let body = r#"<d:multistatus xmlns:d="DAV:">
          <d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>/dav/E01.mkv</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        </d:multistatus>"#;
        write!(
            stream,
            "HTTP/1.1 207 Multi-Status\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    }

    let fixture = Fixture::new();
    fixture.init();
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    server.set_nonblocking(true).unwrap();
    let url = format!("http://{}/dav/", server.local_addr().unwrap());
    let source = fixture.json(
        &[
            "source", "add", "--type", "webdav", "--name", "Fixture", "--url", &url,
        ],
        0,
    );
    let source = source["data"]["id"].as_str().unwrap();
    fixture.json(
        &[
            "root", "add", "--source", source, "--name", "TV", "--path", "/", "--type", "tv",
        ],
        0,
    );
    let job = "5c586483-17f9-4f6c-a2c2-70e1cb04e5b9";
    let child = Command::new(env!("CARGO_BIN_EXE_stream-path"))
        .args([
            "--data-dir",
            fixture.root.to_str().unwrap(),
            "--request-id",
            job,
            "--timeout",
            "20",
            "library",
            "scan",
            "--root",
            "1",
            "--json",
        ])
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let stream = receive(&server);
    assert_eq!(
        fixture.json(&["task", "get", job], 0)["data"]["state"],
        "running"
    );
    assert_eq!(
        fixture.json(&["task", "cancel", job], 0)["status"],
        "accepted"
    );
    respond(stream);
    let result = child.wait_with_output().unwrap();
    assert_eq!(result.status.code(), Some(10));
    assert_eq!(
        fixture.json(&["task", "get", job], 0)["data"]["state"],
        "cancelled"
    );
    assert_eq!(
        fixture.json(&["library", "pending"], 0)["data"]["items"],
        json!([])
    );

    let worker = thread::spawn(move || respond(receive(&server)));
    let resumed = fixture.json(&["task", "resume", job], 0);
    worker.join().unwrap();
    assert_eq!(resumed["data"]["jobId"], job);
    assert_eq!(resumed["data"]["generation"], 1);
    assert_eq!(
        fixture.json(&["task", "wait", job], 0)["data"]["state"],
        "completed"
    );
    assert_eq!(
        fixture.json(&["library", "pending"], 0)["data"]["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn configured_local_scan_changes_only_on_complete_inventory() {
    let fixture = Fixture::new();
    fixture.init();
    let media = fixture.base.join("动画 テスト");
    fs::create_dir_all(media.join("Disc").join("BDMV")).unwrap();
    fs::create_dir_all(media.join("scans")).unwrap();
    fs::write(media.join("第01話.mkv"), b"test").unwrap();
    fs::write(media.join("scans").join("ignored.mkv"), b"test").unwrap();
    fs::write(media.join("plain.txt"), b"test").unwrap();
    let result = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "local",
            "--path",
            media.to_str().unwrap(),
            "--name",
            "本地",
        ],
        0,
    );
    let source = result["data"]["id"].as_str().unwrap();
    assert!(source.starts_with("local:"));
    assert_eq!(
        fixture.json(&["source", "test", source], 0)["data"]["status"],
        "accessible"
    );
    let result = fixture.json(
        &[
            "root",
            "add",
            "--source",
            source,
            "--path",
            "",
            "--name",
            "主目录",
        ],
        0,
    );
    let id = result["data"]["id"].as_i64().unwrap().to_string();
    let first = fixture.json(&["library", "scan", "--root", &id, "--wait"], 0);
    assert_eq!(first["data"]["files"], 2);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        2
    );

    let moved = fixture.base.join("暂存");
    fs::rename(&media, &moved).unwrap();
    fixture.json(&["library", "scan", "--root", &id], 3);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        2
    );
    fs::rename(&moved, &media).unwrap();
    fs::remove_file(media.join("第01話.mkv")).unwrap();
    let result = fixture.json(&["library", "scan", "--root", &id], 0);
    assert_eq!(result["data"]["newlyMissing"], 1);
    assert_eq!(
        fixture.json(&["library", "stats"], 0)["data"]["available"],
        1
    );
}

#[test]
fn configuration_recovery_restores_uncommitted_file_and_finishes_recorded_commit() {
    let fixture = Fixture::new();
    fixture.init();
    let config = fixture.root.join("config").join("stream_path_config.json");
    let journal = fixture.root.join(".streampath-cli").join("recovery.json");
    let marker = fixture.root.join(".streampath-cli").join("instance.json");
    let instance: Value = serde_json::from_slice(&fs::read(marker).unwrap()).unwrap();
    let before = fs::read_to_string(&config).unwrap();
    let mut dirty: Value = serde_json::from_str(&before).unwrap();
    dirty["language"] = json!("ja");
    let dirty = dirty.to_string();
    let draft = json!({"version":1,"root_id":instance["rootId"],
        "commit_id":"98d4f500-4695-49ff-9c19-0487ae8cc511",
        "request_id":"0982fe84-738f-4f89-a1f6-595aeb983ce2","input_hash":"fixture",
        "before":before,"after":dirty});
    fs::write(&journal, draft.to_string()).unwrap();
    fs::write(&config, &dirty).unwrap();
    assert_eq!(
        fixture.json(&["config", "get", "language"], 9)["error"]["code"],
        "RECOVERY_REQUIRED"
    );
    assert_eq!(
        fixture.json(&["recover", "check"], 0)["data"]["action"],
        "rollback"
    );
    fixture.json(&["recover", "run"], 0);
    assert_eq!(fs::read_to_string(&config).unwrap(), before);

    let media = fixture.base.join("media");
    fs::create_dir(&media).unwrap();
    let result = fixture.json(
        &[
            "source",
            "add",
            "--type",
            "local",
            "--path",
            media.to_str().unwrap(),
            "--name",
            "Fixture",
        ],
        0,
    );
    let after = fs::read_to_string(&config).unwrap();
    let input_hash: String = fixture
        .db()
        .query_row(
            "SELECT input_hash FROM cli_commits WHERE request_id=?",
            [result["requestId"].as_str().unwrap()],
            |row| row.get(0),
        )
        .unwrap();
    let draft = json!({"version":1,"root_id":instance["rootId"],"commit_id":result["commitId"],
        "request_id":result["requestId"],"input_hash":input_hash,"before":before,"after":after});
    fs::write(&config, &before).unwrap();
    fs::write(&journal, draft.to_string()).unwrap();
    assert_eq!(
        fixture.json(&["recover", "check"], 0)["data"]["action"],
        "commit"
    );
    fixture.json(&["recover", "run"], 0);
    assert_eq!(fs::read_to_string(&config).unwrap(), after);
    assert!(!journal.exists());
}

#[test]
fn manual_metadata_and_verified_backup_are_readable() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    fixture.db().execute(
        "INSERT INTO resources (id,root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,created_at)
         VALUES (10,1,'Shows/自制.mkv','shows/自制.mkv','Shows','自制.mkv','video',1,0)",[]
    ).unwrap();
    let head = fixture.json(&["history", "status"], 0)["revision"]
        .as_i64()
        .unwrap();
    let plan=fixture.document("manual.json",json!({
        "schemaVersion":1,"kind":"metadata.manual-create","baseRevision":head,
        "payload":{"type":"tv","title":"手工建档 テスト","year":2024,"overview":"Fixture overview",
            "seasons":[{"season":1,"episodes":[{"episode":1,"name":"第01話"}]}],
            "resources":[{"rootId":1,"sourceId":"local:sample","resourceId":10,"season":1,"episode":1}]
        }
    }));
    let file = plan.to_str().unwrap();
    let preview = fixture.json(
        &["metadata", "manual-create", "--file", file, "--dry-run"],
        0,
    );
    assert_eq!(preview["status"], "validated");
    assert_eq!(preview["revision"], head);
    let change = fixture.json(&["metadata", "manual-create", "--file", file], 0);
    let identity = change["data"]["identity"].as_str().unwrap();
    assert!(identity.starts_with("manual:"));
    assert_eq!(
        fixture.json(&["library", "get", identity], 0)["data"]["title"],
        "手工建档 テスト"
    );
    assert_eq!(
        fixture.json(&["resource", "list", identity], 0)["data"]["items"][0]["episode"],
        1
    );

    let backup = fixture.base.join("backup.zip");
    let output = backup.to_str().unwrap();
    let made = fixture.json(&["backup", "create", "--file", output], 0);
    assert_eq!(made["revision"], head + 1);
    let checked = fixture.json(&["backup", "verify", output], 0);
    assert_eq!(checked["revision"], head + 1);
    assert_eq!(checked["data"]["verified"], true);
    fixture.json(&["backup", "create", "--file", output], 4);

    let bad = fixture.base.join("bad.zip");
    let mut raw = fs::read(backup).unwrap();
    fs::write(&bad, &raw[..raw.len() - 24]).unwrap();
    assert_eq!(
        fixture.json(&["backup", "verify", bad.to_str().unwrap()], 9)["error"]["code"],
        "INTEGRITY_ERROR"
    );
    let manifest_key = b"formatVersion";
    let offset = raw
        .windows(manifest_key.len())
        .position(|chunk| chunk == manifest_key)
        .unwrap();
    raw[offset] ^= 1;
    fs::write(&bad, &raw).unwrap();
    assert_eq!(
        fixture.json(&["backup", "verify", bad.to_str().unwrap()], 9)["error"]["code"],
        "INTEGRITY_ERROR"
    );
}

#[test]
fn configuration_plan_applies_whitelisted_fields_and_can_revert() {
    let fixture = Fixture::new();
    fixture.init();
    let draft=fixture.document("settings.json",json!({
        "schemaVersion":1,"kind":"config.update","baseRevision":0,
        "payload":{"changes":[{"key":"language","value":"ja"},{"key":"appearance.accentColor","value":"#bb4466"}]}
    }));
    let file = draft.to_str().unwrap();
    let dry = fixture.json(&["config", "plan", "--file", file, "--dry-run"], 0);
    assert_eq!(dry["status"], "validated");
    let current = fixture.json(&["config", "get", "language"], 0);
    assert_eq!(current["data"]["value"], "zh-CN");
    let plan = fixture.json(&["config", "plan", "--file", file], 0);
    let receipt = fixture.json(
        &["plan", "apply", plan["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(
        fixture.json(&["config", "get", "language"], 0)["data"]["value"],
        "ja"
    );
    assert_eq!(
        fixture.json(&["config", "get", "appearance.accentColor"], 0)["data"]["value"],
        "#BB4466"
    );
    let inverse = fixture.json(
        &["history", "revert", receipt["commitId"].as_str().unwrap()],
        0,
    );
    fixture.json(
        &["plan", "apply", inverse["data"]["planId"].as_str().unwrap()],
        0,
    );
    assert_eq!(
        fixture.json(&["config", "get", "language"], 0)["data"]["value"],
        "zh-CN"
    );
}

#[test]
fn manual_movie_can_be_used_as_a_logical_entry_without_including_known_extras() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    fixture.db().execute_batch(
        "INSERT INTO resources (id,root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,created_at,extra_status)
         VALUES (10,1,'Shows/Main.mkv','shows/main.mkv','Shows','Main.mkv','video',1,0,'unknown'),
                (11,1,'Shows/Extra.mkv','shows/extra.mkv','Shows','Extra.mkv','video',1,0,'extra');"
    ).unwrap();
    let current = fixture.json(&["history", "status"], 0)["revision"].clone();
    let plan = fixture.document(
        "movie.json",
        json!({
            "schemaVersion":1,"kind":"metadata.manual-create","baseRevision":current,
            "payload":{"type":"movie","title":"Manual movie","resources":[
                {"rootId":1,"sourceId":"local:sample","resourceId":10},
                {"rootId":1,"sourceId":"local:sample","resourceId":11}
            ]}
        }),
    );
    let work = fixture.json(
        &[
            "metadata",
            "manual-create",
            "--file",
            plan.to_str().unwrap(),
        ],
        0,
    );
    let draft = fixture.document(
        "playlist.json",
        json!({
            "schemaVersion":1,"kind":"playlist.create","baseRevision":work["revision"],
            "payload":{"name":"Movie","sourceId":"local:sample","items":[
                {"kind":"movie","workIdentity":work["data"]["identity"]}
            ]}
        }),
    );
    let plan = fixture.plan(&draft);
    let applied = fixture.json(&["plan", "apply", plan["planId"].as_str().unwrap()], 0);
    let playlist = fixture.json(
        &[
            "playlist",
            "get",
            applied["data"]["playlistId"].as_str().unwrap(),
        ],
        0,
    );
    assert_eq!(playlist["data"]["items"][0]["versionCount"], 1);
    let classification: Vec<String> = fixture
        .db()
        .prepare("SELECT extra_status FROM resources WHERE id IN (10,11) ORDER BY id")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    assert_eq!(classification, ["non_extra", "extra"]);
}

#[test]
fn disaster_restore_preserves_history_and_restores_catalog_and_configuration() {
    let fixture = Fixture::new();
    fixture.init();
    fixture.seed();
    let archive = fixture.base.join("before.zip");
    let file = archive.to_str().unwrap();
    fixture.json(&["backup", "create", "--file", file], 0);

    let db = fixture.db();
    db.execute("UPDATE works SET title='Changed title' WHERE id=1", [])
        .unwrap();
    drop(db);
    let before = fixture.json(&["history", "status"], 0)["revision"]
        .as_i64()
        .unwrap();
    let settings = fixture.document(
        "change-settings.json",
        json!({
            "schemaVersion":1,"kind":"config.update","baseRevision":before,
            "payload":{"changes":[{"key":"language","value":"ja"}]}
        }),
    );
    let prepared = fixture.json(&["config", "plan", "--file", settings.to_str().unwrap()], 0);
    let changed = fixture.json(
        &[
            "plan",
            "apply",
            prepared["data"]["planId"].as_str().unwrap(),
        ],
        0,
    );
    let revision = changed["revision"].as_i64().unwrap();
    let dry = fixture.json(&["backup", "restore", file, "--dry-run"], 0);
    assert_eq!(dry["status"], "validated");
    assert_eq!(
        fixture.json(&["config", "get", "language"], 0)["data"]["value"],
        "ja"
    );

    let plan = fixture.json(&["backup", "restore", file], 0);
    let id = plan["data"]["planId"].as_str().unwrap();
    let confirmation = plan["data"]["confirmationDigest"].as_str().unwrap();
    assert_eq!(
        fixture.json(&["plan", "apply", id], 7)["error"]["code"],
        "CONFIRMATION_REQUIRED"
    );
    let restored = fixture.json(&["plan", "apply", id, "--confirm", confirmation], 0);
    assert_eq!(restored["revision"], revision + 1);
    assert_eq!(
        fixture.json(&["config", "get", "language"], 0)["data"]["value"],
        "zh-CN"
    );
    assert_eq!(
        fixture.json(&["library", "get", "tmdb:tv:123"], 0)["data"]["title"],
        "第01話 テスト"
    );
    assert_eq!(
        fixture.json(
            &["history", "show", changed["commitId"].as_str().unwrap()],
            0
        )["data"]["kind"],
        "config.update"
    );
    assert!(Path::new(restored["data"]["checkpoint"].as_str().unwrap()).is_file());
    assert_eq!(
        fixture.json(&["plan", "apply", id, "--confirm", confirmation], 0)["commitId"],
        restored["commitId"]
    );
}
