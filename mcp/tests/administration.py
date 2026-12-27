"""用独立 Windows GUI、数据根和合成凭据验收公开管理工具。"""

import argparse
from contextlib import closing
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import uuid
from zipfile import ZipFile

from authorization import ACCEPT, DECLINE, MODERN, policy, tool, wait_until, Wire
from changes import answer, call, form, snapshot, start_gui
from media import envelope


def approving(client, root, name, **args):
    return answer(client, root, name, form(client, root, name, **args), **args)


def credential_window(scope):
    user = ctypes.windll.user32
    user.FindWindowExW.argtypes = [wintypes.HWND, wintypes.HWND, wintypes.LPCWSTR, wintypes.LPCWSTR]
    user.FindWindowExW.restype = wintypes.HWND
    user.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user.GetDlgItem.argtypes = [wintypes.HWND, ctypes.c_int]
    user.GetDlgItem.restype = wintypes.HWND
    user.GetWindowLongPtrW.argtypes = [wintypes.HWND, ctypes.c_int]
    user.GetWindowLongPtrW.restype = ctypes.c_ssize_t
    hwnd = None
    while hwnd := user.FindWindowExW(None, hwnd, None, "StreamPath local credential entry"):
        name = ctypes.create_unicode_buffer(128)
        user.GetClassNameW(hwnd, name, len(name))
        if not name.value.startswith("StreamPath.Mcp.Credential."):
            continue
        label = user.GetDlgItem(hwnd, 0)
        caption = ctypes.create_unicode_buffer(1024)
        user.GetWindowTextW(label, caption, len(caption))
        if scope in caption.value:
            edit = user.GetDlgItem(hwnd, 100)
            assert edit and user.GetWindowLongPtrW(edit, -16) & 0x20
            return hwnd, edit
    return None


def enter_fixture_credential(client, root, scope, text):
    args = {"scope":{"kind":"webdav","sourceId":scope}}
    confirm = form(client, root, "set_credential", **args)
    params = {"name":"set_credential","arguments":{"dataDir":str(root),**args},
              "requestState":confirm["requestState"],"inputResponses":{"userApproval":ACCEPT},**client.meta}
    client.request_id += 1
    client.send(id=client.request_id, method="tools/call",params=params)
    hwnd, edit = wait_until(lambda: credential_window(scope))
    user = ctypes.windll.user32
    user.SendMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    user.SendMessageW.restype = ctypes.c_ssize_t
    if text is None:
        user.SendMessageW(hwnd, 0x0010, 0, 0)
        return tool(client.receive(), "APPROVAL_CANCELLED")
    scratch = ctypes.create_unicode_buffer(text)
    assert user.SendMessageW(edit,0x000C,0,ctypes.addressof(scratch))
    ctypes.memset(ctypes.addressof(scratch),0,ctypes.sizeof(scratch))
    user.SendMessageW(hwnd,0x0111,1,0)
    return tool(client.receive())


def delete_test_credential(scope):
    api = ctypes.windll.advapi32
    api.CredDeleteW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD]
    assert api.CredDeleteW("StreamPath/server-profile/"+scope,1,0)


def recover_fixture(root, *, policy_change=False):
    config = root/"config/stream_path_config.json"
    original = config.read_text(encoding="utf-8")
    changed = json.loads(original)
    if policy_change:
        changed["mcp"]["autonomyLevel"] = "confirm-all-writes"
    else:
        changed["language"] = "ja"
    changed = json.dumps(changed,ensure_ascii=False)
    control = root/".streampath-cli"
    journal = control/"recovery.json"
    marker = json.loads((control/"instance.json").read_text(encoding="utf-8"))
    journal.write_text(json.dumps({"version":1, "root_id":marker["rootId"],
        "commit_id":str(uuid.uuid4()), "request_id":str(uuid.uuid4()), "input_hash":"fixture",
        "before":original,"after":changed}),encoding="utf-8")
    config.write_text(changed,encoding="utf-8")
    return config, journal, original


