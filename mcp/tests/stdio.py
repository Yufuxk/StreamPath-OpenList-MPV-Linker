"""对 Windows Release MCP 和同包 CLI 执行独立 stdio 验收。"""

import argparse
import contextlib
import hashlib
import json
import msvcrt
import os
from pathlib import Path
import queue
import shutil
import sqlite3
import subprocess
import tempfile
import threading


TOOLS = {"get_context", "describe_capability", "search_library", "get_work", "list_versions", "audit_library",
         "inspect_source", "inspect_root", "inspect_config", "get_playlists", "inspect_organization"}
PHASE4_READS = {"preview_playlist", "inspect_change", "get_receipt", "read_history"}
PHASE4_WRITES = {"apply_playlist", "export_playlist", "apply_change", "prepare_revert"}
PHASE5_READS = {"find_metadata", "get_tasks"}
PHASE5_WRITES = {"edit_organization", "edit_metadata", "start_scan", "start_scrape", "control_task"}
PHASE6_READS = {"inspect_recovery"}
PHASE6_WRITES = {"edit_source", "edit_root", "sync_source", "set_account_state", "set_credential",
                 "initialize_root", "edit_config", "export_library", "control_desktop", "create_backup",
                 "restore_backup", "run_recovery"}
PROTOCOLS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28")
TEST_SECRET = b"SYNTHETIC-MCP-STDERR-SECRET"


class Client:
    def __init__(self, exe, env, cwd):
        self.proc = subprocess.Popen(
            [exe], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.messages = queue.Queue()
        self.request_id = 0
        self.meta = {}
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.proc.stdout:
            self.messages.put(line)
        self.messages.put(None)

    def send(self, **fields):
        self.proc.stdin.write(json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False).encode() + b"\n")
        self.proc.stdin.flush()

    def request(self, method, **params):
        self.request_id += 1
        self.send(id=self.request_id, method=method, params=dict(params, **self.meta))
        line = self.messages.get(timeout=15)
        assert line is not None and TEST_SECRET not in line, line
        message = json.loads(line)
        assert message.get("id") == self.request_id and message.get("jsonrpc") == "2.0", message
        return message

    def initialize(self, protocol):
        if protocol == "2026-07-28":
            self.meta = {"_meta": {
                "io.modelcontextprotocol/protocolVersion": protocol,
                "io.modelcontextprotocol/clientInfo": {"name": "stdio-test", "version": "1"},
                "io.modelcontextprotocol/clientCapabilities": {},
            }}
            info = self.request("server/discover")["result"]
            assert protocol in json.dumps(info), info
        else:
            info = self.request("initialize", protocolVersion=protocol, capabilities={},
                                clientInfo={"name": "stdio-test", "version": "1"})["result"]
            assert info["protocolVersion"] == protocol and info["serverInfo"]["name"] == "streampath-mcp", info
            self.send(method="notifications/initialized")
        assert "tools" in info["capabilities"], info

    def call(self, name, *, error=None, **arguments):
        result = self.request("tools/call", name=name, arguments=arguments)["result"]
        data = result["structuredContent"]
        assert result.get("isError", False) == (error is not None), result
        if error:
            assert data["error"]["code"] == error, result
        return data

    def close(self):
        self.proc.stdin.close()
        assert self.proc.wait(timeout=6) == 0, self.proc.returncode
        assert self.messages.get(timeout=2) is None, "Unexpected stdout after disconnect"
        assert self.proc.stderr.read() == b"", "Unexpected stderr"

    def __enter__(self):
        return self

    def __exit__(self, kind, value, trace):
        try:
            if kind is None:
                self.close()
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=6)
            for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                stream.close()


def run_cli(exe, root, *command):
    output = subprocess.run([exe, "--data-dir", root, "--json", "--non-interactive", *command],
                            check=True, capture_output=True, timeout=15, creationflags=subprocess.CREATE_NO_WINDOW)
    assert not output.stderr
    reply = json.loads(output.stdout)
    assert reply["ok"] and reply["apiVersion"] == "1", reply
    return reply["data"]


