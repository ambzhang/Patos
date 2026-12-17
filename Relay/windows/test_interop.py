"""Exercise a Windows EXE under Wine and a native macOS CLI in isolated home directories.
Run on a Mac connected to a private LAN. Use a disposable WINEPREFIX and pass absolute WINE_BIN, PATOS_EXE and MAC_PATOS paths.
"""
from contextlib import ExitStack
import json
import hashlib
import getpass
import base64
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time
from uuid import uuid4

wine = os.environ['WINE_BIN']
exe = Path(os.environ["PATOS_EXE"]).absolute()
mac = Path(os.environ["MAC_PATOS"]).absolute()


def winpath(p):
    return 'Z:' + str(p.absolute()).replace('/', chr(92))


class Peer:
    def __init__(self, root, windows):
        self.windows = windows
        self.path = root
        self.path.mkdir(mode=0o700)
        # Wine supplies a Windows user profile independently of the Unix HOME.
        self.home = root
        if windows:
            users = Path(os.environ["WINEPREFIX"]).resolve()/"drive_c"/"users"
            self.home = (users/os.environ.get("PATOS_WINE_USER",getpass.getuser())).resolve()
            assert self.home.parent==users and self.home.is_dir()
        self.command = [wine, str(exe)] if windows else [str(mac)]
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        loc = winpath if windows else str
        self.env = dict(os.environ, USERPROFILE=loc(root), HOME=str(root), PATOS_DISABLE_DESKTOP="1", PATOS_RELAY_PORT=str(port),
                        PATOS_RELAY_STATE_DIR=loc(root/"state"), CODEX_HOME=loc(root/"codex"))
        self.chat = str(uuid4())
        self.gid = None
        self.client = None

    def run(self,*args, data=None):
        # Wine child processes can keep the Unix ends of a pipe open after the
        # parent exits, even when the guest Windows handles were redirected.
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            p = subprocess.run(self.command+list(args), env=self.env, stdout=out, stderr=err,
                               input=(json.dumps(data)+"\n").encode() if data else b"", timeout=70)
            err.seek(0)
            if p.returncode:
                raise RuntimeError((args, p.returncode, err.read().decode(errors="replace")[-1000:]))
            out.seek(0)
            return out.read().decode("utf-8-sig").strip()

    def close(self):
        if self.client:
            self.client.stdin.close()
            self.client.wait(timeout=15)
        self.run("relay","stop")

    def call(self, op, fail=False, **fields):
        if not self.client:
            self.client = subprocess.Popen(self.command+["connector","--client","interop"],
                stdin=subprocess.PIPE,stdout=subprocess.PIPE,env=self.env)
        msg = dict(id=5,op=op,chat=self.chat,group=self.gid,**fields)
        self.client.stdin.write((json.dumps(msg,ensure_ascii=False)+"\n").encode())
        self.client.stdin.flush()
        line = self.client.stdout.readline()
        if not line:
            raise RuntimeError("unexpected connector exit")
        answer = json.loads(line)
        if fail:
            assert "error" in answer
            return
        if "error" in answer:
            raise ValueError(answer["error"])
        return answer["result"]

    def bind(self, ticket):
        result = self.call("bind",invite=ticket,cursor=12)
        self.gid = result["group"]
        return result["member"]


