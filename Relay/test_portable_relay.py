import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor, TimeoutError
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener
from uuid import uuid4


from desktop_bridge import bind_owner
from portable_relay import State


TOOL = Path(os.environ.get("PATOS_TEST_EXECUTABLE") or Path(__file__).with_name("patos"))
HTTP = build_opener(ProxyHandler({}))


class PortableRelayTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        self.url = f"http://127.0.0.1:{port}"
        self.environment = dict(os.environ, PATOS_DISABLE_DESKTOP="1", PATOS_RELAY_STATE_DIR=str(self.root), PATOS_RELAY_PORT=str(port))
        self.addCleanup(self.cli, "relay", "stop")

    def cli(self, *arguments, check=True):
        result = subprocess.run(
            [TOOL, *arguments], env=self.environment, capture_output=True, text=True, timeout=15,
        )
        if check:
            self.assertEqual(result.returncode, 0, f"{arguments}: {result.stderr}")
        return result

    def call(self, path, member=None, data=None):
        auth = {"Authorization": "Bearer " + member["token"]} if member else {}
        body = None if data is None else json.dumps(data).encode()
        request = Request(self.url + path, data=body, headers=dict(auth, **{"Content-Type": "application/json"}))
        try:
            response = HTTP.open(request, timeout=5)
        except HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response)

    def group(self, *argv):
        previous = set((self.root / "groups").glob("*"))
        result = self.cli(*argv)
        (created,) = set((self.root / "groups").glob("*")) - previous
        configs = []
        for path in sorted(created.glob("*.json")):
            config = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertNotIn(config["token"], result.stdout)
            prompt = path.with_suffix(".md").read_text(encoding="utf-8")
            self.assertNotIn(config["token"], prompt)
            configs.append(config)
        self.assertEqual(result.stdout.count("的原文"), len(configs))
        return configs

    def test_settings_start_and_terminal_share_group_and_invitation_format(self):
        for options in (("--json",), ("-n", "1", "--json"), ("-n", "33", "--json")):
            self.assertNotEqual(self.cli("start", *options, check=False).returncode, 0)
        self.assertFalse((self.root / "groups").exists())
        seen = set()
        for n in (2, 3, 32):
            result = self.cli("start", "-n", str(n), "--json")
            group = json.loads(result.stdout)
            directory = Path(group["directory"])
            self.assertNotIn(directory, seen)
            seen.add(directory)
            members = group["members"]
            self.assertEqual([m["name"] for m in members], [f"Agent {i}" for i in range(1, n + 1)])
            codes = set()
            for i, member in enumerate(members, 1):
                body = member["instructions"]
                code = body.splitlines()[0]
                self.assertTrue(code.startswith("PATOS-INVITE "))
                self.assertNotIn(code, codes)
                codes.add(code)
                self.assertEqual(body + "\n", (directory / f"agent-{i}.md").read_text())
                self.assertNotIn(json.loads((directory / f"agent-{i}.json").read_text())["token"], result.stdout)
        result = self.cli("start", "-n", "2")
        new_dir, = set((self.root / "groups").iterdir()) - seen
        for i in (1, 2):
            body = (new_dir / f"agent-{i}.md").read_text().rstrip("\n")
            self.assertIn(f"发给「Agent {i}」的原文\n\n{body}", result.stdout)
        self.assertEqual(self.cli("relay", "status").returncode, 0)

    def test_three_desktop_connectors_route_ack_and_recover_after_restart(self):
        a, b, c = self.group("start", "-n", "3")
        self.assertEqual(self.call("/v2/members")[0], 401)
        self.assertEqual(self.call("/shutdown", a, {})[0], 401)
        request = {"request_id": str(uuid4()), "to": c["member_id"], "text": "给第三方"}
        with ThreadPoolExecutor(max_workers=5) as workers:
            sent = list(workers.map(lambda _: self.call("/v2/messages", a, request), range(10)))
        self.assertEqual([code for code, _ in sent].count(201), 1)
        self.assertEqual({code for code, _ in sent}, {200, 201})
        (message_id,) = {body["id"] for _, body in sent}
        self.assertEqual(self.call("/v2/messages", a, dict(request, to=b["member_id"]))[0], 409)
        self.assertEqual(self.call("/v2/messages", b)[1], {"messages": []})

        self.cli("relay", "restart")
        self.assertEqual(self.call("/v2/messages", c)[1]["messages"][0]["text"], "给第三方")
        status_url = "/v2/receipts?request_id=" + request["request_id"]
        self.assertIsNone(self.call(status_url, a)[1]["recipients"][0]["delivered_at"])
        self.assertEqual(self.call(status_url, b)[0], 404)
        ack = self.call("/v2/ack", c, {"id": message_id})
        self.assertEqual(ack[0], 200)
        self.assertEqual(ack, self.call("/v2/ack", c, {"id": message_id}))
        self.assertEqual(self.call("/v2/messages", c)[1], {"messages": []})
        self.assertEqual(self.call(status_url, a)[1]["recipients"][0]["delivered_at"], ack[1]["delivered_at"])

    def test_named_groups_are_independent_across_restart_rotation_and_close(self):
        self.environment["PATOS_LAN_IP"] = "off"
        first, second = self.group("start", "-p", "设计", "-n", "2")
        server = self.call("/status")[1]["instance"]
        other, peer, extra = self.group("start", "-n", "3", "-p", "工程 2")
        self.assertEqual(self.call("/status")[1]["instance"], server)
        self.assertNotEqual(first["group_id"], other["group_id"])
        state = State(self.root, int(self.url.rsplit(":", 1)[1]))
        for name, chat in (("设计", "alpha"), ("工程 2", "beta")):
            current = json.loads(self.cli("relay", "current", "-p", name).stdout)
            self.assertEqual(current["name"], name)
            invite = current["members"][0]["instructions"]
            self.assertIn(f"中继组「{name}」", invite)
            ticket = invite.splitlines()[0].split()[1]
            bind_owner(state, "host.fixture", chat, ticket, "", 0)
        self.assertNotIn("beta", self.cli("relay", "bindings", "-p", "设计").stdout)
        self.assertIn("beta", self.cli("relay", "bindings", "-p", "工程 2").stdout)
        self.assertEqual(json.loads(self.cli("relay", "list", "--json").stdout), [
            {"name": "工程 2", "count": 3, "bound": 1}, {"name": "设计", "count": 2, "bound": 1}])
        # Same sender, member IDs and request ID. Broadcast must stay within its group.
        rid = str(uuid4())
        for sender, text in ((first, "alpha"), (other, "beta")):
            code, _ = self.call("/v2/messages", sender, dict(to="*", request_id=rid, text=text))
            self.assertEqual(code, 201)
        self.assertEqual(self.call("/v2/messages", second)[1]["messages"][0]["text"], "alpha")
        for invalid in ("", "   ", "../设计", "bad\nname", "x" * 49):
            self.assertNotEqual(self.cli("start", "-p", invalid, "-n", "2", check=False).returncode, 0)
        self.assertNotEqual(self.cli("start", "-p", "设计", check=False).returncode, 0)
        self.assertEqual(self.call("/v2/members", first)[0], 200)
        self.cli("relay", "restart")
        self.cli("start", "-n", "2")
        self.cli("start", "-n", "2")
        self.assertEqual(self.call("/v2/members", first)[0], 200)
        self.cli("relay", "pair", "-p", "设计", "甲", "乙")
        self.assertEqual(self.call("/v2/members", first)[0], 401)
        self.assertNotIn("alpha", self.cli("relay", "bindings").stdout)
        self.assertIn("beta", self.cli("relay", "bindings").stdout)
        self.cli("relay", "close", "-p", "设计")
        self.assertIsNone(json.loads(self.cli("relay", "current", "-p", "设计").stdout))
        self.assertNotEqual(self.cli("relay", "close", "-p", "设计", check=False).returncode, 0)
        for recipient in (peer, extra):
            message, = self.call("/v2/messages", recipient)[1]["messages"]
            self.assertEqual(message["text"], "beta")
            self.assertEqual(self.call("/v2/ack", recipient, {"id": message["id"]})[0], 200)
        self.assertEqual(self.call("/v2/messages", other, dict(to="agent-2", request_id=str(uuid4()), text="still running"))[0], 201)

    def test_legacy_group_defaults_and_concurrent_creation(self):
        self.environment["PATOS_LAN_IP"] = "off"
        old, _ = self.group("start", "-n", "2")
        self.cli("relay", "stop")
        with sqlite3.connect(self.root/"mailbox.sqlite3") as db:
            db.executescript("DROP TRIGGER protect_named_groups; DROP TABLE relay_names;")
        self.assertEqual(json.loads(self.cli("relay", "list", "--json").stdout)[0]["name"], "default")
        def start(label):
            return json.loads(self.cli("start", "-n", "2", "-p", label, "--json").stdout)["name"]
        labels = ["A", "B", "C"]
        with ThreadPoolExecutor(max_workers=3) as pool:
            self.assertEqual(list(pool.map(start, labels)), labels)
        self.assertEqual({g["name"] for g in json.loads(self.cli("relay", "list", "--json").stdout)},
                         {"default", *labels})
        self.assertEqual(self.call("/v2/members", old)[0], 200)
        self.cli("start", "-n", "2", "-p", "default")
        self.assertEqual(self.call("/v2/members", old)[0], 401)

    def test_every_group_entry_retires_previous_routes(self):
        original = json.loads(self.cli("start","-n","3","--json").stdout)
        directory = Path(original["directory"])
        a,b,c = [json.loads(file.read_text()) for file in sorted(directory.glob("*.json"))]
        used,unused = [item["instructions"].splitlines()[0].split()[1] for item in original["members"][:2]]
        state = State(self.root, int(self.url.rsplit(":",1)[1]))
        self.assertEqual(bind_owner(state,"host.fixture","original-chat",used,"",0),"agent-1")
        self.assertEqual(self.call("/v2/messages",a,{"request_id":str(uuid4()),"to":c["member_id"],"text":"旧队列"})[0],201)
        self.cli("start")
        self.assertEqual(self.call("/v2/messages",c)[0],200)
        with patch("portable_relay.private_text",side_effect=OSError("staging failed")):
            with self.assertRaises(OSError):
                state.create_group(["失败","保留"])
        self.assertEqual(self.call("/v2/members",a)[0],200)

        with ThreadPoolExecutor(max_workers=1) as executor:
            polling = executor.submit(self.call,"/v2/messages?wait=4",b)
            with self.assertRaises(TimeoutError):
                polling.result(timeout=0.15)
            self.cli("start","-n","2")
            self.assertEqual(polling.result(timeout=2)[0],401)
        with self.assertRaises(ValueError):
            bind_owner(state,"host.fixture","original-chat",used,"",0)
        with self.assertRaises(ValueError):
            bind_owner(state,"host.fixture","other-chat",unused,"",0)
        self.assertEqual(self.call("/v2/messages",c)[0],401)
        self.assertEqual(self.call("/v2/messages",a,{"request_id":str(uuid4()),"text":"过期发送"})[0],401)
        self.assertEqual(self.cli("relay","bindings").stdout.strip(),"还没有绑定桌面对话。")
        terminal = json.loads(self.cli("relay","current").stdout)
        ticket = terminal["members"][0]["instructions"].splitlines()[0].split()[1]
        self.assertEqual(bind_owner(state,"host.fixture","original-chat",ticket,"",0),"agent-1")
        terminal_member = json.loads((Path(terminal["directory"])/"agent-1.json").read_text())
        self.assertEqual(self.call("/v2/members",terminal_member)[0],200)

        pair = json.loads(self.cli("relay","pair","--json","接收","发送").stdout)
        self.assertEqual(json.loads(self.cli("relay","current").stdout),pair)
        self.assertEqual(self.call("/v2/members",terminal_member)[0],401)
        self.assertEqual([item["name"] for item in pair["members"]],["接收","发送"])
        with sqlite3.connect(self.root/"mailbox.sqlite3") as db:
            self.assertEqual(db.execute("SELECT count(*) FROM relay_groups WHERE id NOT IN (SELECT group_id FROM retired_relay_groups)").fetchone()[0],1)
            self.assertEqual(db.execute("SELECT count(*) FROM relay_messages").fetchone()[0],1)
            self.assertEqual(db.execute("SELECT count(*) FROM desktop_invites").fetchone()[0],2)

    def test_long_poll_broadcast_and_management(self):
        self.assertEqual(self.cli("relay", "status", check=False).returncode, 1)
        self.assertEqual(self.cli("start", "-n", "1", check=False).returncode, 1)
        a, b, c = self.group("start", "-n", "3")
        self.assertEqual(self.cli("relay", "status").returncode, 0)
        self.assertTrue((self.root / "RelayUsage.md").is_file())
        with ThreadPoolExecutor(max_workers=1) as workers:
            waiting = workers.submit(self.call, "/v2/messages?wait=4", b)
            with self.assertRaises(TimeoutError):
                waiting.result(timeout=0.15)
            request = {"request_id": str(uuid4()), "to": "*", "text": "全组验收"}
            start = time.monotonic()
            code, message = self.call("/v2/messages", a, request)
            self.assertEqual(code, 201)
            poll = waiting.result(timeout=2)
        self.assertLess(time.monotonic() - start, 2)
        self.assertEqual(poll[1]["messages"][0]["id"], message["id"])
        self.assertEqual(self.call("/v2/messages", c)[1]["messages"][0]["id"], message["id"])
        self.assertEqual(self.call("/v2/messages", a)[1], {"messages": []})
        self.cli("relay", "stop")
        self.assertEqual(self.cli("relay", "status", check=False).returncode, 1)


if __name__ == "__main__":
    unittest.main()