def test_real_cli(args, base, config):
    payload = base / "便携 程序 テスト"
    payload.mkdir()
    exe = payload / args.server.name
    spc = payload / "spc.exe"
    shutil.copyfile(args.server, exe)
    shutil.copyfile(args.cli / "spc.exe", spc)
    shutil.copyfile(args.cli / "streampath_cli.dll", payload / "streampath_cli.dll")
    root = base / "媒体 数据根 テスト"
    assert run_cli(spc, root, "init")["catalogVersion"] == 20
    catalog = root / "library/film_catalog.db"
    settings = root / "config/stream_path_config.json"
    with contextlib.closing(sqlite3.connect(catalog)) as connection:
        connection.executescript("""
                           INSERT INTO catalog_roots(id,source_id,source_kind,root_path,root_path_key,media_type,display_name,created_at)
                           VALUES (1,'local:fixture','local','Films','films','movie','夹具',0);
                           INSERT INTO works(id,media_type,identity_key,title,original_title,overview,
                           metadata_json,metadata_language,metadata_fetched_at)
                           VALUES (1,'movie','tmdb:movie:23','中文片名 テスト','Fixture','','{}','en',0);
                           INSERT INTO resources(id,root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,
                           work_id,binding_origin,episode_mapping_origin,created_at)
                           VALUES (1,1,'Films/中文片名.mkv','films/中文片名.mkv','Films','中文片名.mkv','video',1,1,'manual','unset',0);
                           """)
    assert run_cli(spc, root, "library", "search", "中文片名")["items"][0]["title"] == "中文片名 テスト"
    initial = [hashlib.sha256(file.read_bytes()).digest() for file in (catalog, settings)]

    for protocol in PROTOCOLS:
        with Client(exe, config, base) as client:
            client.initialize(protocol)
            tools = client.request("tools/list")["result"]["tools"]
            assert {tool["name"] for tool in tools} == args.tools
            assert {tool["name"] for tool in tools if (tool.get("annotations") or {}).get("readOnlyHint")} == args.reads
            health = client.call("get_context", dataDir=str(root))
            assert Path(health["dataRoot"]["path"]) == root and health["dataRoot"]["state"] == "available", health
            assert health["dataRoot"]["catalogVersion"] == 20 and not health["dataRoot"]["pendingRecovery"], health
            assert health["mcp"]["autonomy"] == {"state":"configured","level":"balanced"}, health
            with (root / ".streampath-cli/owner.lock").open("r+b") as lock:
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)
        print(f"PASS protocol, real CLI, clean EOF, no idle root lock [{protocol}]")

    legacy = base / "只读 v19"
    (legacy / "config").mkdir(parents=True)
    (legacy / "library").mkdir()
    shutil.copyfile(settings, legacy / "config/stream_path_config.json")
    sql = (Path(__file__).resolve().parents[2] / "contracts/cli/catalog-v19.sql").read_text(encoding="utf-8")
    with contextlib.closing(sqlite3.connect(legacy / "library/film_catalog.db")) as connection:
        connection.executescript(sql)

    with Client(exe, config, base) as client:
        client.initialize("2025-11-25")
        selection = client.call("get_context")["dataRoot"]
        assert selection == {"state":"selection_required","reason":"DATA_ROOT_NOT_FOUND","candidates":[]}, selection
        missing = base / "缺失"
        health = client.call("get_context", dataDir=str(missing))["dataRoot"]
        assert health["state"] == "unavailable" and health["reason"] == "DATA_ROOT_NOT_FOUND" and not missing.exists(), health
        empty = base / "空目录"
        empty.mkdir()
        health = client.call("get_context", dataDir=str(empty))["dataRoot"]
        assert health["state"] == "unavailable" and health["catalogStatus"] == "NOT_FOUND", health
        health = client.call("get_context", dataDir=str(legacy))["dataRoot"]
        assert health["state"] == "restricted" and health["catalogVersion"] == 19, health
        legacy_works = client.call("search_library", dataDir=str(legacy))["data"]
        assert legacy_works["items"] == [] and legacy_works["page"]["revision"] is None, legacy_works
        future = base / "未来版本"
        run_cli(spc, future, "init")
        with contextlib.closing(sqlite3.connect(future / "library/film_catalog.db")) as connection:
            connection.execute("PRAGMA user_version=21")
        health = client.call("get_context", dataDir=str(future))["dataRoot"]
        assert health["state"] == "unavailable" and health["reason"] == "INCOMPATIBLE_SCHEMA", health
        client.call("get_context", dataDir="relative", error="INVALID_ARGUMENT")
        invalid = client.request("tools/call", name="get_context", arguments={"execute":"app start"})
        assert "error" in invalid or invalid["result"]["isError"], invalid

        marker = root / ".streampath-cli/instance.json"
        moved = marker.with_suffix(".test")
        marker.rename(moved)
        try:
            health = client.call("get_context", dataDir=str(root))["dataRoot"]
            assert health["state"] == "restricted" and not health["coordinationMarkerPresent"], health
        finally:
            moved.rename(marker)
        recovery = root / ".streampath-cli/recovery.json"
        recovery.write_text("{}", encoding="utf-8")
        try:
            health = client.call("get_context", dataDir=str(root))["dataRoot"]
            assert health["state"] == "unavailable" and health["reason"] == "RECOVERY_REQUIRED" and recovery.exists(), health
        finally:
            recovery.unlink()

        # 仅供 CLI 发现查找的标识文件，测试不会运行它。
        (payload / "streampath.exe").touch()
        portable = payload / "stream_path_data"
        installed = Path(config["LOCALAPPDATA"]) / "StreamPath/stream_path_data"
        run_cli(spc, portable, "init")
        selection = client.call("get_context")["dataRoot"]
        assert selection["state"] == "selection_required" and selection["candidates"] == [str(portable)], selection
        run_cli(spc, installed, "init")
        selection = client.call("get_context")["dataRoot"]
        assert selection["reason"] == "CONFLICT" and set(selection["candidates"]) == {str(portable), str(installed)}, selection

        result = client.call("describe_capability")
        assert len(result["cliDocumentation"]["domains"]) == 24 and set(result["mcpTools"]) == args.tools
        result = client.call("describe_capability", view="schema", domain="library", command="scan")
        assert result["cliDocumentation"]["command"]["name"] == "scan", result
        result = client.call("describe_capability", view="power_shell_completion")
        assert "Register-ArgumentCompleter" in result["cliDocumentation"]["script"]
        client.call("describe_capability", view="schema", domain="--data-dir", error="INVALID_ARGUMENT")
        client.call("describe_capability", view="schema", domain="missing", error="NOT_FOUND")
    assert initial == [hashlib.sha256(file.read_bytes()).digest() for file in (catalog, settings)]
    print("PASS explicit/missing/ambiguous/legacy/recovery roots, Unicode, schema and read-only snapshots")

    spc.rename(spc.with_suffix(".missing"))
    with Client(exe, dict(config, PATH=str(args.cli) + os.pathsep + config["PATH"]), args.cli) as client:
        client.initialize("2025-11-25")
        client.call("get_context", error="CLI_NOT_FOUND")
    spc.with_suffix(".missing").rename(spc)
    (payload / "streampath_cli.dll").unlink()
    with Client(exe, config, args.cli) as client:
        client.initialize("2025-11-25")
        client.call("describe_capability", error="CLI_PAYLOAD_UNAVAILABLE")
    print("PASS missing companion and missing DLL, no PATH/current-directory fallback")
    return run_cli(args.cli / "spc.exe", root, "app", "version")["version"]


