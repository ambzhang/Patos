import json
import os
import sqlite3
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

import desktop_bridge as bridge
from portable_relay import State


class DesktopChatTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = State(tmp.name, 18778)
        self.state.mailbox.initialize()
        bridge.prepare(self.state)
        self.file = Path(tmp.name)/"chat.jsonl"
        self.file.touch()
        self.chat = str(uuid4())
        self.group,self.members = self.state.mailbox.create_group(["甲","乙"])
        self.ticket = bridge.invitation(self.state,self.group,"agent-1")
        mock = patch.object(bridge,"transcript",return_value=self.file)
        mock.start()
        self.addCleanup(mock.stop)

    def test_invite_pins_one_chat_and_excludes_earlier_messages(self):
        self.file.write_text("old conversation\n")
        self.assertEqual(bridge.claim(self.state,"codex",self.chat,self.ticket),"agent-1")
        self.assertEqual(bridge.claim(self.state,"codex",self.chat,"PATOS-INVITE "+self.ticket),"agent-1")
        with self.assertRaises(ValueError):
            bridge.claim(self.state,"codex",str(uuid4()),self.ticket)
        with self.state.mailbox.connect() as db:
            self.assertEqual(db.execute("SELECT position FROM desktop_chats").fetchone()[0],self.file.stat().st_size)

    def test_original_chat_formats_and_recovery_after_restart(self):
        bridge.claim(self.state,"antigravity",self.chat,self.ticket)
        me,peer = ["Bearer "+member["token"] for member in self.members]
        _,sent = self.state.mailbox.send(peer,{"request_id":str(uuid4()),"text":"123"})
        mid = sent["id"]
        delivered = bridge.envelope(self.group,mid,"agent-2","123")
        def host_event(text):
            return {"source":"SYSTEM","type":"SYSTEM_MESSAGE","content":
                    "Host\n<SYSTEM_MESSAGE>\n[Message] timestamp=now sender=system priority=HIGH content="+text+"\n</SYSTEM_MESSAGE>"}
        with self.state.mailbox.connect() as db:
            db.execute("INSERT INTO desktop_submissions VALUES(?,?,?,'accepted',0)",(self.group,"agent-1",mid))
            binding = db.execute("SELECT * FROM desktop_chats").fetchone()
        self.file.write_text(json.dumps(host_event(delivered+" wrong"))+"\n")
        bridge.reconcile(self.state,binding,me)
        self.assertTrue(self.state.mailbox.pending(me,"")["messages"])
        with self.file.open("a") as f:
            print(json.dumps(host_event(delivered)),file=f)
            print(json.dumps({"type":"PLANNER_RESPONSE","content":"PATOS_SEND agent-2 收到123"}),file=f)
        bridge.reconcile(self.state,binding,me)
        self.assertFalse(self.state.mailbox.pending(me,"")["messages"])
        bridge.advance(self.state,binding,me)
        bridge.advance(self.state,binding,me)
        self.assertEqual([m["text"] for m in self.state.mailbox.pending(peer,"")["messages"]],["收到123"])
        row = {"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer",
              "content":[{"type":"output_text","text":"PATOS_SEND agent-1 completed"}]}}
        self.assertEqual(bridge.visible(row,"codex"),("assistant","PATOS_SEND agent-1 completed"))
        row["payload"]["phase"]="commentary"
        self.assertEqual(bridge.visible(row,"codex"),("",""))

    def test_codex_handoff_follows_the_index_and_does_not_replay(self):
        home = (self.file.parent/"codex").resolve()
        folder = home/"sessions"/"2026"/"12"/"10"
        folder.mkdir(parents=True)
        initial = folder/f"rollout-test-{self.chat}.jsonl"
        resumed = folder/f"rollout-test-{self.chat}_{uuid4()}.jsonl"

        def header(chat):
            return json.dumps({"type":"session_meta","payload":{"id":chat}})+"\n"

        def reply(text):
            return json.dumps({"type":"response_item","payload":{
                "type":"message","role":"assistant","phase":"final_answer",
                "content":[{"type":"output_text","text":"PATOS_SEND agent-2 "+text}],
            }})

        initial.write_text(header(self.chat))
        resumed.write_text(header(self.chat)+reply("历史内容")+"\n"+reply("接续内容"))
        bridge.bind_owner(self.state,"codex",self.chat,self.ticket,str(initial),initial.stat().st_size)
        index = home/"state_5.sqlite"
        with sqlite3.connect(index) as db:
            db.execute("CREATE TABLE threads(id PRIMARY KEY, rollout_path)")
            db.execute("INSERT INTO threads VALUES(?,?)",(self.chat,str(resumed)))
        me,peer = ["Bearer "+member["token"] for member in self.members]
        with self.state.mailbox.connect() as db:
            old = db.execute("SELECT * FROM desktop_chats").fetchone()
        with patch.dict(os.environ,{"CODEX_HOME":str(home)}):
            current = bridge.follow_codex_transcript(self.state,old,me)
            self.assertEqual(current["transcript"], str(resumed))
            self.assertEqual(current["position"], resumed.stat().st_size-len(reply("接续内容").encode()))
            with resumed.open("a") as stream:
                stream.write("\n")
            bridge.advance(self.state,current,me)
            bridge.advance(self.state,current,me)
        self.assertEqual([m["text"] for m in self.state.mailbox.pending(peer,"")["messages"]],["接续内容"])

        resumed.write_text(header(str(uuid4())))
        self.assertIsNone(bridge.indexed_codex_transcript(home,home/"sessions",self.chat))
