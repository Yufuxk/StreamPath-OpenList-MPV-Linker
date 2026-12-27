"""在隔离的数据根和桌面副本中运行授权验收。"""

import argparse
from contextlib import closing
import json
import msvcrt
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time

from stdio import Client

MOVIE = "tmdb:movie:777"
LEGACY = "2025-11-25"
MODERN = "2026-07-28"
CAPS = {"elicitation":{"form":{}}}
ACCEPT = {"action":"accept","content":{"approve":True}}
DECLINE = {"action":"decline"}


class Wire(Client):
    disconnecting = False

    def close(self):
        if not self.disconnecting:
            return super().close()
        self.proc.stdin.close()
        assert self.proc.wait(timeout=6) == 0, self.proc.returncode
        while (line := self.messages.get(timeout=2)) is not None:
            message = json.loads(line)
            if "result" in message:
                assert message["result"].get("isError"), message
            else:
                assert "error" in message or message.get("method") == "notifications/cancelled", message
        assert not self.proc.stderr.read()

    def open(self, protocol=LEGACY, caps=CAPS):
        identity = {"name":"StreamPath authorization acceptance","version":"1"}
        if protocol == MODERN:
            self.meta = {"_meta": {"io.modelcontextprotocol/protocolVersion":protocol,
                                  "io.modelcontextprotocol/clientInfo":identity,
                                  "io.modelcontextprotocol/clientCapabilities":caps}}
            assert self.request("server/discover")["result"]
        else:
            result = self.request("initialize", protocolVersion=protocol, capabilities=caps, clientInfo=identity)["result"]
            assert result["protocolVersion"] == protocol
            self.send(method="notifications/initialized")

    def receive(self):
        line = self.messages.get(timeout=20)
        assert line is not None, "The authorization server disconnected"
        return json.loads(line)

    def begin(self, root, proposal):
        self.request_id += 1
        args = {"dataDir":str(root),"proposal":proposal}
        self.send(id=self.request_id,method="tools/call",params=dict(name="exercise_authorization",arguments=args,**self.meta))
        return args, self.receive()

    def form(self, root, proposal):
        args, message = self.begin(root, proposal)
        assert message.get("method") == "elicitation/create", message
        params = message["params"]
        assert str(root) in params["message"] and set(params["requestedSchema"]["properties"]) == {"approve"}, params
        return message

    def answer(self, prompt, response):
        self.send(id=prompt["id"],result=response)
        reply = self.receive()
        assert reply.get("id") == self.request_id, reply
        return reply

    def resume(self, args, prompt, response, **overrides):
        parameters = {"requestState":prompt["requestState"],
                      "inputResponses":{"userApproval":response},"arguments":args}
        parameters.update(overrides)
        return self.request("tools/call", name="exercise_authorization", **parameters)


def tool(reply, error=None):
    result = reply["result"]
    assert result.get("isError", False) == (error is not None), reply
    value = result["structuredContent"]
    if error:
        allowed = (error,) if isinstance(error,str) else error
        assert value["error"]["code"] in allowed, value
    return value


def call_cli(exe, root, *args, rc=0, expect=None):
    result = subprocess.run([exe,"--data-dir",root,"--json","--non-interactive",*map(str,args)],
                            capture_output=True, timeout=23, creationflags=subprocess.CREATE_NO_WINDOW)
    assert result.returncode == rc and not result.stderr, (result.args,result.returncode,result.stdout,result.stderr)
    value=json.loads(result.stdout)
    if expect:
        assert value["error"]["code"] == expect, value
    return value


def head(cli, root):
    return call_cli(cli, root, "history", "status")["revision"]


def direct_plan(cli, root, domain, kind, payload, apply=True):
    path=root.parent / ("manual-"+domain+".json")
    path.write_text(json.dumps({"schemaVersion":1,"kind":kind,"baseRevision":head(cli,root),"payload":payload},ensure_ascii=False),encoding="utf-8")
    plan=call_cli(cli,root,domain,"plan","--file",path)["data"]["planId"]
    return call_cli(cli,root,"plan","apply",plan) if apply else plan


def policy(cli, root, level, language=None):
    changes=[{"key":"mcp.autonomyLevel","value":level}]
    if language:
        changes.append({"key":"language","value":language})
    result=direct_plan(cli,root,"config","config.update",{"changes":changes})
    assert call_cli(cli,root,"config","get","mcp.autonomyLevel")["data"]["value"]==level
    return result


