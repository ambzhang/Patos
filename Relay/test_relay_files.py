"""No real profiles or desktop conversations are used."""
import base64
from hashlib import sha256
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from uuid import uuid4

import desktop_bridge
import relay_files as files
from portable_mailbox import Mailbox, MailboxError
from portable_relay import State


class FileTests(TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        mock=patch.object(Path,"home",return_value=self.root)
        mock.start()
        self.addCleanup(mock.stop)
        self.state=State(tmp.name)
        self.box=self.state.mailbox
        self.box.initialize()
        desktop_bridge.prepare(self.state)
        self.gid,members=self.box.create_group(["A","B","C"])
        self.a,self.b,self.c=["Bearer "+p["token"] for p in members]
        self.row=lambda i:dict(gid=self.gid,member=f"agent-{i}")
        self.out=files.folder("Outbox",self.row(1))
        self.payload=dict(to="agent-2",request_id=str(uuid4()),text="请看这组文件")
        self.data=os.urandom(files.CHUNK*2+37)
        (self.out/"示例 文件").write_bytes(self.data)

    def send(self,names=None):
        return files.send(self.row(1),self.box,self.a,self.payload,names or ["示例 文件"])[1]

    def msg(self,auth):
        return self.box.pending(auth,"limit=1")["messages"][0]

    def test_resume_after_disconnection_and_reopening_store(self):
        original=self.box.file
        def broken(auth,op,body):
            if op=="file_put" and body["pos"]==files.CHUNK:
                raise ConnectionError("test drop")
            return original(auth,op,body)
        with patch.object(self.box,"file",side_effect=broken):
            with self.assertRaises(ConnectionError): self.send()
        self.assertFalse(self.box.pending(self.b,"")["messages"])
        self.box=Mailbox(self.box.database)
        with patch.object(self.box,"file",wraps=self.box.file) as watched:
            sent=self.send()
            self.assertEqual([c.args[2]["pos"] for c in watched.call_args_list if c.args[1]=="file_put"],
                             [files.CHUNK,2*files.CHUNK])
        self.assertEqual(self.send(),sent)
        m=self.msg(self.b)
        def break_read(auth,op,body):
            if op=="file_read" and body["pos"]==files.CHUNK:
                raise ConnectionError("test drop")
            return original(auth,op,body)
        def fetch():
            return files.download(self.row(2),self.box,self.b,m)
        with patch.object(self.box,"file",side_effect=break_read):
            with self.assertRaises(ConnectionError):fetch()
        self.assertFalse(Path(files.locations(self.row(2),m)[0]["path"]).exists())
        self.box=Mailbox(self.box.database)
        with patch.object(self.box,"file",wraps=self.box.file) as watched:
            entry,=fetch()
            self.assertEqual([c.args[2]["pos"] for c in watched.call_args_list],[files.CHUNK,2*files.CHUNK])
        self.assertEqual(Path(entry["path"]).read_bytes(),self.data)
        self.box.acknowledge(self.b,sent)
        self.assertEqual(self.send(),sent)
        self.assertFalse(self.box.pending(self.b,"")["messages"])

    def test_wrong_recipient_no_leak_and_broadcast_lifetime(self):
        sent=self.send()
        read=dict(sent,slot=0,pos=0)
        for auth in (self.a,self.c,""):
            with self.assertRaises(MailboxError): self.box.file(auth,"file_read",read)
        self.payload.update(to="*",request_id=str(uuid4()))
        sent2=self.send()
        for info in [sent,sent2]:
            self.box.acknowledge(self.b,info)
            with self.assertRaises(MailboxError):self.box.file(self.b,"file_read",dict(info,pos=0,slot=0))
        self.assertEqual(Path(files.download(self.row(3),self.box,self.c,self.msg(self.c))[0]["path"]).read_bytes(),self.data)
        self.box.acknowledge(self.c,sent2)
        with self.box.connect() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM relay_chunks").fetchone()[0],0)

    def test_no_unverified_or_forged_attachments(self):
        target=dict(request_id=self.payload["request_id"],to="agent-2",
                    files=[dict(name="a.png",size=3,sha256=sha256(b"abc").hexdigest())])
        self.box.file(self.a,"file_begin",target)
        self.box.file(self.a,"file_put",dict(request_id=target["request_id"],slot=0,pos=0,
                                           data=base64.b64encode(b"def").decode()))
        with self.assertRaises(MailboxError):self.box.file(self.a,"file_finish",target)
        with self.assertRaises(MailboxError):self.box.send(self.a,dict(target,text="fake"))
        self.assertFalse(self.box.pending(self.b,"")["messages"])
        sent=self.send()
        msg=self.msg(self.b)
        with self.box.connect() as db:
            db.execute("UPDATE relay_chunks SET data=? WHERE pos=0",(bytes(files.CHUNK),))
        with self.assertRaises(ValueError):files.download(self.row(2),self.box,self.b,msg)
        self.assertFalse(Path(files.locations(self.row(2),msg)[0]["path"]).exists())
        self.assertEqual(self.msg(self.b)["id"],sent["id"])

    def test_only_explicit_ordinary_files(self):
        secret=self.root/"private.txt"
        secret.write_text("fixture only")
        (self.out/"link").symlink_to(secret)
        (self.out/"outside").symlink_to(self.root,target_is_directory=True)
        os.link(secret,self.out/"hardlink")
        for invalid in ("missing","../private.txt",str(secret),"link","outside/private.txt","hardlink","..","",
                        "C:/private.txt",r"..\private.txt","nul.png","bad:stream","a\nb","a. ","."):
            with self.subTest(name=invalid), self.assertRaises(MailboxError):self.send([invalid])
        for name in ("../fake","a\\b","..","AUX.txt","x\n","abc\u202etxt"):
            with self.assertRaises(MailboxError):files.safe_name(name)
        for n in (-1,files.MAX_FILE+1, True):
            with self.assertRaises(MailboxError):files.manifest([dict(name="x",size=n,sha256="0"*64)])
        with self.assertRaises(MailboxError):self.send(["示例 文件"]*17)
        self.assertFalse(self.box.pending(self.b,"")["messages"])

    def test_collisions_empty_file_and_no_clobber(self):
        for folder in ("一","二"):
            (self.out/folder).mkdir()
            (self.out/folder/"a.txt").write_text(folder)
        (self.out/"空").touch()
        self.send(["一/a.txt","二/a.txt","空"])
        m=self.msg(self.b)
        entries=files.download(self.row(2),self.box,self.b,m)
        self.assertEqual([Path(i["path"]).read_text() for i in entries],["一","二",""])
        self.assertEqual(entries,files.download(self.row(2),self.box,self.b,m))
        userfile=Path(entries[0]["path"])
        userfile.write_text("modified")
        with self.assertRaises(MailboxError):files.download(self.row(2),self.box,self.b,m)
        self.assertEqual(userfile.read_text(),"modified")

    def test_other_group_rotation_preserves_file_queue(self):
        sent = self.send()
        for _ in range(2):
            directory, _ = self.state.create_group(["A", "B"], name="other")
            peer = "Bearer " + json.loads((directory/"agent-2.json").read_text())["token"]
            with self.assertRaises(MailboxError):
                self.box.file(peer, "file_read", dict(sent, slot=0, pos=0))
        self.state.close_group("other")
        entries = files.download(self.row(2), self.box, self.b, self.msg(self.b))
        self.assertEqual(Path(entries[0]["path"]).read_bytes(), self.data)

    def test_group_replacement_cancels_transfer(self):
        sent=self.send()
        self.state.create_group(["D","E"])
        with self.assertRaises(MailboxError):
            self.box.file(self.b,"file_read",dict(sent,slot=0,pos=0))
        with self.box.connect() as db:
            self.assertFalse(db.execute("SELECT * FROM relay_chunks").fetchone())

    def test_agent_directive_and_missing_file_do_not_block_text(self):
        path=self.root/"anti.jsonl"
        lines=['PATOS_FILE agent-2 {"files":["missing"]}',
               'PATOS_FILE agent-2 {"files":["示例 文件"],"text":"文档"}',
               'PATOS_SEND agent-2 follow-up']
        path.write_text(json.dumps(dict(type="PLANNER_RESPONSE",content="\n".join(lines)))+"\n")
        binding=dict(self.row(1),transcript=str(path),position=0,chat=str(uuid4()),platform="antigravity")
        desktop_bridge.advance(self.state,binding,self.a)
        desktop_bridge.advance(self.state,binding,self.a)
        result=self.box.pending(self.b,"")["messages"]
        self.assertEqual([m["text"] for m in result],["文档","follow-up"])
        self.assertEqual(result[0]["files"][0]["sha256"],sha256(self.data).hexdigest())
        with self.box.connect() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM relay_file_errors").fetchone()[0],1)