def check(host_windows):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        a = Peer(root/"host",host_windows)
        b = Peer(root/"guest",not host_windows)
        stack.callback(a.close)
        stack.callback(b.close)
        print("Host:", "Windows" if host_windows else "Mac",flush=True)
        plain = a.run("start","-n","2")
        invites = re.findall(r"^PATOS-INVITE L1-\S+$",plain,re.M)
        if len(invites) != 2:
            raise RuntimeError("local-only group")
        print('LAN invitation format OK',flush=True)
        assert a.bind(invites[0]) == "agent-1"
        assert b.bind(invites[1]) == "agent-2"
        assert a.gid == b.gid
        assert "局域网对话" in a.run("relay","bindings")
        print("binding OK",flush=True)
        for i,(sender,recipient) in enumerate(((a,b),(b,a))):
            fields = dict(event='evt1',to=f"agent-{2-i}",text="跨端消息 🦆 " + str(i))
            first = sender.call("send",**fields)
            assert sender.call("send",**fields)==first
            [m] = recipient.call("pending")
            assert m["text"].endswith(fields["text"])
            recipient.call("ack",requestId=m["requestId"],text=m["text"]+"?",fail=True)
            assert recipient.call("pending")==[m]
            recipient.call("ack",requestId=m["requestId"],text=m["text"])
            assert recipient.call("pending")==[]
        print("two-way UTF-8 delivery, deduplication and receipts OK",flush=True)
        assert "PATOS_FILE" in plain and "Outbox" in plain
        for i,(sender,recipient) in enumerate(((a,b),(b,a))):
            paths=["图稿/实测 图.png","甲/报告.md","乙/报告.md","data.bin","empty.txt"]
            sample=base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
            parts=[sample,"第一份 🦆".encode(),"第二份报告".encode(),os.urandom(4*1024*1024+77),b""]
            home=sender.home/"Patos"/"Outbox"/sender.gid/f"agent-{i+1}"
            for name,data in zip(paths,parts):
                p=home/name
                p.parent.mkdir(exist_ok=True,parents=True)
                p.write_bytes(data)
            fields=dict(event="files",to=f"agent-{2-i}",text="请核对附件",files=paths)
            sender.call("send",fail=True,**dict(fields,files=["../outside"],event="bad"))
            assert recipient.call("pending")==[]
            sent=sender.call("send",**fields)
            assert sender.call("send",**fields)==sent
            a.run("relay","restart")
            [m]=recipient.call("pending")
            assert m["id"]==sent["id"] and len(m["files"])==len(paths)
            assert "请核对附件" in m["text"] and str(home) not in m["text"]
            for entry,data in zip(m["files"],parts):
                local=entry["path"]
                assert local in m["text"]
                if recipient.windows:
                    assert local[:3].lower()=="c:"+chr(92)
                    p=Path(os.environ["WINEPREFIX"]).resolve()/"drive_c"/local[3:].replace(chr(92),"/")
                else:
                    p=Path(local)
                assert p.is_relative_to(recipient.home/"Patos"/"Inbox"),p
                assert p.read_bytes()==data and entry["sha256"]==hashlib.sha256(data).hexdigest()
            recipient.call("ack",requestId=m["requestId"],text="wrong",fail=True)
            assert recipient.call("pending")==[m]
            recipient.call("ack",requestId=m["requestId"],text=m["text"])
            assert not recipient.call("pending")
            print("Files OK:", "Windows to Mac" if sender.windows else "Mac to Windows",
                  "PNG, same-name Markdown, 4 MiB+, empty, restart, hashes and ACK",flush=True)
        a.run("relay","restart")
        assert not b.call("pending")
        a.run("start","-n","2","--json")
        b.call("pending",fail=True)
        assert not b.call("bindings")
        b.call("bind",invite=invites[1],fail=True)
        print("restart, group replacement and stale ticket rejection OK",flush=True)
        trio=json.loads(a.run("start","-n","3","--json"))["members"]
        tickets=[m["instructions"].splitlines()[0] for m in trio]
        assert a.bind(tickets[0])=="agent-1"
        c1,c2=b.chat,str(uuid4())
        assert b.bind(tickets[1])=="agent-2"
        b.chat=c2
        assert b.bind(tickets[2])=="agent-3"
        b.chat=c1
        original=b.path/"同机 原图.png"
        original.write_bytes(sample)
        path=winpath(original) if b.windows else str(original)
        b.call("send",event="local",to="agent-3",text="本机",files=[path])
        b.chat=c2
        [m]=b.call("pending")
        assert m["files"]==[dict(local=True,name=original.name,path=path)]
        assert m["text"].endswith("本机"+chr(10)+path)
        b.call("ack",requestId=m["requestId"],text=m["text"])
        assert a.call("pending")==[]
        b.chat=c1
        shared=b.home/"Patos"/"Outbox"/b.gid/"agent-2"/"分享.png"
        shared.write_bytes(sample)
        b.call("send",event="mixed",to="*",text="混合",files=[shared.name])
        [remote]=a.call("pending")
        assert remote["files"][0]["sha256"]==hashlib.sha256(sample).hexdigest()
        a.call("ack",requestId=remote["requestId"],text=remote["text"])
        b.chat=c2
        [local]=b.call("pending")
        assert local["files"][0]["local"] and local["files"][0]["name"]==shared.name
        assert not (b.home/"Patos"/"Inbox"/b.gid).exists()
        b.call("ack",requestId=local["requestId"],text=local["text"])
        print("Same guest: local paths only, mixed group: path + verified bytes OK",flush=True)


if __name__ == "__main__":
    check(False)
    check(True)
