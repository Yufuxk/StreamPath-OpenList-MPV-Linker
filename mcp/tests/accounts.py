"""验收回环 Jellyfin／Emby 账号写回、同步和失败边界。"""

import argparse
from contextlib import closing, contextmanager, ExitStack
import ctypes
from ctypes import wintypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit
import uuid

from authorization import ACCEPT, DECLINE, MODERN, Wire
from changes import answer, call, form
from media import envelope


class Credential(ctypes.Structure):
    _fields_ = [("Flags", wintypes.DWORD), ("Type", wintypes.DWORD),
                ("TargetName", wintypes.LPWSTR), ("Comment", wintypes.LPWSTR),
                ("LastWritten", wintypes.FILETIME), ("CredentialBlobSize", wintypes.DWORD),
                ("CredentialBlob", ctypes.POINTER(ctypes.c_ubyte)), ("Persist", wintypes.DWORD),
                ("AttributeCount", wintypes.DWORD), ("Attributes", ctypes.c_void_p),
                ("TargetAlias", wintypes.LPWSTR), ("UserName", wintypes.LPWSTR)]


@contextmanager
def account_credential(source_id, token):
    target = "StreamPath/media-source/"+source_id
    value = json.dumps({"serverId":"home","userId":"viewer","token":token}).encode()
    buffer = (ctypes.c_ubyte*len(value)).from_buffer_copy(value)
    item = Credential(Type=1,TargetName=target,CredentialBlobSize=len(buffer),CredentialBlob=buffer,Persist=1)
    api = ctypes.windll.advapi32
    api.CredWriteW.argtypes = [ctypes.POINTER(Credential),wintypes.DWORD]
    api.CredDeleteW.argtypes = [wintypes.LPCWSTR,wintypes.DWORD,wintypes.DWORD]
    assert api.CredWriteW(ctypes.byref(item),0)
    ctypes.memset(ctypes.addressof(buffer),0,len(buffer))
    try:
        yield
    finally:
        assert api.CredDeleteW(target,1,0)


