"""核对 Windows 候选的 CLI 末级契约、MCP 工具及冻结映射。"""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from stdio import Client


def cli(executable, *args):
    result = subprocess.run([executable,"--json",*args],capture_output=True,check=True,
                            timeout=15,creationflags=subprocess.CREATE_NO_WINDOW)
    value = json.loads(result.stdout)
    assert value["ok"] and value["apiVersion"] == "1"
    return value["data"]


def leaves(command, path=()):
    children = command.get("commands", [])
    if not children:
        return {path:command}
    return {key:leaf for child in children for key,leaf in leaves(child,(*path,child["name"])).items()}


def verify(args):
    payload = args.payload
    spc = payload/"spc.exe"
    current = cli(spc,"capabilities")["command"]
    similar = cli(payload/"stream-path.exe","capabilities")["command"]
    assert current["commands"] == similar["commands"]
    actual = leaves(current)
    completion = actual.pop(("completion",))
    assert any(argument["values"] == ["powershell"] for argument in completion["arguments"])
    actual[("completion","powershell")] = completion
    with args.baseline.open(newline="",encoding="utf-8-sig") as source:
        frozen = list(csv.DictReader(source))
    assert len(current["commands"]) == 24 and len(actual) == 76 and len(frozen) == 76
    assert set(actual) == {tuple(row["命令"].split()) for row in frozen}
    with Client(payload/"streampath-mcp.exe",os.environ,payload) as client:
        metadata = client.request("initialize",protocolVersion="2025-11-25",capabilities={},
                                  clientInfo={"name":"CLI coverage acceptance","version":"1"})["result"]
        client.send(method="notifications/initialized")
        tools = client.request("tools/list")["result"]["tools"]
    assert metadata["serverInfo"]["version"] == args.mcp_version
    tool_ids = {tool["name"] for tool in tools}
    assert len(tool_ids) == 39

    # 行为依据来自定向回归。逐项 schema 仍需要由候选程序实测。
    exceptions = {
        "metadata search":"tmdb-contract.log（合成候选，真实 TMDB 未测）",
        "library scrape":"jobs-regression.log（无可匹配候选，真实 TMDB 未测）",
        "secret set":"administration.log（实际 Win32 掩码录入，合成 WebDAV 凭据）",
        "app start":"administration.log（配对 Windows GUI 隔离新实例）",
        "app stop":"administration.log（配对 Windows GUI 隔离正常退出）",
        "app restart":"administration.log（配对 Windows GUI 隔离重启和 PID 复核）",
        "source sync":"accounts.log（回环 Jellyfin 与 Emby）",
        "source account-get":"accounts.log（回环 Jellyfin 与 Emby）",
        "source account-set":"accounts.log（回环 Jellyfin 与 Emby）",
        "source libraries":"accounts.log（回环 Jellyfin 与 Emby）",
        "source plan":"administration.log、accounts.log（本地来源编辑和回环服务器档案）",
        "config list":"media-regression.log、administration.log",
        "config get":"media-regression.log、administration.log",
        "secret status":"media-regression.log、administration.log",
        "history log":"administration.log",
        "history show":"administration.log",
        "task list":"jobs-regression.log",
    }
    references = {1:"stdio-regression.log",2:"media-regression.log",4:"playlist-regression.log",5:"jobs-regression.log",6:"administration.log"}
    schemas = {}
    old_schemas = json.loads((args.baseline.parent/"cli-leaf-schemas.json").read_text(encoding="utf-8-sig"))
    differences = {}
    for row in frozen:
        command = row["命令"]
        operands = tuple(command.split())
        candidate_schema = cli(spc,"schema",*(operands[:1] if operands[0]=="completion" else operands))["command"]
        assert candidate_schema==actual[operands], command
        names = re.findall(r"\b[a-z][a-z_]+\b",row["MCP阶段与入口"])
        assert set(names) <= tool_ids, (command,names)
        row["候选契约"] = "与阶段 0 末级集合一致，候选 schema 与 capabilities 一致"
        row["行为证据"] = exceptions.get(command,references[int(row["MCP阶段与入口"].split()[0])])
        schemas[command]=candidate_schema
        old_options = {arg["long"] for arg in old_schemas[command]["command"]["arguments"] if arg["long"]}
        current_options = {arg["long"] for arg in candidate_schema["arguments"] if arg["long"]}
        if old_options != current_options:
            differences[command] = {"added":sorted(current_options-old_options),"removed":sorted(old_options-current_options)}
    with (args.evidence/"cli-coverage.csv").open("w",newline="",encoding="utf-8-sig") as output:
        result = csv.DictWriter(output,fieldnames=list(frozen[0]))
        result.writeheader()
        result.writerows(frozen)
    (args.evidence/"cli-leaf-schemas.json").write_text(json.dumps(schemas,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
    (args.evidence/"cli-option-diff.json").write_text(json.dumps(differences,indent=2)+"\n",encoding="utf-8")
    (args.evidence/"mcp-tool-schemas.json").write_text(json.dumps(tools,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
    hashes = {}
    for file in payload.iterdir():
        if file.is_file() and file.suffix.lower() in {".exe", ".dll"}:
            with file.open("rb") as stream:
                hashes[file.name]=hashlib.file_digest(stream,"sha256").hexdigest()
    assert "authorization_acceptance.exe" not in hashes
    cli_version = cli(spc,"app","version")["version"]
    assert cli_version==args.cli_version
    report = {"mcpVersion":args.mcp_version,"cliVersion":cli_version,"apiVersion":"1","cliTopLevel":24,
              "cliLeaves":76,"mcpTools":sorted(tool_ids),"candidateSha256":hashes}
    (args.evidence/"final-inventory.json").write_text(json.dumps(report,indent=2)+"\n",encoding="utf-8")
    print("PASS 76 candidate schemas against the frozen CLI inventory, 39 public MCP tool mappings and candidate SHA-256",flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("payload","baseline","evidence"):
        parser.add_argument("--"+option,type=lambda value:Path(value).resolve(),required=True)
    parser.add_argument("--mcp-version",default="1.0.0")
    parser.add_argument("--cli-version",default="1.2.0")
    verify(parser.parse_args())
