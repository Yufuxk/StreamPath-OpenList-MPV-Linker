"""核对独立包、桌面便携包和安装器暂存文件。"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from zipfile import ZipFile

from stdio import Client


VERSIONS = {"version": "1.0.0", "pairedCliVersion": "1.2.0", "cliApiVersion": "1",
            "transport": "stdio", "architecture": "windows-x64"}
BINARIES = ("streampath-mcp.exe", "spc.exe", "stream-path.exe", "streampath_cli.dll")


def json_file(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def extract(path, target):
    with ZipFile(path) as archive:
        members = [name for name in archive.namelist() if not name.endswith("/")]
        assert len(members) == len(set(name.casefold() for name in members))
        assert archive.testzip() is None
        archive.extractall(target)


def verify(root, env, program_manifest=False):
    assert json_file(root / "mcp/release.json") == VERSIONS
    sbom = json_file(root / "mcp/sbom.cdx.json")
    packages = json_file(root / "mcp/dependencies.json")
    assert sbom["metadata"]["component"]["version"] == VERSIONS["version"]
    assert len(packages) + 1 == len(sbom["components"])
    assert any(row["name"] == "rmcp" and row["version"] == "3.16.0" for row in packages)
    for package in packages:
        for name in package["licenseFiles"]:
            assert (root / "mcp" / name).stat().st_size > 0
    sha = {name: digest(root / name) for name in BINARIES}
    for name in ("spc.exe", "stream-path.exe"):
        cli = subprocess.run([root / name, "--json", "app", "version"], env=env, cwd=env["TEMP"],
                             capture_output=True, check=True, timeout=15, creationflags=subprocess.CREATE_NO_WINDOW)
        version = json.loads(cli.stdout)["data"]
        assert version["version"] == "1.2.0" and version["apiVersion"] == "1", version
    for name in ("README.md", "client-example.toml"):
        assert (root / "mcp" / name).stat().st_size > 0
    if program_manifest:
        manifest = json_file(root / "streampath-release.json")
        files = {file.relative_to(root).as_posix() for file in root.rglob("*") if file.is_file()}
        assert files == {entry["path"] for entry in manifest["files"]} | {"streampath-release.json"}
        for entry in manifest["files"]:
            file = root / entry["path"]
            assert file.stat().st_size == entry["size"] and digest(file) == entry["sha256"].lower(), entry["path"]
    with Client(root / "streampath-mcp.exe", env, Path(env["TEMP"])) as server:
        server.initialize("2025-11-25")
        assert len(server.request("tools/list")["result"]["tools"]) == 39
        assert server.call("get_context")
    return {"mcpDependencies": len(packages), "binarySha256": sha,
            "programManifestFiles": len(manifest["files"]) if program_manifest else None}


def stage_installer(asset, target, env, log, expected=0):
    output = subprocess.run([asset, "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/NOICONS",
                             "/STREAMPATH-STAGE=1", f"/DIR={target}", f"/LOG={log}"],
                            env=env, capture_output=True, timeout=180, creationflags=subprocess.CREATE_NO_WINDOW)
    assert (output.returncode == 0) == (expected == 0), (asset, output.returncode, log)
    return output.returncode


def main(args):
    base = Path(tempfile.mkdtemp(prefix="发行 空格 テスト ", dir=args.temp_dir))
    env = dict(os.environ, LOCALAPPDATA=str(base / "profile"), TEMP=str(base), TMP=str(base), PATH="")
    standalone = base / "独立 包"
    expected = args.standalone.with_suffix(".zip.sha256").read_text(encoding="ascii").split()[0]
    assert digest(args.standalone) == expected
    extract(args.standalone, standalone)
    report = {"standalone": verify(standalone, env)}
    print("PASS independent ZIP hash, legal files, paired binaries, Unicode path, tools/list and CLI without PATH",
          flush=True)
    if args.portable and args.setup:
        portable = base / "便携 包"
        extract(args.portable, portable)
        report["portable"] = verify(portable, env, program_manifest=True)
        install = base / "安装 暂存"
        stage_installer(args.setup, install, env, args.evidence.parent / "setup-stage.log")
        report["setup"] = verify(install, env, program_manifest=True)
        assert not (install / "streampath-installed").exists()
        assert report["setup"]["binarySha256"] == report["standalone"]["binarySha256"]
        assert report["portable"]["binarySha256"] == report["standalone"]["binarySha256"]
        assert digest(install / "streampath.exe") == digest(portable / "streampath.exe")
        print("PASS portable ZIP and installer staging manifests and equivalent MCP, CLI, bridge and GUI", flush=True)
        if args.previous_setup:
            upgrade = base / "旧版 暂存"
            stage_installer(args.previous_setup, upgrade, env, args.evidence.parent / "setup-previous-stage.log")
            (upgrade / "streampath-installed").write_text("StreamPath", encoding="ascii")
            user_data = base / "profile/StreamPath/stream_path_data/project-owned-fixture"
            user_data.parent.mkdir(parents=True)
            user_data.write_bytes(b"StreamPath release acceptance")
            for attempt in ("upgrade", "repeat"):
                stage_installer(args.setup, upgrade, env, args.evidence.parent / f"setup-{attempt}.log")
                assert digest(upgrade / "streampath-mcp.exe") == report["standalone"]["binarySha256"]["streampath-mcp.exe"]
                assert user_data.read_bytes() == b"StreamPath release acceptance"
            report["upgrade"] = {"staged": True, "sameVersionRepeat": True, "userDataPreserved": True}
            print("PASS staged upgrade and same-version overwrite preserve isolated user data", flush=True)
    args.evidence.write_text(json.dumps(report, indent=2), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("standalone", "portable", "setup", "previous-setup", "temp-dir", "evidence"):
        parser.add_argument("--" + option, type=Path)
    main(parser.parse_args())
