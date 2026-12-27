"""通过公开 MCP 工具在隔离目录验收跨来源片单和回执。"""

import argparse
from contextlib import closing
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import uuid

from authorization import ACCEPT, DECLINE, MODERN, Wire, policy, root_lock_is_free, tool, wait_until
from media import MOVIE, SERIES, envelope, setup


def start_gui(payload, gui_release, base, port=1, configure=None):
    cli = payload / "spc.exe"
    root, sources = setup(cli, base, port)
    with closing(sqlite3.connect(root / "library/film_catalog.db")) as db:
        db.execute("UPDATE resources SET extra_origin='manual' WHERE extra_status IN ('non_extra','extra')")
        db.commit()
    if configure is not None:
        configure(root, sources)
    portable = base / "portable"
    shutil.copytree(gui_release, portable, ignore=shutil.ignore_patterns(
        "stream_path_data", "streampath_cli.dll", "streampath-installed"))
    shutil.copyfile(payload / "streampath_cli.dll", portable / "streampath_cli.dll")
    root = root.rename(portable / "stream_path_data")
    assert b"streampath.exe" not in subprocess.check_output(
        ["tasklist", "/FI", "IMAGENAME eq streampath.exe", "/NH"], creationflags=subprocess.CREATE_NO_WINDOW)
    env = dict(os.environ, LOCALAPPDATA=str(base / "localappdata"), NO_PROXY="127.0.0.1,localhost")
    gui = portable / "streampath.exe"
    app = subprocess.Popen([gui], cwd=portable, env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        wait_until(lambda: envelope(cli, root, "app", "status")["data"]["guiProcess"].get("pid") == app.pid)
        wait_until(lambda: not root_lock_is_free(root))
        # 已协调的数据根可能先于桥接管道可用，按实际端点等待。
        marker = json.loads((root / ".streampath-cli/instance.json").read_text(encoding="utf-8"))
        canonical = "\\\\?\\" + str(root.resolve(strict=True))
        route = hashlib.sha256(marker["rootId"].encode() + canonical.encode("utf-16-le")).hexdigest()
        pipe = "\\\\.\\pipe\\StreamPath.Cli.v1." + route
        wait_until(lambda: ctypes.windll.kernel32.WaitNamedPipeW(ctypes.c_wchar_p(pipe), 1))
    except BaseException:
        app.kill()
        app.wait(8)
        raise
    return root, sources, env, gui, app


def snapshot(root):
    db = sqlite3.connect(root / "library/film_catalog.db")
    try:
        return {table: db.execute(f"SELECT * FROM {table} ORDER BY 1").fetchall() for table in (
            "film_playlists", "film_playlist_items", "cli_plans", "cli_commits")}
    finally:
        db.close()


def call(client, root, name, *, error=None, **arguments):
    return tool(client.request("tools/call", name=name, arguments={"dataDir":str(root), **arguments}), error)


def form(client, root, name, **arguments):
    message = client.request("tools/call", name=name, arguments={"dataDir":str(root), **arguments})
    value = message["result"]
    assert value["resultType"] == "input_required", message
    assert str(root) in value["inputRequests"]["userApproval"]["params"]["message"]
    return value


def answer(client, root, name, prompt, response=ACCEPT, error=None, **arguments):
    reply = client.request("tools/call", name=name, arguments={"dataDir":str(root), **arguments},
                           requestState=prompt["requestState"], inputResponses={"userApproval":response})
    return tool(reply, error)


def draft(client, root, kind, **payload):
    status = call(client, root, "read_history", query={"view":"status"})
    return {"kind":kind, "baseRevision":status["revision"], "payload":payload}


def fixture_entries(sources):
    local, other = sources["local"], sources["other"]
    return [
        {"kind":"movie","sourceId":local["sourceId"],"workIdentity":MOVIE},
        {"kind":"episode","sourceId":other["sourceId"],"workIdentity":SERIES,
         "season":1,"episode":1,"versionResourceId":3},
        {"kind":"resource","sourceId":local["sourceId"],"rootId":local["rootId"],"resourceId":4},
    ]


class Playback:
    def __init__(self, mpv, ffmpeg, base):
        video = base / "silent-first.mp4"
        second = base / "silent-next.mp4"
        subprocess.run([ffmpeg, "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                        "testsrc2=size=320x180:rate=20", "-t", "120", "-an", "-c:v", "libx264",
                        "-preset", "ultrafast", video], check=True, timeout=35, creationflags=subprocess.CREATE_NO_WINDOW)
        shutil.copyfile(video, second)
        self.pipe = r"\\.\pipe\StreamPath.Mcp.Queue." + uuid.uuid4().hex
        self.process = subprocess.Popen([mpv, "--no-config", "--no-audio", "--vo=null", "--no-terminal", "--loop-file=inf",
                                         "--input-ipc-server="+self.pipe, video, second], cwd=base,
                                        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                        creationflags=subprocess.CREATE_NO_WINDOW)

    def inspect(self):
        try:
            connection = open(self.pipe, "r+b", buffering=0)
        except (FileNotFoundError, OSError):
            return None
        with connection:
            result = {}
            for i, field in enumerate(("pause", "time-pos", "playlist", "playlist-pos")):
                command = {"command":["get_property",field], "request_id":i}
                connection.write(json.dumps(command).encode()+b"\n")
                while line := connection.readline():
                    message = json.loads(line)
                    if message.get("request_id") == i:
                        if message.get("error") != "success":
                            return None
                        result[field] = message.get("data")
                        break
            return result

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(8)


def verify(payload, gui_release, base, fault_proxy, mpv=None, ffmpeg=None):
    cli, server = payload / "spc.exe", payload / "streampath-mcp.exe"
    root, sources, env, gui, app = start_gui(payload, gui_release, base)
    record = {"root":str(root), "guiPid":app.pid}
    playback = None
    try:
        if mpv and ffmpeg:
            playback = Playback(mpv, ffmpeg, base)
            queue_before = wait_until(playback.inspect)
            assert not queue_before["pause"] and len(queue_before["playlist"]) == 2
        with Wire(server, env, base) as client:
            client.open(MODERN)
            items = fixture_entries(sources)
            change = draft(client, root, "create", name="MCP acceptance playlist", items=items)
            before = snapshot(root)
            preview = call(client, root, "preview_playlist", change=change)
            assert preview["status"] == "validated" and snapshot(root) == before
            committed = call(client, root, "apply_playlist", change=change)
            assert committed["status"] == "committed" and committed["guiSync"]["state"] == "pending"
            pid = committed["data"]["playlistId"]
            rows = committed["readBack"]["data"]["items"]
            assert [row["sourceId"] for row in rows] == [entry["sourceId"] for entry in items]
            assert rows[1]["pinnedResourceId"] == 3 and rows[2]["pinnedResourceId"] == 4, rows
            receipt = call(client, root, "get_receipt", requestId=committed["requestId"])
            assert receipt["status"] == "committed" and receipt["commitId"] == committed["commitId"]
            policy(cli, root, "confirm-all-writes")
            edit = dict(change=draft(client, root, "reorder", playlistId=pid,
                                    entryIds=[row["entryId"] for row in reversed(rows)]), saveOnly=True)
            before = snapshot(root)
            prompt = form(client, root, "apply_playlist", **edit)
            answer(client, root, "apply_playlist", prompt, DECLINE, "APPROVAL_DECLINED", **edit)
            assert snapshot(root) == before
            saved = answer(client, root, "apply_playlist", form(client, root, "apply_playlist", **edit), **edit)
            assert saved["status"] == "planned" and not saved["commitId"]
            plan = {"planId":saved["data"]["planId"]}
            assert call(client, root, "inspect_change", **plan)["data"]["appliedRevision"] is None
            reorder = answer(client, root, "apply_change", form(client, root, "apply_change", **plan), **plan)
            assert [row["entryId"] for row in reorder["readBack"]["data"]["items"]] == [row["entryId"] for row in reversed(rows)]
            rename = {"change":draft(client, root, "rename", playlistId=pid, name="MCP acceptance renamed")}
            renamed = answer(client, root, "apply_playlist", form(client, root, "apply_playlist", **rename), **rename)
            assert renamed["readBack"]["data"]["playlist"]["name"] == "MCP acceptance renamed"
            export = {"playlistId":pid, "file":str(base / "ordered-export.json")}
            answer(client, root, "export_playlist", form(client, root, "export_playlist", **export), DECLINE, "APPROVAL_DECLINED", **export)
            assert not Path(export["file"]).exists()
            answer(client, root, "export_playlist", form(client, root, "export_playlist", **export), **export)
            exported = json.loads(Path(export["file"]).read_text(encoding="utf-8"))["payload"]["items"]
            assert [row["sourceId"] for row in exported] == [entry["sourceId"] for entry in reversed(items)]
            call(client, root, "export_playlist", error="INVALID_ARGUMENT", **export)
            diff = call(client, root, "read_history", query={"view":"diff","fromCommitId":committed["commitId"],"toCommitId":renamed["commitId"]})
            assert diff["status"] == "ok" and diff["data"]["items"]
            remove = {"change":draft(client, root, "delete", playlistId=pid)}
            deleted = answer(client, root, "apply_playlist", form(client, root, "apply_playlist", **remove), **remove)
            assert deleted["readBack"]["state"] == "missing"
            revert = {"commitId":deleted["commitId"]}
            assert call(client, root, "prepare_revert", **revert)["status"] == "validated"
            revert["save"] = True
            inverse = answer(client, root, "prepare_revert", form(client, root, "prepare_revert", **revert), **revert)
            plan = {"planId":inverse["data"]["planId"]}
            restored = answer(client, root, "apply_change", form(client, root, "apply_change", **plan), **plan)
            assert [row["entryId"] for row in restored["readBack"]["data"]["items"]] == [row["entryId"] for row in reversed(rows)]
            record.update(create=committed, reverted=restored, export=exported, diff=diff)
        print("PASS preview, multi-source create, fixed resources, saved plan, reorder, rename, export, receipt, delete and revert", flush=True)

        if fault_proxy:
            policy(cli, root, "balanced")
            fault = base / "fault-payload"
            fault.mkdir()
            shutil.copyfile(server, fault / server.name)
            shutil.copyfile(fault_proxy, fault / "spc.exe")
            core = fault / "real"
            shutil.copytree(payload, core)
            cases = {}
            for injected in ("committed-unknown", "timed-out"):
                with Wire(fault/server.name, dict(env, SP_MCP_TEST_FAULT=injected), base) as client:
                    client.open(MODERN)
                    change = draft(client, root, "create", name="fault-"+injected, items=items)
                    if injected == "committed-unknown":
                        result = call(client, root, "apply_playlist", change=change)
                        assert result["status"] == "committed" and result["receiptRecovered"]
                        assert result["guiSync"]["state"] == "unknown" and result["readBack"]["state"] == "present"
                    else:
                        result = call(client, root, "apply_playlist", change=change, error="COMMIT_UNKNOWN")
                        detail = result["error"]["details"]
                        assert detail["nextTool"] == "get_receipt"
                        assert call(client, root, "get_receipt", requestId=detail["requestId"])["status"] == "unknown"
                        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
                            assert not db.execute("SELECT 1 FROM film_playlists WHERE name='fault-timed-out'").fetchall()
                    cases[injected] = result
            record["faults"] = cases
            print("PASS real commit with replaced response recovered by original receipt, suppressed execution timed out and stayed unknown", flush=True)
        assert app.poll() is None
        if playback:
            queue_after = playback.inspect()
            assert queue_after["playlist"] == queue_before["playlist"] and queue_after["playlist-pos"] == queue_before["playlist-pos"]
            assert not queue_after["pause"] and queue_after["time-pos"] > queue_before["time-pos"]
            record["playback"] = {"pid":playback.process.pid,"before":queue_before,"after":queue_after}
            print("PASS external MPV queue and playback preserved during real GUI-owned playlist writes", flush=True)
    finally:
        if playback:
            playback.close()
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
    parser.add_argument("--fault-proxy", type=Path)
    parser.add_argument("--mpv", type=Path)
    parser.add_argument("--ffmpeg", type=Path)
    args = parser.parse_args()
    base = Path(tempfile.mkdtemp(prefix="mcp-changes-", dir=args.temp_dir))
    result = verify(args.payload.resolve(), args.gui.resolve(), base, args.fault_proxy, args.mpv, args.ffmpeg)
    args.evidence.write_text(json.dumps(result, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