def test_response_validation(args, base, config, version):
    exe = base / args.server.name
    shutil.copyfile(args.server, exe)
    source = base / "stub.rs"
    source.write_text(r'''
fn main() {
    let args: Vec<_> = std::env::args().collect();
    assert!(args.ends_with(&["app".into(), "version".into()]));
    assert!(args.iter().any(|a| a == "--json") && args.iter().any(|a| a == "--non-interactive"));
    eprintln!("SYNTHETIC-MCP-STDERR-SECRET");
    let normal = r#"{"apiVersion":"1","ok":true,"status":"ok","warnings":[],"data":{"apiVersion":"1","version":"@VERSION@"}}"#;
    match std::env::var("SP_MCP_STUB").unwrap().as_str() {
        "version" => println!("{}", normal.replace("@VERSION@", "0.0.0")),
        "api" => println!("{}", normal.replace(r#""apiVersion":"1""#, r#""apiVersion":"2""#)),
        "bad_exit" => { println!("{normal}"); std::process::exit(5); }
        "bad_status" => println!("{}", normal.replace(r#""status":"ok""#, r#""status":"committed""#)),
        "noise" => println!("SYNTHETIC-MCP-STDERR-SECRET\n{normal}"),
        _ => unreachable!(),
    }
}
'''.replace("@VERSION@", version), encoding="utf-8")
    subprocess.run(["rustc", "--edition=2024", source, "-o", base / "spc.exe"], check=True, timeout=40)
    for mode, error in (("version", "CLI_VERSION_MISMATCH"), ("api", "CLI_VERSION_MISMATCH"),
                        ("bad_exit", "CLI_INVALID_RESPONSE"), ("bad_status", "CLI_INVALID_RESPONSE"),
                        ("noise", "CLI_INVALID_RESPONSE")):
        with Client(exe, dict(config, SP_MCP_STUB=mode), base) as client:
            client.initialize("2025-11-25")
            client.call("get_context", error=error)
    print("PASS CLI version/API, inconsistent exit/status, malformed output and redacted stderr")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", required=True, type=lambda value: Path(value).resolve())
    parser.add_argument("--cli", required=True, type=lambda value: Path(value).resolve())
    parser.add_argument("--temp-dir", required=True, type=lambda value: Path(value).resolve())
    parser.add_argument("--phase", choices=(3,4,5,6), type=int, default=6)
    args = parser.parse_args()
    args.reads = TOOLS | (PHASE4_READS if args.phase >= 4 else set()) | (PHASE5_READS if args.phase >= 5 else set()) | (PHASE6_READS if args.phase >= 6 else set())
    args.tools = args.reads | (PHASE4_WRITES if args.phase >= 4 else set()) | (PHASE5_WRITES if args.phase >= 5 else set()) | (PHASE6_WRITES if args.phase >= 6 else set())
    with tempfile.TemporaryDirectory(prefix="mcp-stdio-", dir=args.temp_dir) as temp:
        base = Path(temp)
        config = dict(os.environ, LOCALAPPDATA=str(base / "isolated-localappdata"))
        version = test_real_cli(args, base, config)
        test_response_validation(args, base, config, version)
