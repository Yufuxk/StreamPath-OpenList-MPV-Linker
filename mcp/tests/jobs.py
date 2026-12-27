"""在隔离 GUI、目录和回环 WebDAV 上验收阶段 5 的公开工具。"""

import argparse
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
import threading

from authorization import DECLINE, MODERN, policy, root_lock_is_free
from changes import answer, call, form, start_gui, Wire
from media import MOVIE, SERIES, envelope


class Dav(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path != "/remote/":
            self.send_error(404)
            return
        self.server.arrived.set()
        self.server.release.wait(5)
        body = b'''<d:multistatus xmlns:d="DAV:">
          <d:response><d:href>/remote/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>/remote/TV-E01-DAV.mkv</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>'''
        self.send_response(207)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def edit(client, root, kind, payload, intent="commit", **extra):
    revision = call(client, root, "read_history", query={"view":"status"})["revision"]
    return {"kind":kind,"baseRevision":revision,"payload":payload,"intent":intent,**extra}


def query_job(client, root, job, wait=False):
    query = {"view":"wait" if wait else "get","jobId":job}
    if wait:
        query["seconds"] = 5
    return call(client, root, "get_tasks", query=query)["data"]


def digest_media(base):
    return {str(file):hashlib.sha256(file.read_bytes()).hexdigest() for file in base.rglob("*.mkv") if "portable" not in file.parts}


def verify(payload, gui_release, base, dav):
    cli = payload/"spc.exe"
    server = payload/"streampath-mcp.exe"
    scan_dir = base/"partial-scan-files"
    scan_dir.mkdir()
    for i in range(270):
        (scan_dir/f"part_{i:03}.mkv").write_bytes(b"unmodified synthetic media")
    before_media = None

    def configure(root, sources):
        nonlocal before_media
        source = envelope(cli, root, "source", "add", "--type", "local", "--name", "Partial scan fixture", "--path", scan_dir)["data"]["id"]
        scan = envelope(cli, root, "root", "add", "--source", source, "--name", "Partial scan fixture", "--path", "/")["data"]["id"]
        sources["partial"] = {"sourceId":source,"rootId":scan}
        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
            db.execute("UPDATE resources SET binding_origin='search',review_required=1 WHERE id=2")
            db.commit()
        before_media = digest_media(base)

    root, sources, env, gui, app = start_gui(payload, gui_release, base, port=dav.server_port, configure=configure)
    record = {"root":str(root),"guiPid":app.pid}
    try:
        with Wire(server, env, base) as client:
            client.open(MODERN)
            policy(cli, root, "balanced", "en")
            favorite = edit(client, root, "favorite", {"works":[{"workIdentity":SERIES,"favorite":True}]})
            assert call(client, root, "edit_organization", **favorite)["status"] == "committed"
            favorites = call(client, root, "inspect_organization", query={"view":"favorites"})["data"]["items"]
            assert SERIES in {item["workIdentity"] for item in favorites}, favorites
            collection = edit(client, root, "collection", {"operation":"put","name":"Stage 5 collection","members":[MOVIE,SERIES]})
            assert call(client, root, "edit_organization", **collection)["status"] == "committed"
            collections = call(client, root, "inspect_organization", query={"view":"collections"})["data"]["items"]
            cid = next(item["collectionId"] for item in collections if item["name"] == "Stage 5 collection")
            deletion = edit(client, root, "collection", {"operation":"delete","id":cid})
            answer(client, root, "edit_organization", form(client, root, "edit_organization", **deletion), DECLINE, "APPROVAL_DECLINED", **deletion)
            assert any(row["collectionId"]==cid for row in call(client, root, "inspect_organization", query={"view":"collections"})["data"]["items"])
            relation = edit(client, root, "relation", {"operations":[{"op":"series.put","name":"Stage 5 guide","members":[MOVIE,SERIES],"order":[SERIES,MOVIE]}]})
            series = answer(client, root, "edit_organization", form(client, root, "edit_organization", **relation), **relation)
            assert series["status"] == "committed"
            confirmed = edit(client, root, "confirm", {"resourceIds":[2]})
            conf = answer(client, root, "edit_metadata", form(client, root, "edit_metadata", **confirmed), **confirmed)
            assert conf["status"] == "committed"
            correction = edit(client, root, "correct", {"workIdentity":MOVIE,"fields":{"title":"Stage 5 corrected"}})
            changed = answer(client, root, "edit_metadata", form(client, root, "edit_metadata", **correction), **correction)
            work = call(client, root, "get_work", workIdentity=MOVIE)["data"]
            assert work["title"] == "Stage 5 corrected", work
            reverse = {"commitId":changed["commitId"],"save":True}
            inverse = answer(client, root, "prepare_revert", form(client, root, "prepare_revert", **reverse), **reverse)
            plan = {"planId":inverse["data"]["planId"]}
            assert answer(client, root, "apply_change", form(client, root, "apply_change", **plan), **plan)["status"] == "committed"
            assert call(client, root, "get_work", workIdentity=MOVIE)["data"]["title"] != work["title"]
            assert digest_media(base) == before_media
            record.update(metadata=changed, inverse=inverse, relation=series)
            print("PASS favorites, collections, relation/series, metadata confirmation and correction with inverse", flush=True)

            policy(cli, root, "high")
            dav.arrived.clear()
            dav.release.clear()
            scan = call(client, root, "start_scan", rootId=sources["remote"]["rootId"])
            assert scan["status"] == "accepted" and dav.arrived.wait(3)
            remote_job = scan["data"]["jobId"]
            short_wait = call(client, root, "get_tasks", query={"view":"wait","jobId":remote_job,"seconds":1})
            assert short_wait["waitExpired"] and short_wait["data"]["state"] == "running", short_wait
            call(client, root, "start_scan", rootId=sources["other"]["rootId"], error="DATA_BUSY")
        with Wire(server, env, base) as client:
            client.open(MODERN)
            assert query_job(client, root, remote_job)["state"] == "running"
            signal = call(client, root, "control_task", action="cancel", jobId=remote_job)
            assert signal["status"] == "accepted" and signal["data"]["state"] == "cancellation_requested"
            dav.release.set()
            cancelled = query_job(client, root, remote_job, True)
            assert cancelled["state"] == "cancelled", cancelled
            policy(cli, root, "balanced")
            resume_args = {"action":"resume","jobId":remote_job}
            answer(client, root, "control_task", form(client, root, "control_task", **resume_args), DECLINE, "APPROVAL_DECLINED", **resume_args)
            assert query_job(client, root, remote_job)["state"] == "cancelled"
            resume = answer(client, root, "control_task", form(client, root, "control_task", **resume_args), **resume_args)
            assert resume["status"] == "accepted" and resume["data"]["jobId"] == remote_job
            remote = query_job(client, root, remote_job, True)
            assert remote["state"] == "completed", remote
            assert any(row["id"]==remote_job for row in call(client,root,"get_tasks",query={"view":"list"})["data"]["items"])
            record.update(remoteTask=remote, cancelSignal=signal)
            print("PASS online job outlives waiting client; busy, safe cancel and same-ID resume over loopback", flush=True)

            policy(cli, root, "high")
            scan_root = sources["partial"]["rootId"]
            with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
                db.executescript("CREATE TRIGGER fail_fixture_batch BEFORE INSERT ON resources WHEN NEW.name='part_256.mkv' BEGIN SELECT RAISE(ABORT,'synthetic second-batch failure'); END;")
            first = call(client, root, "start_scan", rootId=scan_root)
            assert first["status"] == "accepted"
            job = first["data"]["jobId"]
            partial = query_job(client, root, job, True)
            assert partial["state"] == "failed" and partial["result"]["publishedFiles"] == 256, partial
            with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
                db.executescript("DROP TRIGGER fail_fixture_batch;")
            changed_path = scan_dir/"part_new.mkv"
            changed_path.write_bytes(b"inventory changed")
            assert call(client, root, "control_task", action="resume", jobId=job)["status"] == "accepted"
            mismatch = query_job(client, root, job, True)
            assert mismatch["state"] == "failed" and mismatch["error"]["code"] == "CONFLICT", mismatch
            assert mismatch["result"]["publishedFiles"] == 256
            changed_path.unlink()
            assert call(client, root, "control_task", action="resume", jobId=job)["status"] == "accepted"
            whole = query_job(client, root, job, True)
            assert whole["state"] == "completed" and whole["result"]["publishedFiles"] == 270
            assert whole["result"]["generation"] == partial["result"]["generation"]
            later = call(client, root, "start_scan", rootId=scan_root)
            assert query_job(client, root, later["data"]["jobId"], True)["state"] == "completed"
            call(client, root, "prepare_revert", commitId=job, error="CONFLICT")
            last_job = later["data"]["jobId"]
            reverse = {"commitId":last_job,"save":True}
            inverse = answer(client, root, "prepare_revert", form(client, root, "prepare_revert", **reverse), **reverse)
            plan = {"planId":inverse["data"]["planId"]}
            undone = answer(client, root, "apply_change", form(client, root, "apply_change", **plan), **plan)
            assert undone["status"] == "committed" and query_job(client, root, last_job)["result"]["reverted"]
            scrape = call(client, root, "start_scrape", rootId=scan_root, limit=1)
            assert scrape["status"] == "accepted"
            scrape_job = query_job(client, root, scrape["data"]["jobId"], True)
            assert scrape_job["state"] == "completed" and scrape_job["result"]["matched"] == 0, scrape_job
            assert digest_media(base) == before_media
            record.update(partial=partial, inventoryConflict=mismatch, resumed=whole, rollback=undone, scrapeWithoutCandidate=scrape_job)
            print("PASS durable partial batch, changed inventory, same-generation resume, stale and valid inverses, candidate-free scrape", flush=True)

        envelope(cli, root, "app", "stop", "--exe", gui)
        assert app.wait(15) == 0
        with Wire(server, env, base) as client:
            client.open(MODERN)
            source = sources["local"]
            manual = edit(client, root, "manual_create", {"type":"movie","title":"Manual Stage 5","resources":[{"sourceId":source["sourceId"],"rootId":source["rootId"],"resourceId":8}]}, intent="preview")
            assert call(client, root, "edit_metadata", **manual)["status"] == "validated"
            manual.update(intent="commit", mode="offline-exclusive")
            prompt = form(client, root, "edit_metadata", **manual)
            assert root_lock_is_free(root)
            made = answer(client, root, "edit_metadata", prompt, **manual)
            assert made["status"] == "committed" and made["data"]["identity"].startswith("manual:")
            listing = call(client, root, "search_library", title="Manual Stage 5")["data"]["items"]
            assert listing[0]["workIdentity"] == made["data"]["identity"]
            with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
                assert db.execute("SELECT binding_origin FROM resources WHERE id=8").fetchone()[0] == "manual"
            offline = {"rootId":sources["partial"]["rootId"],"mode":"offline-exclusive"}
            prompt = form(client, root, "start_scan", **offline)
            assert root_lock_is_free(root)
            result = answer(client, root, "start_scan", prompt, **offline)
            assert result["status"] == "committed", result
            offline_job = query_job(client, root, result["data"]["jobId"])
            assert offline_job["state"] == "completed" and root_lock_is_free(root)
            assert digest_media(base) == before_media
            call(client, root, "find_metadata", title=" ", error="INVALID_ARGUMENT")
            record.update(manual=made, exclusiveScan=offline_job, mediaHashes=before_media)
            print("PASS manual preview and binding, separate exclusive scan, and unchanged media bytes", flush=True)
    finally:
        dav.release.set()
        if app.poll() is None:
            try:
                envelope(cli, root, "app", "stop", "--exe", gui)
                app.wait(15)
            finally:
                if app.poll() is None:
                    app.kill()
                    app.wait(8)
    return record


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("payload", "gui", "temp-dir", "evidence"):
        parser.add_argument("--"+option, type=Path, required=True)
    args = parser.parse_args()
    base = Path(tempfile.mkdtemp(prefix="mcp-jobs-", dir=args.temp_dir))
    with ThreadingHTTPServer(("127.0.0.1", 0), Dav) as server:
        server.arrived, server.release = threading.Event(), threading.Event()
        server.release.set()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = verify(args.payload.resolve(), args.gui.resolve(), base, server)
            args.evidence.write_text(json.dumps(result, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
        finally:
            server.shutdown()
            thread.join(5)