def verify(payload, gui_release, base, native):
    cli, server = payload/"spc.exe", payload/"streampath-mcp.exe"
    root, _, env, gui, app = start_gui(payload,gui_release,base,configure=lambda root,_:policy(cli,root,"balanced","en"))
    record = {"root":str(root),"initialPid":app.pid}
    stored = None
    restarted_pid = None
    try:
        with Wire(server,env,base) as client:
            client.open(MODERN)
            empty = base/"empty-root"
            empty.mkdir()
            prompt = form(client,empty,"initialize_root")
            answer(client,empty,"initialize_root",prompt,DECLINE,"APPROVAL_DECLINED")
            assert list(empty.iterdir()) == []
            init = approving(client,empty,"initialize_root")
            assert init["status"] == "committed"
            call(client,empty,"initialize_root",error="INVALID_ARGUMENT")
            assert call(client,empty,"get_context")["dataRoot"]["state"] == "available"

            def revision():
                return call(client,root,"read_history",query={"view":"status"})["revision"]

            local = base/"stage6-source"
            local.mkdir()
            result = call(client,root,"edit_source",query={"view":"add","kind":"local","name":"Stage 6 local","path":str(local)})
            local_id = result["data"]["id"]
            query = {"view":"update","sourceId":local_id,"baseRevision":revision(),"changes":{"name":"Stage 6 renamed"}}
            assert call(client,root,"edit_source",query=query)["status"] == "validated"
            query["intent"] = "save"
            saved = call(client,root,"edit_source",query=query)
            source_change = call(client,root,"apply_change",planId=saved["data"]["planId"])
            assert source_change["status"] == "committed"
            assert call(client,root,"inspect_source",query={"view":"details","sourceId":local_id})["data"]["name"] == "Stage 6 renamed"
            added = call(client,root,"edit_root",query={"view":"add","sourceId":local_id,"path":"/","name":"Stage 6 root","kind":"mixed"})
            rid = added["data"]["id"]
            root_edit = {"view":"update","rootId":rid,"baseRevision":revision(),"changes":{"name":"Root renamed"},"intent":"commit"}
            assert call(client,root,"edit_root",query=root_edit)["status"] == "committed"
            assert any(row["rootId"]==rid and row["name"]=="Root renamed" for row in call(client,root,"inspect_root",sourceId=local_id)["data"]["items"])

            cfg = {"baseRevision":revision(),"changes":[{"key":"language","value":"ja"}],"intent":"commit"}
            cfg = call(client,root,"edit_config",**cfg)
            assert cfg["status"] == "committed" and cfg["guiSync"]["state"] == "pending"
            assert call(client,root,"read_history",query={"view":"show","commitId":cfg["commitId"]})["data"]["kind"] == "config.update"
            assert any(row["commitId"]==cfg["commitId"] for row in call(client,root,"read_history",query={"view":"log","limit":5})["data"]["items"])
            inv = call(client,root,"prepare_revert",commitId=cfg["commitId"],save=True)
            assert call(client,root,"apply_change",planId=inv["data"]["planId"])["status"] == "committed"
            forbidden = [{"key":"mcp.autonomyLevel","value":"high"}]
            call(client,root,"edit_config",baseRevision=revision(),changes=forbidden,intent="commit",error="MCP_OPERATION_UNSUPPORTED")
            legacy = base/"old-policy-plan.json"
            legacy.write_text(json.dumps({"schemaVersion":1,"kind":"config.update","baseRevision":revision(),"payload":{"changes":forbidden}}),encoding="utf-8")
            stale_policy = envelope(cli,root,"config","plan","--file",legacy)["data"]["planId"]
            call(client,root,"apply_change",planId=stale_policy,error="MCP_OPERATION_UNSUPPORTED")
            print("PASS empty guard, initialize, online source/root/settings, inverse and policy bypass refusals",flush=True)

            dav = call(client,root,"edit_source",query={"view":"add","kind":"webdav","name":"Synthetic credential target","url":"http://127.0.0.1:1/test/"})["data"]["id"]
            verify_dav = {"query":{"view":"credential_status","sourceId":dav}}
            assert call(client,root,"inspect_source",**verify_dav)["data"]["exists"] is False
            scope_arg = {"scope":{"kind":"webdav","sourceId":dav}}
            reply = client.request("tools/call",name="set_credential",arguments={"dataDir":str(root),"credential":"forbidden",**scope_arg})
            assert "error" in reply or reply["result"].get("isError"),reply
            p = form(client,root,"set_credential",**scope_arg)
            answer(client,root,"set_credential",p,DECLINE,"APPROVAL_DECLINED",**scope_arg)
            secret = "synthetic-"+uuid.uuid4().hex
            if native:
                enter_fixture_credential(client,root,dav,None)
                assert call(client,root,"inspect_source",**verify_dav)["data"]["exists"] is False
                stored = dav
                cred = enter_fixture_credential(client,root,dav,secret)
                assert cred["status"] == "committed" and call(client,root,"inspect_source",**verify_dav)["data"]["exists"] is True
                assert secret not in json.dumps(cred)
                record["credential"] = cred
            before = snapshot(root), (root/"config/stream_path_config.json").read_bytes()
            export = base/"inventory.json"
            assert call(client,root,"export_library",file=str(export))["data"]["itemCount"] >= 2
            assert before == (snapshot(root), (root/"config/stream_path_config.json").read_bytes())
            call(client,root,"export_library",file=str(export),error="INVALID_ARGUMENT")
            checkpoint = call(client,root,"create_backup",query={"view":"checkpoint","name":"phase6"})
            assert checkpoint["status"] == "ok" or checkpoint["status"] == "committed"
            archive = base/"stage6.zip"
            backup = approving(client,root,"create_backup",query={"view":"file","file":str(archive)})
            verified = call(client,root,"inspect_recovery",query={"view":"verify","file":str(archive)})
            assert archive.is_file() and verified["status"] == "ok"
            with ZipFile(archive) as bundle:
                assert all(secret.encode() not in bundle.read(name) for name in bundle.namelist())
                manifest = json.loads(bundle.read("manifest.json"))
                incompatible = base/"future.zip"
                with ZipFile(incompatible,"w") as changed:
                    for name in bundle.namelist():
                        changed.writestr(name,json.dumps(manifest|{"formatVersion":9000}) if name=="manifest.json" else bundle.read(name))
            call(client,root,"inspect_recovery",query={"view":"verify","file":str(incompatible)},error=("INCOMPATIBLE_SCHEMA","INCOMPATIBLE_PROTOCOL","INTEGRITY_ERROR"))
            with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
                assert all(secret not in str(row) for row in db.execute("SELECT before_json,after_json,result_json FROM cli_commits"))
            record.update(verified=verified,backup=backup,exportRows=len(json.loads(export.read_text(encoding="utf-8"))["items"]))
            print("PASS credential isolation, inventory, checkpoint, verified archive and incompatible archive rejection",flush=True)

            life = {"action":"restart","executable":str(gui),"pid":app.pid}
            declined = form(client,root,"control_desktop",**life)
            assert "may end playback" in declined["inputRequests"]["userApproval"]["params"]["message"]
            answer(client,root,"control_desktop",declined,DECLINE,"APPROVAL_DECLINED",**life)
            assert app.poll() is None
            call(client,root,"control_desktop",error="CONFLICT",**(life|{"pid":app.pid+1}))
            outcome = approving(client,root,"control_desktop",**life)
            assert outcome["status"] == "accepted" and app.wait(15)==0
            restarted_pid = outcome["data"]["pid"]
            wait_until(lambda: envelope(cli,root,"app","status")["data"]["guiProcess"].get("pid")==restarted_pid)
            outcome = approving(client,root,"control_desktop",action="stop",executable=str(gui),pid=restarted_pid)
            assert outcome["data"]["state"] == "stopped"
            restarted_pid = None
            started = approving(client,root,"control_desktop",action="start",executable=str(gui))
            assert started["status"] == "accepted"
            restarted_pid = started["data"]["pid"]
            wait_until(lambda: envelope(cli,root,"app","status")["data"]["guiProcess"].get("pid")==restarted_pid)
            approving(client,root,"control_desktop",action="stop",executable=str(gui),pid=restarted_pid)
            record["desktopStart"] = started
            restarted_pid = None
            print("PASS explicit stop/start/restart, stale PID rejection and denial leaves GUI active",flush=True)

            other = call(client,empty,"restore_backup",query={"view":"preview","file":str(archive)},error="CONFLICT")
            assert other["error"]
            policy(cli,root,"confirm-all-writes")
            call(client,root,"restore_backup",query={"view":"preview","file":str(archive)},error="MCP_POLICY_MANUAL_ONLY")
            policy(cli,root,"balanced")
            update = {"baseRevision":revision(),"changes":[{"key":"language","value":"ja"}],"mode":"offline-exclusive","intent":"commit"}
            approving(client,root,"edit_config",**update)
            assert call(client,root,"restore_backup",query={"view":"preview","file":str(archive)})["status"] == "validated"
            plan = approving(client,root,"restore_backup",query={"view":"prepare","file":str(archive)})["data"]["planId"]
            call(client,root,"apply_change",mode="offline-exclusive",planId=plan,error="MCP_OPERATION_UNSUPPORTED")
            restored = approving(client,root,"restore_backup",query={"view":"apply","planId":plan})
            assert restored["status"]=="committed" and Path(restored["data"]["checkpoint"]).is_file()
            assert call(client,root,"inspect_config",query={"view":"setting","key":"language"})["data"]["value"] == "en"
            cfg_path, journal, before = recover_fixture(root)
            assert call(client,root,"inspect_recovery",query={"view":"check"})["data"]["action"] == "rollback"
            assert call(client,root,"run_recovery")["data"]["state"] == "recovery_required"
            p = form(client,root,"run_recovery",execute=True)
            answer(client,root,"run_recovery",p,DECLINE,"APPROVAL_DECLINED",execute=True)
            assert journal.exists()
            assert approving(client,root,"run_recovery",execute=True)["data"]["state"] == "clean"
            assert cfg_path.read_text(encoding="utf-8")==before and not journal.exists()
            assert call(client,root,"inspect_recovery",query={"view":"status"})["data"]["state"] == "clean"
            cfg_path, journal, before = recover_fixture(root,policy_change=True)
            call(client,root,"run_recovery",execute=True,error="MCP_POLICY_MANUAL_ONLY")
            assert journal.exists()
            envelope(cli,root,"recover","run")
            assert cfg_path.read_text(encoding="utf-8")==before
            record.update(restore=restored,credentialsExcluded=True,recoveryConstrained=True)
            print("PASS isolated restore, policy protection, unrelated archive refusal and interrupted transaction recovery",flush=True)
    finally:
        if stored:
            status = envelope(cli,root,"secret","status","--source",stored)["data"] if not (root/".streampath-cli/recovery.json").exists() else None
            if status is None or status["exists"]:
                delete_test_credential(stored)
        if app.poll() is None or restarted_pid is not None:
            envelope(cli,root,"app","stop","--exe",gui)
            if app.poll() is None:
                app.wait(15)
    return record


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("payload","gui","temp-dir","evidence"):
        parser.add_argument("--"+name,type=Path,required=True)
    parser.add_argument("--native",action="store_true")
    args = parser.parse_args()
    base = Path(tempfile.mkdtemp(prefix="mcp-admin-",dir=args.temp_dir))
    result = verify(args.payload.resolve(),args.gui.resolve(),base,args.native)
    args.evidence.write_text(json.dumps(result,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
