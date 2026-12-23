"""Use separate stores and processes over the Mac's real private interface, never live chats."""
from concurrent.futures import ThreadPoolExecutor
from ipaddress import IPv4Address, IPv4Interface
import json
import os
from pathlib import Path
import re
import socket
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import uuid4

import desktop_bridge
import lan_relay as lan
from portable_relay import State


TOOL = Path(os.environ.get("PATOS_TEST_EXECUTABLE") or Path(__file__).with_name("patos"))


class AddressTests(unittest.TestCase):
    def test_unavailable_second_interface_keeps_first_listener(self):
        from unittest.mock import Mock
        first = IPv4Interface("192.168.7.42/24")
        second = IPv4Interface("192.168.8.42/24")
        server = Mock(iface=first, endpoint="first")
        listener = lan.Listener(None)
        with patch.object(lan, "interfaces", return_value=[first, second]), \
                patch.object(lan, "PeerServer", side_effect=[server, OSError("unavailable")]), \
                patch.object(lan.threading, "Thread"), patch.object(lan.sys, "stderr"):
            self.assertEqual(listener.prepare(str(first.ip)), "first")
            self.assertEqual(listener.prepare(str(second.ip)), "")
            self.assertEqual(listener.prepare("off"), "")
            self.assertEqual(listener.endpoint, "first")
            server.shutdown.assert_not_called()
            listener.close()
            server.shutdown.assert_called_once()

    def test_private_subnet_only(self):
        subnet = IPv4Interface("192.168.2.20/24").network
        for ip in ("0.0.0.0", "127.0.0.1", "169.254.169.254", "192.168.2.255", "192.168.2.0",
                   "192.168.3.20", "224.0.0.1", "198.18.0.1", "8.8.8.8"):
            self.assertFalse(lan.adjacent(IPv4Address(ip), subnet))
        self.assertTrue(lan.adjacent(IPv4Address("192.168.2.6"), subnet))
        for field in ("7f0000011e62", "c0a802060050", "080808081e62"):
            with self.assertRaises(ValueError):
                lan.unpack("L1-" + field + "a"*64 + "-")
        lan.peer_networks.cache_clear()
        self.addCleanup(lan.peer_networks.cache_clear)
        with patch.object(lan, "interfaces", return_value=[IPv4Interface("10.1.1.2/24")]), \
             patch("socket.create_connection") as connect:
            with self.assertRaises(ValueError):
                lan.request("L1-c0a802061e62" + "a"*64 + "-", {})
            connect.assert_not_called()


