"""Exercise a Windows EXE under Wine and a native macOS CLI in isolated home directories.
Run on a Mac connected to a private LAN. Use a disposable WINEPREFIX and pass absolute WINE_BIN, PATOS_EXE and MAC_PATOS paths.
"""
from concurrent.futures import ThreadPoolExecutor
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
            s.bind(("", 0))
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
        msg = dict(id=5, op=op, chat=self.chat, group=self.gid)
        msg.update(fields)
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
            receipts = json.loads(sender.run("relay", "receipts", "--json"))
            assert any(r["id"] == first["id"] and r["state"] == "queued" for r in receipts)
            assert fields["text"] not in str(receipts)
            [m] = recipient.call("pending")
            assert m["text"].endswith(fields["text"])
            recipient.call("ack",requestId=m["requestId"],text=m["text"]+"?",fail=True)
            assert recipient.call("pending")==[m]
            recipient.call("ack",requestId=m["requestId"],text=m["text"])
            assert recipient.call("pending")==[]
            receipts = json.loads(sender.run("relay", "receipts", "--json"))
            assert any(r["id"] == first["id"] and r["state"] == "delivered" for r in receipts)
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


def check_named_groups():
    """Each endpoint hosts two groups and joins the other endpoint's two groups."""
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        mac_peer = Peer(root/"mac", False)
        win_peer = Peer(root/"windows", True)
        peers = [mac_peer, win_peer]
        for peer in peers:
            stack.callback(peer.close)
        groups = []
        for name, count in (("设计", 2), ("QA Team", 3)):
            for host, guest in (peers, reversed(peers)):
                result = json.loads(host.run("start", "-p", name, "-n", str(count), "--json"))
                assert result["name"] == name and len(result["members"]) == count
                sessions = []
                for slot, invite in enumerate(result["members"]):
                    machine = host if slot == 0 else guest
                    ticket = invite["instructions"].splitlines()[0]
                    assert ticket.startswith("PATOS-INVITE L1-")
                    chat = str(uuid4())
                    bound = machine.call("bind", chat=chat, invite=ticket, cursor=0)
                    assert bound["member"] == f"agent-{slot+1}"
                    sessions.append((machine, dict(chat=chat, group=bound["group"])))
                assert len({ref["group"] for _, ref in sessions}) == 1
                groups.append(sessions)
        assert len({g[0][1]["group"] for g in groups}) == 4
        for peer in peers:
            listing = json.loads(peer.run("relay", "list", "--json"))
            assert {(g["name"], g["bound"], g["count"]) for g in listing} == {
                ("设计", 2, 2), ("QA Team", 3, 3)}
            assert len(peer.call("bindings")) == 5
        print("4 concurrent LAN groups, 10 chats, identical group names on opposite hosts OK", flush=True)

        # One persistent connector per host. Drive both concurrently, sharing event
        # IDs and filenames to exercise per-group idempotency and queue isolation.
        def send_from(peer):
            for index, sessions in enumerate(groups):
                for slot, (machine, ref) in enumerate(sessions[:2]):
                    if machine is not peer:
                        continue
                    payload = f"消息-{index}-{slot}"
                    filename = "报告.txt"
                    folder = peer.home/"Patos"/"Outbox"/ref["group"]/f"agent-{slot+1}"
                    (folder/filename).write_text(payload, encoding="utf-8")
                    fields = dict(event="same", to=f"agent-{2-slot}", text=payload,
                                  files=[filename], **ref)
                    sent = peer.call("send", **fields)
                    assert peer.call("send", **fields) == sent
        with ThreadPoolExecutor(max_workers=2) as workers:
            list(workers.map(send_from, peers))

        for peer in peers:
            peer.run("relay", "restart")
        for index, sessions in enumerate(groups):
            for slot, (peer, ref) in enumerate(sessions):
                messages = peer.call("pending", **ref)
                if slot == 2:
                    assert not messages
                    continue
                message, = messages
                expected = f"消息-{index}-{1-slot}"
                assert expected in message["text"]
                entry, = message["files"]
                assert entry["sha256"] == hashlib.sha256(expected.encode()).hexdigest()
                local = entry["path"]
                if peer.windows:
                    assert local[:3].lower() == "c:" + chr(92)
                    file = Path(os.environ["WINEPREFIX"]).resolve()/"drive_c"/local[3:].replace(chr(92), "/")
                else:
                    file = Path(local)
                assert file.is_relative_to(peer.home/"Patos"/"Inbox"/ref["group"])
                assert file.read_bytes() == expected.encode()
                peer.call("ack", requestId=message["requestId"], text=message["text"], **ref)
                assert not peer.call("pending", **ref)
        print("8 simultaneous transfers: both directions, deduplication, isolated files, restart + ACK OK", flush=True)

        for index, sessions in enumerate(groups):
            sender, ref = sessions[0]
            sender.call("send", event="broadcast", to="*", text=f"广播-{index}", **ref)
        mac_peer.run("start", "-p", "设计", "-n", "2", "--json")
        win_peer.run("relay", "close", "-p", "QA Team")
        for index, sessions in enumerate(groups):
            for recipient, ref in sessions[1:]:
                if index in (0, 3):
                    recipient.call("pending", fail=True, **ref)
                else:
                    message, = recipient.call("pending", **ref)
                    assert message["text"].endswith(f"广播-{index}")
                    recipient.call("ack", requestId=message["requestId"], text=message["text"], **ref)
                    recipient.call("send", event="after", to="agent-1", text="仍在线", **ref)
                    host, host_ref = sessions[0]
                    reply, = host.call("pending", **host_ref)
                    assert reply["text"].endswith("仍在线")
                    host.call("ack", requestId=reply["requestId"], text=reply["text"], **host_ref)
        print("Single-group rotation and closure: stale routes revoked, other groups still deliver OK", flush=True)


