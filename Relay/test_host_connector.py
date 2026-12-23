import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from desktop_bridge import prepare
from desktop_setup import enable_harness
from host_connector import handle,platform
from portable_relay import State


class HostTests(TestCase):
    def setUp(self):
        tmp=TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        home=patch.object(Path,"home",return_value=Path(tmp.name)); home.start(); self.addCleanup(home.stop)
        self.state=State(tmp.name,17878); self.state.mailbox.initialize(); prepare(self.state)
        self.dir,self.members=self.state.create_group(["Agent 1","Agent 2"])
        mock=patch("host_connector.states", side_effect=lambda default: [default]); mock.start(); self.addCleanup(mock.stop)

    def call(self, client, op, **kwargs):
        return handle(self.state,platform(client),dict(op=op,**kwargs))

    def test_separate_chats_share_clients_but_not_events_or_local_files(self):
        _, other = self.state.create_group(["Agent 1", "Agent 2"], name="design")
        def connect(group, slot, chat):
            invite = group[slot]["instructions"].splitlines()[0]
            ref = self.call("client", "bind", chat=chat, invite=invite)
            return dict(chat=chat, group=ref["group"])
        a = connect(self.members, 0, "a")
        b = connect(self.members, 1, "b")
        c = connect(other, 0, "c")
        d = connect(other, 1, "d")
        report = Path.home()/"report.txt"
        report.write_text("fixture")
        self.call("client", "send", **a, event="1", to="agent-2", files=[str(report)])
        self.assertFalse(self.call("client", "pending", **d))
        self.call("client", "send", **c, event="1", to="agent-2", text="design")
        msg, = self.call("client", "pending", **d)
        self.assertTrue(msg["text"].endswith("design"))
        with self.assertRaises(ValueError):
            self.call("client", "pending", chat="d", group=b["group"])
        self.state.create_group(["New A", "New B"], name="design")
        remaining, = self.call("client", "pending", **b)
        self.assertIn(str(report), remaining["text"])
        self.assertEqual({r["chat"] for r in self.call("client", "bindings")}, {"a", "b"})

    def test_opaque_host_chat_keys_and_end_to_end(self):
        ticket=lambda i:self.members[i]["instructions"].splitlines()[0]
        for m in self.members:
            for brand in ["Codex","反重力","DeepSeek","bind_chat"]:
                self.assertNotIn(brand,m["instructions"])
        chat="room/opaque:alpha"
        a=self.call("client-a","bind",chat=chat,invite=ticket(0),cursor=8)
        with self.assertRaises(ValueError): self.call("client-b","bind",chat=chat,invite=ticket(0))
        self.assertEqual(self.call("client-b","bindings"),[])
        b=self.call("client-b","bind",chat=chat,invite=ticket(1),cursor=11)
        ref=lambda row:dict(chat=row["chat"],group=row["group"])
        first=self.call("client-a","send",**ref(a),event="409/1",to="agent-2",text="hello")
        self.assertEqual(first,self.call("client-a","send",**ref(a),event="409/1",to="agent-2",text="hello"))
        msg,=self.call("client-b","pending",**ref(b))
        with self.assertRaises(ValueError):
            self.call("client-b","ack",**ref(b),requestId=msg["requestId"],text=msg["text"]+" wrong")
        self.assertEqual([msg],self.call("client-b","pending",**ref(b)))
        self.call("client-b","ack",**ref(b),requestId=msg["requestId"],text=msg["text"])
        self.assertEqual(self.call("client-b","pending",**ref(b)),[])
        self.call("client-b","send",**ref(b),event="510/0",to="agent-1",text="reply")
        self.assertTrue(self.call("client-a","pending",**ref(a))[0]["text"].endswith("\nreply"))
        self.call("client-a","checkpoint",**ref(a),cursor=12)
        self.call("client-a","bind",chat=chat,invite=ticket(0),cursor=77)
        self.assertEqual(self.call("client-a","bindings")[0]["cursor"],12)
        with self.assertRaises(ValueError): self.call("client-c","pending",**ref(a))
        with self.assertRaises(ValueError): self.call("client-a","pending",chat=chat,group="wrong")

    def test_registration_preserves_profile_and_disabled_override(self):
        f=self.state.path/"cordis.patch.yml"; original="# example\n- id: other\n  disabled: true\n"
        f.write_text(original)
        plugin=Path("/Apps/Patos.app/Contents/Resources/Relay/deepseek_host.mjs")
        enable_harness(self.state.path,plugin); first=f.read_bytes()
        self.assertTrue(first.startswith(original.encode()))
        self.assertEqual((self.state.path/"cordis.patch.before-patos.yml").read_text(),original)
        enable_harness(self.state.path,plugin)
        self.assertEqual(first,f.read_bytes())
        disabled=f.read_text()+"- id: patos-chat-relay\n  disabled: true\n"; f.write_text(disabled)
        enable_harness(self.state.path,plugin)
        self.assertEqual(f.read_text(),disabled)

    def test_paths_stay_local_without_reading_or_hashing_original(self):
        def register(index):
            ref=self.call("local","bind",chat=str(index),invite=self.members[index]["instructions"].splitlines()[0])
            return dict(chat=ref["chat"],group=ref["group"])
        a,b=register(0),register(1)
        src=Path.home()/"原图 文件.png"
        src.touch()
        with src.open("rb+") as f:
            f.truncate(300*1024*1024)
        with patch("relay_files.hash_stream",side_effect=AssertionError("hashed local file")), \
             patch.object(self.state.mailbox,"file",side_effect=AssertionError("unexpected transfer")):
            self.call("local","send",**a,to="agent-2",event="local-only",text="请看",files=[str(src)])
            m,=self.call("local","pending",**b)
            self.assertTrue(m["text"].endswith("请看\n"+str(src)))
            self.assertEqual(m["files"],[dict(path=str(src),name=src.name,local=True)])
            self.call("local","ack",**b,requestId=m["requestId"],text=m["text"])
        self.assertFalse((Path.home()/"Patos/Inbox").exists())
        with self.state.mailbox.connect() as db:
            self.assertFalse(db.execute("SELECT 1 FROM relay_batches").fetchone())
            self.assertFalse(db.execute("SELECT 1 FROM relay_chunks").fetchone())