def create_proposal(cli, root, source, name, route="online-only", save=False):
    return {"route":route,"operation":{"operation":"save-playlist-plan" if save else "commit-playlist-change",
            "draft":{"schemaVersion":1,"kind":"playlist.create","baseRevision":head(cli,root),"payload":{
                "sourceId":source,"name":name,"items":[{"kind":"movie","workIdentity":MOVIE}]}}}}


def change_proposal(cli,root,kind,payload):
    return {"route":"online-only","operation":{"operation":"commit-playlist-change",
            "draft":{"schemaVersion":1,"kind":"playlist."+kind,"baseRevision":head(cli,root),"payload":payload}}}


def database(root):
    return closing(sqlite3.connect(root/"library/film_catalog.db"))


def snapshot(root):
    with database(root) as db:
        return {"playlists":db.execute("SELECT id,name FROM film_playlists ORDER BY id").fetchall(),
                "plans":db.execute("SELECT plan_id,kind,result_revision FROM cli_plans ORDER BY plan_id").fetchall(),
                "jobs":db.execute("SELECT id,state FROM cli_jobs ORDER BY id").fetchall(),
                "config":(root/"config/stream_path_config.json").read_text(encoding="utf-8")}


def fixture(cli, base):
    root=base/"stream_path_data"
    call_cli(cli,root,"init")
    policy(cli,root,"balanced","en")
    media=base/"isolated-media"
    media.mkdir()
    (media/"fixture.mkv").write_bytes(b"scan fixture")
    source=call_cli(cli,root,"source","add","--type","local","--name","Acceptance fixture","--path",media)["data"]["id"]
    scan_root=call_cli(cli,root,"root","add","--source",source,"--path","/","--name","Acceptance scan root","--type","movie")["data"]["id"]
    with database(root) as db:
        db.execute("INSERT INTO works(id,media_type,identity_key,title,original_title,overview,metadata_json,metadata_language,metadata_fetched_at) VALUES(1,'movie',?,'Fixture','','','{}','en',0)",(MOVIE,))
        db.execute("INSERT INTO resources(id,root_id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,work_id,binding_origin,episode_mapping_origin,extra_status,extra_origin,created_at) VALUES(1,?,'fixture.mkv','fixture.mkv','','fixture.mkv','video',1,1,'manual','unset','non_extra','manual',0)",(scan_root,))
        db.commit()
    return root, source, scan_root


def root_lock_is_free(root):
    with (root/".streampath-cli/owner.lock").open("r+b") as lock:
        try:
            msvcrt.locking(lock.fileno(),msvcrt.LK_NBLCK,1)
        except OSError as error:
            if error.errno == 13:
                return False
            raise
        msvcrt.locking(lock.fileno(),msvcrt.LK_UNLCK,1)
        return True


def wait_until(check, timeout=18):
    end=time.monotonic()+timeout
    while time.monotonic()<end:
        value=check()
        if value:
            return value
        time.sleep(.10)
    raise AssertionError("Fixture did not reach the expected state")


