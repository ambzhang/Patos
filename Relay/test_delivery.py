"""End-to-end desktop delivery using disposable profiles and mocked native CLIs."""
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch, Mock
from uuid import uuid4

import desktop_bridge as bridge
import relay_delivery as delivery
from portable_relay import State


def pair(n, text):
    head, tail = "结果" * 341, text[-510:]
    middle = "\nPATOS_SEND agent-2 " + text[:-510]
    step = dict(type="PLANNER_RESPONSE", status="DONE", source="MODEL", step_index=n, created_at=str(n))
    full = dict(step, content=head + middle + tail)
    short = dict(step, content=head + "\n<truncated %d bytes>\n" % len(middle.encode()) + tail,
                 truncated_fields=["content"])
    return short, full


def append(path, *rows):
    with path.open("a", encoding="utf-8") as f:
        for row in rows:
            print(json.dumps(row, ensure_ascii=False), file=f)


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = State(tmp.name, 18778)
        self.state.mailbox.initialize()
        bridge.prepare(self.state)
        self.group, members = self.state.mailbox.create_group(["A", "B"])
        self.sender, self.recipient = ["Bearer " + m["token"] for m in members]
        self.file = Path(tmp.name)/"transcript.jsonl"
        self.full = self.file.with_name("transcript_full.jsonl")
        s, f = pair(1, "历史" * 700)
        append(self.file, s)
        append(self.full, f)
        self.attach("antigravity", self.file, "agent-1")
        self.codex = Path(tmp.name)/"codex.jsonl"
        self.codex.touch()
        self.attach("codex", self.codex, "agent-2")

    def attach(self, platform, path, member):
        ticket = bridge.invitation(self.state, self.group, member)
        bridge.bind_owner(self.state, platform, str(uuid4()), ticket, str(path), path.stat().st_size)

    def binding(self, platform="antigravity"):
        with self.state.mailbox.connect() as db:
            return db.execute("SELECT * FROM desktop_chats WHERE platform=?", (platform,)).fetchone()

    def queue(self, text="ok"):
        return self.state.mailbox.send(self.sender, dict(text=text, request_id=str(uuid4())))[1]["id"]

    def statuses(self):
        return delivery.receipts(self.state, {self.group:"test"})

    def test_delayed_long_reply_one_send_no_history(self):
        s, f = pair(2, "💬测试" * 1200)
        start = self.binding()
        append(self.file, s)
        bridge.advance(self.state, start, self.sender)
        self.assertEqual(self.statuses()[0]["state"], "incomplete")
        self.assertEqual(start["position"], self.binding()["position"])
        append(self.full, dict(f, created_at="wrong"), dict(f, tool_calls=[{}]))
        bridge.advance(self.state, start, self.sender)
        self.assertEqual(start["position"], self.binding()["position"])
        append(self.full, f, dict(f, step_index=3, content="e" * 130000))
        bridge.prepare(self.state)
        for b in [start, start, self.binding()]:
            bridge.advance(self.state, b, self.sender)
        self.assertEqual(self.binding()["position"], self.file.stat().st_size)
        self.assertEqual([r["state"] for r in self.statuses()], ["queued"])
        result, = self.state.mailbox.pending(self.recipient,"")["messages"]
        self.assertEqual(result["text"], "💬测试" * 1200)
        self.assertNotIn("测试测试", json.dumps(self.statuses(), ensure_ascii=False))

    def test_no_partial_forward_or_silent_loss_when_full_file_is_wrong(self):
        s, f = pair(2, "长" * 800)
        append(self.file, s, {"type":"PLANNER_RESPONSE","content":"PATOS_SEND agent-2 next"})
        append(self.full, dict(f, content=f["content"] + "!"))
        with patch.object(delivery, "WAIT_SECONDS", 0):
            bridge.advance(self.state, self.binding(), self.sender)
        self.assertEqual({r["state"] for r in self.statuses()}, {"missing","queued"})
        append(self.full, f)
        bridge.advance(self.state, self.binding(), self.sender)
        self.assertEqual([r["text"] for r in self.state.mailbox.pending(self.recipient,"")["messages"]], ["next"])

    def test_invalid_target_is_visible(self):
        append(self.file, {"type":"PLANNER_RESPONSE","content":"PATOS_SEND agent-7 missing"})
        bridge.advance(self.state, self.binding(), self.sender)
        self.assertEqual(self.statuses()[0]["state"], "invalid")

    def test_long_incoming_ack_only_for_matching_text(self):
        text = "收到" * 1200
        mid = self.state.mailbox.send(self.recipient, dict(text=text, request_id=str(uuid4())))[1]["id"]
        envelope = bridge.envelope(self.group, mid, "agent-2", text)
        with self.state.mailbox.connect() as db:
            db.execute("INSERT INTO desktop_submissions VALUES(?,?,?,'accepted',?)",
                       (self.group,"agent-1",mid,self.file.stat().st_size))
        full = dict(type="USER_INPUT",step_index=2,created_at="2",content=envelope)
        skipped = len(envelope[100:-100].encode())
        append(self.file, dict(full, truncated_fields=["content"],
                              content=envelope[:100] + f"\n<truncated {skipped} bytes>\n" + envelope[-100:]))
        append(self.full, full)
        bridge.reconcile(self.state, self.binding(), self.sender)
        self.assertEqual(self.statuses()[0]["state"], "delivered")

    @patch.object(bridge,"codex_binary",return_value="codex")
    @patch.object(bridge.subprocess,"run")
    def test_retry_then_accept_then_ack_once(self, run, _):
        mid = self.queue()
        run.side_effect = [Mock(returncode=1), Mock(returncode=0)]
        b = self.binding("codex")
        with patch.object(bridge.time, "time", return_value=10):
            bridge.deliver(self.state,b,self.recipient)
            self.assertEqual(self.statuses()[0]["state"], "retry")
            bridge.deliver(self.state,b,self.recipient)
            self.assertEqual(run.call_count, 1)
        bridge.prepare(self.state)
        bridge.deliver(self.state,b,self.recipient)
        self.assertEqual(self.statuses()[0]["state"], "accepted")
        self.assertEqual(run.call_args_list[0], run.call_args_list[1])
        append(self.codex, dict(type="response_item", payload=dict(type="message",role="user",
               content=[dict(type="input_text",text=bridge.envelope(self.group,mid,"agent-1","ok"))])))
        bridge.advance(self.state,b,self.recipient)
        bridge.deliver(self.state,b,self.recipient)
        self.assertEqual(self.statuses()[0]["state"], "delivered")
        self.assertEqual(run.call_count,2)

    @patch.object(bridge,"codex_binary",return_value="codex")
    @patch.object(bridge.subprocess,"run")
    def test_ambiguous_and_legacy_never_replayed_or_block_later_messages(self,run,_):
        mid = self.queue("old")
        with self.state.mailbox.connect() as db:
            db.execute("INSERT INTO desktop_submissions VALUES(?,?,?,'failed',0)",(self.group,"agent-2",mid))
        self.queue("timeout")
        self.queue("new")
        run.side_effect = [subprocess.TimeoutExpired("codex", 30), Mock(returncode=0)]
        with patch.object(delivery, "WAIT_SECONDS", 0):
            for _ in range(4):
                bridge.deliver(self.state,self.binding("codex"),self.recipient)
        self.assertEqual([x.args[0][-1].splitlines()[-1] for x in run.call_args_list], ["timeout","new"])
        self.assertEqual({r["state"] for r in self.statuses()}, {"failed","unknown","accepted"})

    @patch.object(bridge,"codex_binary",return_value=None)
    def test_missing_binary_bounded_retries(self,_):
        self.queue()
        with patch.object(delivery,"RETRY_SECONDS",(0,0,0)):
            for _ in range(6):
                bridge.deliver(self.state,self.binding("codex"),self.recipient)
        self.assertEqual(self.statuses()[0]["state"],"failed")
        with self.state.mailbox.connect() as db:
            self.assertEqual(db.execute("SELECT attempts FROM desktop_attempts").fetchone()[0],4)