def check_truncated(windows):
    """Exercise the installed Antigravity hook + worker with no real desktop chats."""
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        sender = Peer(root/"sender", windows)
        host = Peer(root/"host", not windows)
        stack.callback(host.close)
        stack.callback(sender.close)
        data = json.loads(host.run("start", "-n", "2", "--json"))
        ticket = [entry["instructions"] for entry in data["members"]]
        assert host.bind(ticket[1].splitlines()[0]) == "agent-2"
        folder = sender.home/".gemini/antigravity/brain"/sender.chat/".system_generated/logs"
        folder.mkdir(parents=True)
        brief = folder/"transcript.jsonl"
        full = folder/"transcript_full.jsonl"
        def append(file, row):
            with file.open("a", encoding="utf-8") as stream:
                print(json.dumps(row, ensure_ascii=False), file=stream)
        old = dict(type="PLANNER_RESPONSE", content="PATOS_SEND agent-2 old")
        append(brief, old)
        append(full, old)
        hook = json.loads(sender.run("desktop", "hook", data=dict(
            conversationId=sender.chat, lastUserInput=ticket[0])))
        assert "agent-1" in hook["injectSteps"][0]["systemMessage"]["systemMessage"]
        worker = subprocess.Popen(sender.command + ["desktop", "sidecar"], env=sender.env,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        try:
            common = dict(type="PLANNER_RESPONSE", step_index=2, created_at="test", status="DONE")
            start, middle, end = "A"*2048, "\nPATOS_SEND agent-2 " + "中文 🦆"*500, "B"*2048
            append(brief, dict(common, truncated_fields=["content"],
                               content=start+"\n<truncated %d bytes>\n"%len(middle.encode())+end))
            time.sleep(2)
            assert not host.call("pending")
            append(full, dict(common, content=start+middle+end))
            for _ in range(60):
                messages = host.call("pending")
                if messages:
                    break
                time.sleep(0.5)
            message, = messages
            assert message["text"].partition("\n")[2] == "中文 🦆"*500 + end
            host.call("ack", requestId=message["requestId"], text=message["text"])
            rows = json.loads(sender.run("relay","receipts","--json"))
            assert len(rows)==1 and rows[0]["state"]=="delivered"
            assert not host.call("pending")
            print(("Windows" if windows else "Mac") +
                  " sidecar: long delayed transcript, exact UTF-8, no history, one receipt OK", flush=True)
        finally:
            worker.terminate()
            worker.wait(timeout=20)


if __name__ == "__main__":
    check(False)
    check(True)
    check_named_groups()
    check_truncated(False)
    check_truncated(True)