def verify(payload, gui_release, base):
    cli=payload/"spc.exe"
    probe=payload/"authorization_acceptance.exe"
    env=dict(os.environ,LOCALAPPDATA=str(base/"localappdata"))
    gui_dir=base/"isolated-desktop"
    shutil.copytree(gui_release,gui_dir,ignore=shutil.ignore_patterns("stream_path_data","streampath_cli.dll","streampath-installed"))
    shutil.copyfile(payload/"streampath_cli.dll",gui_dir/"streampath_cli.dll")
    root,source,scan=fixture(cli,gui_dir)
    gui=gui_dir/"streampath.exe"
    assert b"streampath.exe" not in subprocess.check_output(["tasklist","/FI","IMAGENAME eq streampath.exe","/NH"],creationflags=subprocess.CREATE_NO_WINDOW), "A desktop session is already running."
    report={"fixture":str(root),"gui":str(gui),"sourceId":source,"scanRootId":scan}
    app=subprocess.Popen([str(gui)],cwd=gui_dir,env=env,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,
                         creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        wait_until(lambda:call_cli(cli,root,"app","status")["data"]["guiProcess"].get("pid")==app.pid)
        wait_until(lambda:not root_lock_is_free(root))
        with Wire(probe,env,base) as client:
            client.open()
            def start_when_bridge_ready():
                commit=create_proposal(cli,root,source,"balanced-online")
                reply=client.begin(root,commit)[1]
                if reply.get("result",{}).get("structuredContent",{}).get("error",{}).get("code") in {"DATA_BUSY","CONFLICT"}:
                    return None
                return tool(reply)["data"]["playlistId"]
            playlist=wait_until(start_when_bridge_ready)
            assert playlist and call_cli(cli,root,"playlist","get",playlist)["data"]["playlist"]["name"]=="balanced-online"
            batch={"route":"online-only","operation":{"operation":"scan-root","rootId":scan}}
            before=snapshot(root)
            prompt=client.form(root,batch)
            assert "Scan media library" in prompt["params"]["message"]
            tool(client.answer(prompt,DECLINE),"APPROVAL_DECLINED")
            assert snapshot(root)==before
            prompt=client.form(root,batch)
            config_path=root/"config/stream_path_config.json"
            original=config_path.read_bytes()
            changed=json.loads(original)
            changed["localRoots"][0]["path"]=str(gui_dir/"a-different-location")
            try:
                config_path.write_text(json.dumps(changed,ensure_ascii=False),encoding="utf-8")
                tool(client.answer(prompt,ACCEPT),"MCP_REVIEW_CHANGED")
            finally:
                config_path.write_bytes(original)
            assert snapshot(root)==before
            assert policy(cli,root,"confirm-all-writes")["guiSync"]["state"]=="pending"
            proposal=create_proposal(cli,root,source,"approve-save",save=True)
            before=snapshot(root)
            prompt=client.form(root,proposal)
            assert snapshot(root)==before and "Saves the plan" in prompt["params"]["message"]
            tool(client.answer(prompt,{"action":"cancel"}),"APPROVAL_CANCELLED")
            assert snapshot(root)==before
            tool(client.answer(client.form(root,proposal),{"action":"accept"}),"APPROVAL_UNAVAILABLE")
            assert snapshot(root)==before
            result=tool(client.answer(client.form(root,proposal),ACCEPT))
            assert result["status"]=="planned" and len(snapshot(root)["plans"])==len(before["plans"])+1
            assert snapshot(root)["playlists"]==before["playlists"]

            old_config=direct_plan(cli,root,"config","config.update",{"changes":[{"key":"mcp.autonomyLevel","value":"high"}]},False)
            saved={"route":"online-only","operation":{"operation":"apply-playlist-plan","planId":old_config}}
            before=snapshot(root)
            tool(client.begin(root,saved)[1],"MCP_OPERATION_UNSUPPORTED")
            spoofed=client.request("tools/call",name="exercise_authorization",arguments={"dataDir":str(root),"proposal":proposal,"userConfirmed":True})
            assert "error" in spoofed or spoofed["result"].get("isError"), spoofed
            assert snapshot(root)==before

            policy(cli,root,"high")
            scan_result=tool(client.begin(root,batch)[1])
            assert scan_result["status"]=="accepted"
            assert call_cli(cli,root,"task","wait",scan_result["data"]["jobId"])["data"]["state"]=="completed"
            delete=change_proposal(cli,root,"delete",{"playlistId":playlist})
            prompt=client.form(root,delete)
            assert "Delete playlist" in prompt["params"]["message"]
            policy(cli,root,"confirm-all-writes")
            after_policy=snapshot(root)
            tool(client.answer(prompt,ACCEPT),("CONFLICT","MCP_REVIEW_CHANGED"))
            assert snapshot(root)==after_policy

            rename=change_proposal(cli,root,"rename",{"playlistId":playlist,"name":"approved-name"})
            prompt=client.form(root,rename)
            direct_plan(cli,root,"playlist","playlist.rename",{"playlistId":playlist,"name":"manual-edit"})
            after_edit=snapshot(root)
            tool(client.answer(prompt,ACCEPT),("CONFLICT","MCP_REVIEW_CHANGED"))
            assert snapshot(root)==after_edit and (playlist,"manual-edit") in after_edit["playlists"]
        print("PASS balanced low-risk, balanced batch denial, all-write scope, high batch, high-risk confirmation, policy and target rechecks",flush=True)

        with Wire(probe,env,base) as client, Wire(probe,env,base) as second:
            client.open(MODERN)
            second.open(MODERN)
            proposal=create_proposal(cli,root,source,"modern-original",save=True)
            before=snapshot(root)
            args, message=client.begin(root,proposal)
            form=message["result"]
            assert form["resultType"]=="input_required" and str(root) in form["inputRequests"]["userApproval"]["params"]["message"]
            tool(second.resume(args,form,ACCEPT),"APPROVAL_UNAVAILABLE")
            changed=json.loads(json.dumps(args))
            changed["proposal"]["operation"]["draft"]["payload"]["name"]="forged-scope"
            tool(client.resume(changed,form,ACCEPT),"MCP_REVIEW_CHANGED")
            tool(client.resume(args,form,ACCEPT),"APPROVAL_UNAVAILABLE")
            assert snapshot(root)==before
            args, message=client.begin(root,proposal)
            form=message["result"]
            assert tool(client.resume(args,form,ACCEPT))["status"]=="planned"
            tool(client.resume(args,form,ACCEPT),"APPROVAL_UNAVAILABLE")
        before=snapshot(root)
        with Wire(probe,env,base) as client:
            client.open()
            client.form(root,create_proposal(cli,root,source,"disconnect-deny",save=True))
            client.disconnecting = True
        assert snapshot(root)==before
        print("PASS modern scope binding, replay and cross-session rejection, and disconnect without writes",flush=True)

        with Wire(probe,env,base) as client:
            client.open()
            proposal=create_proposal(cli,root,source,"gui-exit",save=True)
            prompt=client.form(root,proposal)
            stop=call_cli(cli,root,"app","stop","--exe",gui)
            assert stop["data"]["pid"]==app.pid and app.wait(15)==0
            before=snapshot(root)
            tool(client.answer(prompt,ACCEPT),"DATA_BUSY")
            assert snapshot(root)==before and root_lock_is_free(root)
        print("PASS GUI exit after review cannot fall back to offline execution",flush=True)
    finally:
        if app.poll() is None:
            app.kill()
            app.wait(5)

    with Wire(probe,env,base) as client:
        client.open()
        propose=create_proposal(cli,root,source,"offline-approved",route="offline-exclusive")
        before=snapshot(root)
        prompt=client.form(root,propose)
        assert "Exclusive offline access" in prompt["params"]["message"] and root_lock_is_free(root)
        tool(client.answer(prompt,DECLINE),"APPROVAL_DECLINED")
        assert snapshot(root)==before
        assert tool(client.answer(client.form(root,propose),ACCEPT))["status"]=="committed"
        assert "offline-approved" in [name for _,name in snapshot(root)["playlists"]]
    file=base/"manual-backup.zip"
    call_cli(cli,root,"backup","create","--file",file)
    restore=call_cli(cli,root,"backup","restore",file)["data"]["planId"]
    before=snapshot(root)
    with Wire(probe,env,base) as client:
        client.open()
        reply=client.begin(root,{"route":"offline-exclusive","operation":{"operation":"apply-playlist-plan","planId":restore}})[1]
        tool(reply,("MCP_OPERATION_UNSUPPORTED","NOT_FOUND"))
    assert snapshot(root)==before
    print("PASS offline explicit consent, no lease while waiting, and backup restore plan rejected",flush=True)

    config_file=root/"config/stream_path_config.json"
    config=json.loads(config_file.read_text(encoding="utf-8"))
    config["mcp"]={"autonomyLevel":"invalid"}
    config_file.write_text(json.dumps(config,ensure_ascii=False),encoding="utf-8")
    before=snapshot(root)
    proposal=create_proposal(cli,root,source,"invalid-policy",route="offline-exclusive",save=True)
    with Wire(probe,env,base) as client:
        client.open()
        tool(client.begin(root,proposal)[1],"MCP_POLICY_INVALID")
    assert snapshot(root)==before and root_lock_is_free(root)
    assert call_cli(cli,root,"config","get","mcp.autonomyLevel")["data"]["status"]=="invalid"
    policy(cli,root,"confirm-all-writes")
    print("PASS invalid policy fails closed and direct CLI can repair the setting",flush=True)
    return report


if __name__ == "__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--payload",type=Path,required=True)
    parser.add_argument("--gui",type=Path,required=True)
    parser.add_argument("--temp-dir",type=Path,required=True)
    parser.add_argument("--evidence",type=Path,required=True)
    args=parser.parse_args()
    root=Path(tempfile.mkdtemp(prefix="phase3-auth-",dir=args.temp_dir))
    record=verify(args.payload.resolve(),args.gui.resolve(),root)
    args.evidence.write_text(json.dumps(record,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