class Server(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass

    def dispatch(self):
        if self.server.kind=="jellyfin":
            accepted = f'token="{self.server.token}"' in self.headers.get("Authorization","").lower()
        else:
            accepted = self.headers.get("X-Emby-Token")==self.server.token
        if not accepted:
            self.send_error(401)
            return
        url = urlsplit(self.path)
        self.server.calls.append((self.command,url.path))
        query = parse_qs(url.query)
        movie = {"Id":"movie","Type":"Movie","Name":"Isolated server title" if not self.server.partial else "Unpublished title",
                 "MediaSources":[{"Id":"v1","Container":"mkv"},{"Id":"v2","Container":"mp4"}],"UserData":dict(self.server.state)}
        series = {"Id":"series","Type":"Series","Name":"Isolated series"}
        ep = {"Id":"ep","Type":"Episode","Name":"Isolated special","SeriesId":"series","ParentIndexNumber":0,"IndexNumber":1}

        def page(*items):
            return {"Items":items,"TotalRecordCount":len(items)}

        code = 200
        if self.command in {"POST","DELETE"}:
            key = {"/base/Users/viewer/FavoriteItems/movie":"IsFavorite","/base/Users/viewer/PlayedItems/movie":"Played"}.get(url.path)
            if key is None:
                self.send_error(404)
                return
            self.server.state[key] = self.command=="POST"
            if self.server.drop_write_reply:
                self.close_connection = True
                return
            body = {}
        elif url.path == "/base/Users/viewer":
            body = {"Id":"viewer","ServerId":"home"}
        elif url.path == "/base/Users/viewer/Views":
            body = page({"Id":"videos","Name":"Isolated library","CollectionType":"mixed"})
        elif url.path == "/base/Users/viewer/Items/movie":
            body = movie
        elif url.path == "/base/Users/viewer/Items":
            include = query.get("IncludeItemTypes",[None])[0]
            bodies = {
                "Movie,Series":page(movie,series),"Season":page({"Id":"season","SeriesId":"series","Name":"Specials","IndexNumber":0}),
                "Episode":page(ep),"Movie,Episode":page(movie,ep),"BoxSet":page({"Id":"collection","Name":"Archive collection"}),
                "Movie,Series,Episode":page(movie,ep),"Playlist":page({"Id":"list","Name":"Queue","MediaType":"Video"}),
            }
            body = bodies.get(include)
            if body is None:
                self.send_error(404)
                return
        elif url.path == "/base/Playlists/list/Items":
            if self.server.partial:
                code = 503
                body = {}
            else:
                body = page(movie,ep,movie)
        else:
            self.send_error(404)
            return
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = dispatch
    do_POST = dispatch
    do_DELETE = dispatch


def verify(payload, base, server):
    root = base/(server.kind+"-root")
    cli = payload/"spc.exe"
    envelope(cli,root,"init")
    ident = server.kind+":"+uuid.uuid4().hex
    env = dict(os.environ,LOCALAPPDATA=str(base/"localappdata"),NO_PROXY="127.0.0.1")
    with ExitStack() as cleanup, Wire(payload/"streampath-mcp.exe",env,base) as client:
        client.open(MODERN)
        revision = call(client,root,"read_history",query={"view":"status"})["revision"]
        create = {"query":{"view":"create_profile","sourceId":ident,"baseRevision":revision,"intent":"commit",
            "changes":{"kind":server.kind,"name":"Fixture account","url":f"http://127.0.0.1:{server.server_port}/base","includeInMainLibrary":True}},
                  "mode":"offline-exclusive"}
        result = answer(client,root,"edit_source",form(client,root,"edit_source",**create),**create)
        assert result["status"] == "committed"
        cleanup.enter_context(account_credential(ident,server.token))
        libraries = call(client,root,"inspect_source",query={"view":"server_libraries","sourceId":ident})["data"]["items"]
        assert libraries[0]["id"] == "videos"
        args = {"sourceId":ident}
        imported = answer(client,root,"sync_source",form(client,root,"sync_source",**args),**args)
        assert imported["status"] == "committed" and imported["data"]["workCount"] == 2
        list_id = f"server:home:viewer:{ident}:list"
        playlist = envelope(cli,root,"playlist","get",list_id)["data"]
        assert len(playlist["items"]) == 3
        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
            resource = db.execute("SELECT resource_id FROM server_items WHERE source_id=? AND item_id='movie' LIMIT 1",(ident,)).fetchone()[0]
            initial_favorites = db.execute("SELECT * FROM work_favorites").fetchall()
        check = {"query":{"view":"account_state","sourceId":ident,"resourceId":resource}}
        assert call(client,root,"inspect_source",**check)["data"]["state"]["favorite"] is False
        mutation = {"sourceId":ident,"resourceId":resource,"field":"favorite","value":True}
        before = sum(method!="GET" for method,_ in server.calls)
        answer(client,root,"set_account_state",form(client,root,"set_account_state",**mutation),DECLINE,"APPROVAL_DECLINED",**mutation)
        assert sum(method!="GET" for method,_ in server.calls)==before
        favorite = answer(client,root,"set_account_state",form(client,root,"set_account_state",**mutation),**mutation)
        assert favorite["data"]["state"]["favorite"] is True and favorite["data"]["previous"]["favorite"] is False
        assert call(client,root,"inspect_source",**check)["data"]["state"]["favorite"] is True
        watch = mutation|{"field":"watched"}
        p = form(client,root,"set_account_state",**watch)
        server.state["Played"] = True
        answer(client,root,"set_account_state",p,ACCEPT,"MCP_REVIEW_CHANGED",**watch)
        server.state["Played"] = False
        server.drop_write_reply = True
        try:
            unknown = answer(client,root,"set_account_state",form(client,root,"set_account_state",**watch),ACCEPT,"REMOTE_STATE_UNKNOWN",**watch)
        finally:
            server.drop_write_reply = False
        assert unknown["error"]["details"]["nextTool"] == "inspect_source"
        assert call(client,root,"inspect_source",**check)["data"]["state"]["watched"] is True
        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
            assert db.execute("SELECT * FROM work_favorites").fetchall()==initial_favorites
            db.execute("UPDATE catalog_preferences SET value_json='\"home:other\"' WHERE key=?",(f"server_identity:{ident}",))
            db.commit()
        call(client,root,"set_account_state",error="CONFLICT",**mutation)
        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
            db.execute("UPDATE catalog_preferences SET value_json='\"home:viewer\"' WHERE key=?",(f"server_identity:{ident}",))
            db.commit()
            baseline = db.execute("SELECT identity_key,title FROM works ORDER BY id").fetchall()
        server.partial = True
        answer(client,root,"sync_source",form(client,root,"sync_source",**args),ACCEPT,("NETWORK_ERROR","PARTIAL_FAILURE","TIMEOUT"),**args)
        with closing(sqlite3.connect(root/"library/film_catalog.db")) as db:
            assert db.execute("SELECT identity_key,title FROM works ORDER BY id").fetchall()==baseline
            assert all(server.token not in str(row) for row in db.execute("SELECT before_json,after_json,result_json FROM cli_commits"))
        record={"sourceId":ident,"imported":imported,"favorite":favorite,"remoteUnknown":unknown,"partialPreserved":True,"requests":server.calls}
        assert server.token not in json.dumps(record)
        return record


if __name__ == "__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    for option in ("payload","temp-dir","evidence"):
        parser.add_argument("--"+option,required=True,type=Path)
    args=parser.parse_args()
    base=Path(tempfile.mkdtemp(prefix="mcp-accounts-",dir=args.temp_dir))
    records={}
    for kind in ("jellyfin","emby"):
        with ThreadingHTTPServer(("127.0.0.1",0),Server) as server:
            server.kind,server.token,server.calls,server.state,server.partial=kind,uuid.uuid4().hex,[],{"Played":False,"IsFavorite":False},False
            server.drop_write_reply=False
            thread=threading.Thread(target=server.serve_forever,daemon=True)
            thread.start()
            try:
                records[kind]=verify(args.payload.resolve(),base,server)
                print(f"PASS {kind}: snapshot, rejected and approved account write, read-back, local favorite isolation and incomplete pull",flush=True)
            finally:
                server.shutdown()
                thread.join(5)
    args.evidence.write_text(json.dumps(records,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