@unittest.skipUnless(lan.interfaces(), "Requires a private macOS Wi-Fi or Ethernet interface")
class LANTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.env = []
        # The relay binds the same port on loopback AND the selected LAN IP.
        # Probe both, holding the three port reservations until all are chosen.
        probes = []
        for i in range(3):
            probe = socket.socket()
            self.addCleanup(probe.close)
            probe.bind(("", 0))
            probes.append(probe)
            port = probe.getsockname()[1]
            folder = root/str(i)
            folder.mkdir(mode=0o700)
            env = dict(os.environ, HOME=str(folder), CODEX_HOME=str(folder/"codex"),
                       PATOS_DISABLE_DESKTOP="1", PATOS_RELAY_STATE_DIR=str(folder/"relay"),
                       PATOS_RELAY_PORT=str(port), PATOS_LAN_IP=str(lan.interfaces()[0].ip))
            self.env.append(env)
            self.addCleanup(self.cli, i, "relay", "stop")
        self.host = State(self.env[0]["PATOS_RELAY_STATE_DIR"], self.env[0]["PATOS_RELAY_PORT"])
        self.guest = State(self.env[1]["PATOS_RELAY_STATE_DIR"], self.env[1]["PATOS_RELAY_PORT"])
        for probe in probes:
            probe.close()
        stdout = self.cli(0, "start", "-n", "2")
        if "局域网中继" not in stdout:
            # Avoid spilling invitation text into a failed test report.
            diagnostics = (self.host.path/"relay.log").read_text()
            self.fail("LAN listener unavailable. " + " ".join(
                line for line in diagnostics.splitlines() if line.startswith("LAN listener:")))
        self.invites = re.findall(r"^PATOS-INVITE L1-\S+$", stdout, re.M)
        self.assertEqual(len(self.invites), 2)
        self.endpoint = self.invites[0].split()[1][:-32]

    def cli(self, device, *argv, payload=None):
        result = subprocess.run([TOOL, *argv], env=self.env[device], text=True, capture_output=True,
                                input=json.dumps(payload)+"\n" if payload else None, timeout=18)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def call(self, device, op, fail=False, **kw):
        msg = dict(id=1, op=op, **kw)
        out = json.loads(self.cli(device, "connector", "--client", "fixture", payload=msg))
        if fail:
            self.assertIn("error", out)
            return out["error"]
        self.assertNotIn("error", out)
        return out["result"]

    def bind(self, device, slot, chat, fail=False):
        result = self.call(device, "bind", chat=chat, invite=self.invites[slot], cursor=4, fail=fail)
        if fail:
            return result
        self.assertEqual(result["member"], "agent-" + str(slot+1))
        return dict(chat=chat, group=result["group"])

    def test_pair_restart_receipts_rotation(self):
        self.assertFalse(self.guest.mailbox.database.exists())
        b = self.bind(1, 1, "guest")
        a = self.bind(0, 0, "host")
        self.assertEqual(a["group"], b["group"])
        self.assertIn("局域网对话", self.cli(0, "relay", "bindings"))
        self.assertNotIn("guest", self.cli(0, "relay", "bindings"))
        self.assertEqual(self.bind(1, 1, "guest"), b)
        self.bind(2, 1, "guest", fail=True)
        self.bind(0, 1, "other", fail=True)
        self.assertFalse((self.guest.path/"groups").exists())
        for i, (sender, rcpt) in enumerate(((a,b), (b,a))):
            fields = dict(event="same", to="agent-"+str(2-i), text="测试文本 " + str(i), **sender)
            sent = self.call(i, "send", **fields)
            self.assertEqual(self.call(i, "send", **fields), sent)
            self.cli(i, "relay", "restart")
            m, = self.call(1-i, "pending", **rcpt)
            self.assertTrue(m["text"].endswith("\n"+fields["text"]))
            self.call(1-i, "ack", **rcpt, requestId=m["requestId"], text=m["text"]+"?", fail=True)
            self.assertEqual([m], self.call(1-i, "pending", **rcpt))
            self.call(1-i, "ack", **rcpt, requestId=m["requestId"], text=m["text"])
            self.assertEqual([], self.call(1-i, "pending", **rcpt))
        self.cli(0, "relay", "stop")
        self.call(1, "pending", **b, fail=True)
        self.assertEqual(len(self.call(1, "bindings")), 1)
        self.cli(0, "start")
        self.assertEqual([], self.call(1, "pending", **b))
        self.cli(0, "start", "-n", "2", "--json")
        self.call(1, "send", **b, event="after", to="agent-1", text="stale", fail=True)
        self.assertEqual(self.call(1, "bindings"), [])
        self.bind(1, 1, "guest", fail=True)

    def test_parallel_lan_groups_and_local_only_creation_keep_other_routes(self):
        a = self.bind(0, 0, "first-host")
        b = self.bind(1, 1, "first-guest")
        output = self.cli(0, "start", "-n", "2", "-p", "研发")
        self.invites = re.findall(r"^PATOS-INVITE L1-\S+$", output, re.M)
        c = self.bind(0, 0, "other-host")
        d = self.bind(1, 1, "other-guest")
        self.assertIn("研发 · 已绑定 2/2", self.cli(0, "relay", "list"))
        self.env[0]["PATOS_LAN_IP"] = "off"
        self.cli(0, "start", "-n", "2", "-p", "本机")
        self.cli(1, "start", "-n", "2", "-p", "本机")
        self.assertEqual(len(self.call(1, "bindings")), 2)
        self.call(0, "send", **a, event="same", to="agent-2", text="first")
        self.call(0, "send", **c, event="same", to="agent-2", text="second")
        for receiver, expected in ((b, "first"), (d, "second")):
            msg, = self.call(1, "pending", **receiver)
            self.assertTrue(msg["text"].endswith("\n" + expected))
        self.cli(0, "relay", "restart")
        self.cli(0, "relay", "close", "-p", "研发")
        self.call(1, "pending", **d, fail=True)
        self.call(1, "send", **b, event="after", to="agent-1", text="reply")
        msg, = self.call(0, "pending", **a)
        self.assertTrue(msg["text"].endswith("\nreply"))

    def test_pin_replay_and_only_invited_members(self):
        corrupt = self.endpoint[:15] + ("0" if self.endpoint[15]!="0" else "1") + self.endpoint[16:]
        bad = self.invites[0].replace(self.endpoint, corrupt)
        self.assertIn("证书", self.call(1, "bind", chat="guest", invite=bad, fail=True))
        with self.host.mailbox.connect() as db:
            self.assertFalse(db.execute("SELECT 1 FROM desktop_invites WHERE used_by IS NOT NULL").fetchone())
            db.execute("UPDATE desktop_invites SET expires=0 WHERE member='agent-1'")
        self.bind(1, 0, "guest", fail=True)
        with self.assertRaises(ValueError):
            lan.request(self.endpoint, {"op":"shutdown"})
        self.assertTrue(self.host.status())
        with self.assertRaises(lan.MailboxError):
            lan.request(self.endpoint, {"op":"pending","token":"a"*43})
        with ThreadPoolExecutor(max_workers=2) as pool:
            def race(i):
                return json.loads(self.cli(i, "connector", "--client", "race", payload={
                    "op":"bind","id":1,"chat":"same-id","invite":self.invites[1]}))
            replies = list(pool.map(race, (1,2)))
        self.assertEqual(sum("result" in reply for reply in replies), 1)

    def test_remote_codex_requires_user_paste_and_local_only_fallback(self):
        chat = str(uuid4())
        folder = Path(self.env[1]["CODEX_HOME"])/"sessions/2026/12/10"
        folder.mkdir(parents=True)
        file = folder/("rollout-test-"+chat+".jsonl")
        msg = {"id":1,"method":"tools/call","params":{"name":"bind_chat","_meta":{"threadId":chat},
                                                   "arguments":{"invite":self.invites[1]}}}
        def paste(body):
            with file.open("a") as f:
                print(json.dumps({"type":"response_item","payload":{"type":"message","role":"user",
                      "content":[{"type":"input_text","text":body}]}}), file=f)
            return json.loads(self.cli(1,"desktop","codex",payload=msg))["result"]
        paste_result = paste("[Patos forwarded]\n" + self.invites[1])
        self.assertTrue(paste_result.get("isError"))
        self.assertIn("agent-2",paste(self.invites[1]+"\nhello")["content"][0]["text"])
        self.env[0]["PATOS_LAN_IP"] = "off"
        result = self.cli(0, "start", "-n", "2")
        self.assertIn("仅限本机", result)
        self.assertNotIn("PATOS-INVITE L1-", result)
        self.assertNotIn("局域网中继", self.cli(0,"relay","status"))

    def test_codex_and_hook_real_protocol_synthetic_chats(self):
        chat = str(uuid4())
        file = Path(self.env[1]["HOME"])/".gemini/antigravity/brain"/chat/".system_generated/logs/transcript.jsonl"
        file.parent.mkdir(parents=True)
        file.write_text('{"type":"PLANNER_RESPONSE","content":"PATOS_SEND agent-1 old"}\n')
        hook = json.loads(self.cli(1, "desktop", "hook", payload={
            "lastUserInput": self.invites[1]+"\n测试", "conversationId":chat}))
        self.assertIn("agent-2", hook["injectSteps"][0]["systemMessage"]["systemMessage"])
        other = str(uuid4())
        folder = Path(self.env[0]["CODEX_HOME"])/"sessions/2026/12/10"
        folder.mkdir(parents=True)
        (folder/("rollout-test-"+other+".jsonl")).touch()
        resp = json.loads(self.cli(0,"desktop","codex",payload={
            "id":1,"method":"tools/call","params":{"name":"bind_chat","_meta":{"threadId":other},
                                                  "arguments":{"invite":self.invites[0]}}}))
        self.assertIn("agent-1",resp["result"]["content"][0]["text"])
        with self.host.mailbox.connect() as db:
            local = db.execute("SELECT * FROM desktop_chats").fetchone()
        with self.guest.mailbox.connect() as db:
            remote = db.execute("SELECT * FROM desktop_chats").fetchone()
        hostbox, auth = desktop_bridge.transport(self.host, local)
        guestbox, guestauth = desktop_bridge.transport(self.guest, remote)
        hostbox.send(auth, {"request_id":str(uuid4()),"text":"first"})
        inbox, = guestbox.pending(guestauth, "")["messages"]
        body = desktop_bridge.envelope(remote["gid"],inbox["id"],"agent-1","first")
        with self.guest.mailbox.connect() as db:
            db.execute("INSERT INTO desktop_submissions VALUES(?,?,?,'accepted',?)",
                       (remote["gid"],remote["member"],inbox["id"],remote["position"]))
        with file.open("a") as out:
            print(json.dumps({"type":"USER_INPUT","content":body}), file=out)
            print(json.dumps({"type":"PLANNER_RESPONSE","content":"PATOS_SEND agent-1 reply"}), file=out)
        desktop_bridge.reconcile(self.guest, remote, guestauth, guestbox)
        desktop_bridge.advance(self.guest, remote, guestauth, guestbox)
        self.assertEqual([],guestbox.pending(guestauth, "")["messages"])
        self.assertEqual(["reply"], [m["text"] for m in hostbox.pending(auth,"")["messages"]])

    def test_file_transfer_recovers_after_host_stops(self):
        from hashlib import sha256
        import relay_files as files
        self.bind(0,0,"local")
        self.bind(1,1,"guest")
        with self.guest.mailbox.connect() as db:
            row=db.execute("SELECT * FROM desktop_chats").fetchone()
        with self.host.mailbox.connect() as db:
            local=db.execute("SELECT * FROM desktop_chats").fetchone()
        remote,token=desktop_bridge.transport(self.guest,row)
        host,auth=desktop_bridge.transport(self.host,local)
        raw=os.urandom(files.CHUNK*3+15)
        def interrupted(op):
            def call(auth,method,body):
                if method==op and body["pos"]==files.CHUNK:
                    self.cli(0,"relay","stop")
                return remote.call(method,body)
            return call
        for outgoing in (True,False):
            post=dict(to="agent-1" if outgoing else "agent-2",text="LAN transfer",request_id=str(uuid4()))
            with patch.object(Path,"home",return_value=Path(self.env[1 if outgoing else 0]["HOME"])):
                (files.folder("Outbox",row if outgoing else local)/"恢复.bin").write_bytes(raw)
                if outgoing:
                    with patch.object(remote,"file",side_effect=interrupted("file_put")):
                        with self.assertRaises(ValueError):files.send(row,remote,token,post,["恢复.bin"])
                    self.cli(0,"start","--background-only")
                    self.assertFalse(host.pending(auth,"")["messages"])
                    with patch.object(remote,"file",wraps=remote.file) as events:
                        files.send(row,remote,token,post,["恢复.bin"])
                    self.assertEqual(next(c.args[2]["pos"] for c in events.call_args_list
                                          if c.args[1]=="file_put"),files.CHUNK)
                else:
                    files.send(local,host,auth,post,["恢复.bin"])
            box,key,binding=(host,auth,local) if outgoing else (remote,token,row)
            m,=box.pending(key,"limit=1")["messages"]
            with patch.object(Path,"home",return_value=Path(self.env[0 if outgoing else 1]["HOME"])):
                if not outgoing:
                    with patch.object(remote,"file",side_effect=interrupted("file_read")):
                        with self.assertRaises(ValueError):files.download(binding,box,key,m)
                    self.cli(0,"start","--background-only")
                with patch.object(box,"file",wraps=box.file) as events:
                    item,=files.download(binding,box,key,m)
                self.assertEqual(events.call_args_list[0].args[2]["pos"],0 if outgoing else files.CHUNK)
                self.assertEqual(item["sha256"],sha256(raw).hexdigest())
                self.assertEqual(Path(item["path"]).read_bytes(),raw)
                box.acknowledge(key,{"id":m["id"]})

    def test_same_guest_paths_and_mixed_broadcast(self):
        plain=self.cli(0,"start","-n","3")
        self.invites=re.findall(r"^PATOS-INVITE L1-\S+$",plain,re.M)
        host=self.bind(0,0,"host")
        a=self.bind(1,1,"guest-1")
        b=self.bind(1,2,"guest-2")
        src=Path(self.env[1]["HOME"])/"原始图像.png"
        src.write_bytes(os.urandom(100))
        def ack(device,ref,m):
            return self.call(device,"ack",**ref,requestId=m["requestId"],text=m["text"])
        self.call(1,"send",**a,event="direct",to="agent-3",files=[str(src)],text="原件")
        m,=self.call(1,"pending",**b)
        self.assertEqual(m["files"][0]["path"],str(src))
        self.assertTrue(m["files"][0]["local"])
        with self.host.mailbox.connect() as db:
            self.assertFalse(db.execute("SELECT 1 FROM relay_batches").fetchone())
            self.assertFalse(db.execute("SELECT 1 FROM relay_local_paths").fetchone())
            self.assertNotIn(str(src),db.execute("SELECT text FROM relay_messages").fetchone()[0])
        ack(1,b,m)
        self.call(1,"send",**a,event="private",to="agent-1",files=[str(src)],text="拒绝",fail=True)
        self.assertFalse(self.call(0,"pending",**host))
        shared=src.parent/"Patos"/"Outbox"/a["group"]/"agent-2"/"分享.png"
        shared.write_bytes(src.read_bytes())
        self.call(1,"send",**a,event="mixed",to="*",files=[shared.name],text="混合广播")
        remote,=self.call(0,"pending",**host)
        local,=self.call(1,"pending",**b)
        self.assertEqual(Path(remote["files"][0]["path"]).read_bytes(),src.read_bytes())
        self.assertNotIn(str(shared),remote["text"])
        self.assertIn("sha256",remote["files"][0])
        self.assertTrue(local["files"][0]["local"])
        self.assertTrue(shared.samefile(local["files"][0]["path"]))
        self.assertFalse((src.parent/"Patos/Inbox").exists())
        ack(0,host,remote)
        with self.host.mailbox.connect() as db:
            self.assertFalse(db.execute("SELECT 1 FROM relay_chunks").fetchone())
        ack(1,b,local)
