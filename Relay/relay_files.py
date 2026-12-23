"""Patos file transfers. Only the local connector touches a user path.

The relay stores immutable, resumable chunks under a member + request ID.
A message can reference a batch only after the relay verifies every digest.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import time
from contextlib import ExitStack

from portable_mailbox import MailboxError, request_uuid

CHUNK = 384 * 1024
MAX_FILES = 16
MAX_FILE = 256 * 1024 * 1024
MAX_BATCH = 512 * 1024 * 1024
MAX_CACHE = 2 * 1024 * 1024 * 1024
OPS = ("file_begin", "file_put", "file_finish", "file_read")
SCHEMA = """
CREATE TABLE IF NOT EXISTS relay_batches (
 id INTEGER PRIMARY KEY, gid TEXT NOT NULL, sender TEXT NOT NULL, rid TEXT NOT NULL,
 target TEXT NOT NULL, manifest TEXT NOT NULL, total INTEGER NOT NULL, touched INTEGER NOT NULL,
 ready INTEGER NOT NULL DEFAULT 0, mid INTEGER UNIQUE REFERENCES relay_messages(id),
 released INTEGER NOT NULL DEFAULT 0,
 UNIQUE(gid,sender,rid), FOREIGN KEY(gid,sender) REFERENCES relay_members(group_id,id)
);
CREATE TABLE IF NOT EXISTS relay_chunks (
 batch INTEGER NOT NULL REFERENCES relay_batches(id) ON DELETE CASCADE,
 slot INTEGER NOT NULL, pos INTEGER NOT NULL, data BLOB NOT NULL,
 PRIMARY KEY(batch,slot,pos)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS relay_local_paths (
 gid TEXT NOT NULL, sender TEXT NOT NULL, recipient TEXT NOT NULL, rid TEXT NOT NULL,
 paths TEXT NOT NULL, PRIMARY KEY(gid,sender,recipient,rid)
);
CREATE TABLE IF NOT EXISTS relay_path_refs (
 mid INTEGER NOT NULL REFERENCES relay_messages(id), recipient TEXT NOT NULL, rid TEXT NOT NULL,
 PRIMARY KEY(mid,recipient)
);
CREATE TABLE IF NOT EXISTS relay_file_errors (
 gid TEXT NOT NULL, sender TEXT NOT NULL, rid TEXT NOT NULL, detail TEXT NOT NULL,
 PRIMARY KEY(gid,sender,rid)
);
"""


def check(ok, message="附件格式无效。"):
    if not ok:
        raise MailboxError(400, message)


def safe_name(name):
    check(isinstance(name, str) and name and name.isprintable() and len(name.encode()) <= 180
          and not re.search(r'[<>:"/\\|?*]', name) and name[-1] not in ". "
          and not re.fullmatch(r"CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:LPT|COM)[0-9¹²³]",
                               name.split(".")[0].rstrip(), re.I),
          "请使用兼容 Mac 和 Windows 的文件名。")
    return name


def manifest(items):
    check(isinstance(items, list) and 1 <= len(items) <= MAX_FILES, "每次发送 1 至 16 个附件。")
    for item in items:
        check(isinstance(item, dict) and set(item) == {"name","size","sha256"})
        safe_name(item["name"])
        check(type(item["size"]) is int and 0 <= item["size"] <= MAX_FILE, "单个附件上限为 256 MiB。")
        check(isinstance(item["sha256"], str) and re.fullmatch("[0-9a-f]{64}", item["sha256"]))
    check(sum(i["size"] for i in items) <= MAX_BATCH, "每条消息的附件合计上限为 512 MiB。")
    return json.dumps(items, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def offset(db, batch, slot):
    last = db.execute("SELECT pos+length(data) FROM relay_chunks WHERE batch=? AND slot=? "
                      "ORDER BY pos DESC LIMIT 1", (batch,slot)).fetchone()
    return last[0] if last else 0


def begin(db, key, body):
    gid, sender, rid = key
    files = body.get("files")
    meta = manifest(files)
    target = body.get("to")
    check(isinstance(target,str) and target != sender and (target == "*" or
          db.execute("SELECT 1 FROM relay_members WHERE group_id=? AND id=?", (gid,target)).fetchone()),
          "附件收件成员无效。")
    # An unbound invite has no known device yet. Never stage a remote copy
    # speculatively when that recipient might turn out to be local.
    if db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_invites'").fetchone():
        waiting=db.execute("SELECT 1 FROM desktop_invites WHERE gid=? AND member<>? "
                           "AND (?='*' OR member=?) AND used_by IS NULL",
                           (gid,sender,target,target)).fetchone()
        check(not waiting,"收件成员尚未绑定，请在对方完成绑定后再发附件。")
    at = int(time.time())
    db.execute("DELETE FROM relay_batches WHERE mid IS NULL AND touched<?", (at-86400,))
    row = db.execute("SELECT * FROM relay_batches WHERE gid=? AND sender=? AND rid=?", key).fetchone()
    if row:
        check(meta == row["manifest"] and row["target"] == target, "同一事件不能更改附件或收件人。")
        if row["ready"]:
            return {"ready":True}
        batch = row["id"]
        db.execute("UPDATE relay_batches SET touched=? WHERE id=?", (at,batch))
    else:
        check(not db.execute("SELECT 1 FROM relay_messages WHERE group_id=? AND sender_id=? AND request_id=?",key).fetchone(),
              "该事件已发送。")
        total = sum(i["size"] for i in files)
        used, count = db.execute("SELECT COALESCE(sum(total),0),count(*) FROM relay_batches "
                                 "WHERE gid=? AND released=0", (gid,)).fetchone()
        check(used + total <= MAX_CACHE and count < 512, "本组附件缓存已满，请等待回执。")
        batch = db.execute("INSERT INTO relay_batches(gid,sender,rid,target,manifest,total,touched) "
                           "VALUES(?,?,?,?,?,?,?)", (*key,target,meta,total,at)).lastrowid
    return {"offsets":[offset(db,batch,i) for i in range(len(files))]}


def slot_position(body):
    slot, pos = body.get("slot"), body.get("pos")
    check(type(slot) is int and 0 <= slot < MAX_FILES and type(pos) is int
          and 0 <= pos <= MAX_FILE and pos % CHUNK == 0)
    return slot, pos


def dispatch(mailbox, auth, op, body):
    check(isinstance(body,dict) and op in OPS)
    with mailbox.connect() as db:
        db.execute("BEGIN" if op == "file_read" else "BEGIN IMMEDIATE")
        me = mailbox.member(db,auth)
        if op == "file_read":
            mid = body.get("id")
            check(type(mid) is int and 0 < mid < 2**63)
            slot,pos = slot_position(body)
            row = db.execute("SELECT c.data FROM relay_deliveries d JOIN relay_batches b ON b.mid=d.message_id "
                             "JOIN relay_chunks c ON c.batch=b.id WHERE d.group_id=? AND d.recipient_id=? "
                             "AND d.message_id=? AND d.delivered_at IS NULL AND c.slot=? AND c.pos=? "
                             "AND NOT EXISTS (SELECT 1 FROM relay_path_refs p WHERE p.mid=d.message_id "
                             "AND p.recipient=d.recipient_id)",
                             (me["group_id"],me["id"],mid,slot,pos)).fetchone()
            if not row:
                raise MailboxError(404,"该附件不在当前成员的待收消息内。")
            return {"data":base64.b64encode(row[0]).decode("ascii")}
        key = (me["group_id"],me["id"],request_uuid(body.get("request_id")))
        if op == "file_begin":
            return begin(db,key,body)
        row = db.execute("SELECT * FROM relay_batches WHERE gid=? AND sender=? AND rid=?", key).fetchone()
        check(row, "附件上传尚未开始或已过期。")
        files = json.loads(row["manifest"])
        batch = row["id"]
        if op == "file_put":
            slot,pos = slot_position(body)
            check(not row["ready"] and slot < len(files) and pos == offset(db,batch,slot), "附件偏移量无效。")
            data = decode(body.get("data"), min(CHUNK,files[slot]["size"]-pos))
            db.execute("INSERT INTO relay_chunks VALUES(?,?,?,?)", (batch,slot,pos,data))
            db.execute("UPDATE relay_batches SET touched=? WHERE id=?", (int(time.time()),batch))
            return {"offset":pos+len(data)}
        if row["ready"]:
            return {"ready":True}
        for i,info in enumerate(files):
            check(offset(db,batch,i) == info["size"], "附件尚未传输完整。")
            h = hashlib.sha256()
            for piece in db.execute("SELECT data FROM relay_chunks WHERE batch=? AND slot=? ORDER BY pos",(batch,i)):
                h.update(piece[0])
            if h.hexdigest() != info["sha256"]:
                db.execute("DELETE FROM relay_batches WHERE id=?",(batch,))
                db.commit()
                raise MailboxError(400, "附件校验失败，上传内容已丢弃。")
        db.execute("UPDATE relay_batches SET ready=1 WHERE id=?", (batch,))
        return {"ready":True}


def decode(encoded, expected):
    check(isinstance(encoded,str) and len(encoded) <= 4 * (CHUNK//3) and 0 < expected <= CHUNK)
    try:
        data = base64.b64decode(encoded, validate=True)
    except ValueError:
        raise MailboxError(400,"附件编码无效。")
    check(len(data)==expected, "附件分块长度错误。")
    return data


def link(db, group, sender, rid, target, mid, files, local, recipients, replay=False):
    check(isinstance(local,list) and len(local)<=len(recipients)
          and all(isinstance(x,str) and x in recipients for x in local)
          and len(local)==len(set(local)), "本机收件成员无效。")
    if replay:
        previous = sorted(r[0] for r in db.execute("SELECT recipient FROM relay_path_refs WHERE mid=?",(mid,)))
        check(previous==sorted(local), "重试时收件方式不一致。")
    elif local:
        check((files is None)==(len(local)==len(recipients)), "本机路径只能传给同机成员。")
        db.executemany("INSERT INTO relay_path_refs VALUES(?,?,?)",[(mid,peer,rid) for peer in local])
    row = db.execute("SELECT * FROM relay_batches WHERE gid=? AND sender=? AND rid=?", (group,sender,rid)).fetchone()
    if row is None and files is None:
        return
    check(row and row["ready"] and row["mid"] in (None,mid) and row["target"]==target
          and row["manifest"]==manifest(files), "请先完成附件上传和校验。")
    db.execute("UPDATE relay_batches SET mid=? WHERE id=?", (mid,row["id"]))


def metadata(db, mid, recipient):
    ref = db.execute("SELECT rid FROM relay_path_refs WHERE mid=? AND recipient=?", (mid,recipient)).fetchone()
    if ref:
        return {"local_ref":ref[0]}
    row = db.execute("SELECT manifest FROM relay_batches WHERE mid=?", (mid,)).fetchone()
    return {"files":json.loads(row[0])} if row else {}


def release(db, mid):
    if not db.execute("SELECT 1 FROM relay_deliveries d WHERE message_id=? AND delivered_at IS NULL "
                      "AND NOT EXISTS(SELECT 1 FROM relay_path_refs p WHERE p.mid=d.message_id "
                      "AND p.recipient=d.recipient_id)",(mid,)).fetchone():
        db.execute("DELETE FROM relay_chunks WHERE batch IN (SELECT id FROM relay_batches WHERE mid=?)",(mid,))
        db.execute("UPDATE relay_batches SET released=1 WHERE mid=?",(mid,))


def retire(db, gid):
    db.execute("DELETE FROM relay_path_refs WHERE mid IN "
               "(SELECT id FROM relay_messages WHERE group_id=?)", (gid,))
    for table in ("relay_local_paths", "relay_batches", "relay_file_errors"):
        db.execute(f"DELETE FROM {table} WHERE gid=?", (gid,))



def note_error(state,row,rid,detail):
    with state.mailbox.connect() as db:
        db.execute("INSERT OR REPLACE INTO relay_file_errors VALUES(?,?,?,?)",
                   (row["gid"],row["member"],rid,detail[:180]))


def regular(st):
    return not stat.S_ISLNK(st.st_mode) and not getattr(st, "st_file_attributes", 0) & 0x400


def folder(kind, row, *components):
    gid, member = row["gid"], row["member"]
    check(re.fullmatch("[0-9a-f]{24}",gid) and re.fullmatch(r"agent-[1-9][0-9]?",member))
    root = Path.home().resolve()
    for part in ("Patos",kind,gid,member,*components):
        root = root / safe_name(part)
        root.mkdir(mode=0o700,exist_ok=True)
        info = root.lstat()
        check(regular(info) and stat.S_ISDIR(info.st_mode), "附件目录不能是链接。")
    return root


def announce(gid, member):
    # This empty directory is a hint for file-capable clients. The routing
    # decision itself always uses bound conversations in the local database.
    try:
        folder("Outbox",dict(gid=gid,member=member))
    except (OSError, MailboxError):
        pass


def store(mailbox):
    return getattr(mailbox,"local_store",mailbox)


def local_route(row,mailbox,auth,payload,names):
    target = payload["to"]
    check(isinstance(target,str) and target!=row["member"],"附件收件成员无效。")
    dbbox = store(mailbox)
    with dbbox.connect() as db:
        present = {r[0] for r in db.execute("SELECT member FROM desktop_chats WHERE gid=? AND member<>?",
                                           (row["gid"],row["member"]))}
    if not present or (target!="*" and target not in present):
        return payload, False
    peers = set(mailbox.peer_ids(auth)) if target=="*" else {target}
    local = sorted(present.intersection(peers))
    if not local:
        return payload, False
    direct = len(local)==len(peers)
    # No file contents, size, hash, drive or absolute path go through the
    # network for same-machine recipients. Only a request ID travels to the host.
    paths = []
    try:
        for name in names:
            check(isinstance(name,str) and 0 < len(name)<=2048 and name.isprintable(),"本机路径格式无效。")
            path = Path(name)
            if name.startswith("~/"):
                path = Path.home()/name[2:]
            check(not str(path).startswith((chr(92)*2,"//")), "不能将网络共享路径作为本机附件。")
            if not path.is_absolute():
                root=folder("Outbox",row)
                for part in name.replace(chr(92),"/").split("/"):
                    root=root/safe_name(part)
                    check(regular(root.lstat()),"发件目录内不能使用链接。")
                path=root
            check(path.is_file(),"本机文件不存在。")
            paths.append(str(path))
    except OSError as exc:
        raise MailboxError(400, "请检查本机文件路径。") from exc
    check(sum(len(p) for p in paths)<=10000, "文件路径过长。")
    encoded=json.dumps(paths,ensure_ascii=False)
    with dbbox.connect() as db:
        db.execute("BEGIN IMMEDIATE")
        for peer in local:
            key=(row["gid"],row["member"],peer,payload["request_id"])
            db.execute("INSERT OR IGNORE INTO relay_local_paths VALUES(?,?,?,?,?)", (*key,encoded))
            old=db.execute("SELECT paths FROM relay_local_paths WHERE gid=? AND sender=? AND recipient=? AND rid=?",
                           key).fetchone()
            check(old[0]==encoded, "同一事件不能更改本机路径。")
    return dict(payload,local=local), direct


def source(root, item):
    check(isinstance(item,str) and 0 < len(item) <= 1024, "请使用发件目录下的相对路径。")
    path = root
    for part in item.replace(chr(92),"/").split("/"):
        path = path / safe_name(part)
        info = path.lstat()
        check(regular(info), "不能发送链接。")
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and path.resolve().is_relative_to(root),
          "只可发送本组发件目录中的独立普通文件。")
    check(info.st_size <= MAX_FILE, "单个附件上限为 256 MiB。")
    stream = path.open("rb")
    if not os.path.samestat(os.fstat(stream.fileno()),info):
        stream.close()
        raise MailboxError(400,"附件在读取前已更改。")
    return stream


def hash_stream(stream):
    h = hashlib.sha256()
    for block in iter(lambda:stream.read(CHUNK), b""):
        h.update(block)
    return h.hexdigest()


def send(row, mailbox, auth, payload, names):
    check(isinstance(names,list) and 1 <= len(names) <= MAX_FILES, "每次发送 1 至 16 个附件。")
    check(isinstance(payload.get("text"),str) and payload["text"].strip() and len(payload["text"]) <= 12000,
          "附件需要简短的文字说明。")
    payload,direct = local_route(row,mailbox,auth,payload,names)
    if direct:
        return mailbox.send(auth,payload)
    rid = payload["request_id"]
    with ExitStack() as stack:
        try:
            root = folder("Outbox",row)
            streams = [stack.enter_context(source(root,name)) for name in names]
            files = [dict(name=Path(s.name).name,size=os.fstat(s.fileno()).st_size,sha256=hash_stream(s)) for s in streams]
        except OSError as exc:
            raise MailboxError(400, "请检查附件是否存在且可读取，需先放入本组发件目录。") from exc
        manifest(files)
        reply = mailbox.file(auth,"file_begin",dict(request_id=rid,files=files,to=payload["to"]))
        if reply.get("ready") is not True:
            offsets = reply.get("offsets")
            check(isinstance(offsets,list) and len(offsets)==len(streams))
            for slot,(s,info,pos) in enumerate(zip(streams,files,offsets)):
                check(type(pos) is int and 0 <= pos <= info["size"] and (pos==info["size"] or pos % CHUNK == 0))
                s.seek(pos)
                while pos < info["size"]:
                    block = s.read(min(CHUNK,info["size"]-pos))
                    check(block,"附件在发送期间已更改。")
                    packet = dict(request_id=rid,slot=slot,pos=pos,data=base64.b64encode(block).decode("ascii"))
                    result = mailbox.file(auth,"file_put",packet)
                    pos += len(block)
                    check(result.get("offset")==pos,"附件上传位置不匹配。")
            check(mailbox.file(auth,"file_finish",{"request_id":rid}).get("ready") is True)
        return mailbox.send(auth,dict(payload,files=files))


def locations(row, message, mailbox=None):
    if "local_ref" in message:
        key=(row["gid"],message["from_id"],row["member"],request_uuid(message["local_ref"]))
        with store(mailbox).connect() as db:
            entry=db.execute("SELECT paths FROM relay_local_paths WHERE gid=? AND sender=? AND recipient=? AND rid=?",
                             key).fetchone()
        if not entry:
            # A forged/obsolete reference must never open a path or stall later mail.
            return [dict(path="（本机路径引用无效，未访问文件）",name="",local=True)]
        return [dict(path=p,name=Path(p).name,local=True) for p in json.loads(entry[0])]
    files = message.get("files",[])
    if not files:
        return []
    manifest(files)
    return [dict(item,path=str(folder("Inbox",row,str(message["id"]),str(i+1))/item["name"]))
            for i,item in enumerate(files)]


def display(message, entries):
    if not entries:
        return message["text"]
    if entries[0].get("local"):
        return message["text"]+"\n"+"\n".join(i["path"] for i in entries)
    return message["text"]+"\n\n[Patos 附件 · 已校验，以下为本机路径]\n"+"\n".join(
        f'{i}. {item["path"]}（{item["size"]} 字节）' for i,item in enumerate(entries,1))


def download(row, mailbox, auth, message):
    entries = locations(row,message,mailbox)
    if "local_ref" in message:
        return entries
    for slot,item in enumerate(entries):
        target = Path(item["path"])
        part = target.parent / (".patos-" + item["sha256"] + ".part")
        if target == part:
            part = part.with_suffix(".partial")
        if target.exists() or target.is_symlink():
            info = target.lstat()
            check(regular(info) and stat.S_ISREG(info.st_mode) and info.st_nlink==1 and info.st_size==item["size"],
                  "本机目标文件已存在且不同，已保留原文件。")
            with target.open("rb") as f:
                check(hash_stream(f)==item["sha256"],"本机目标文件已更改，已保留原文件。")
            continue
        if part.exists() or part.is_symlink():
            info = part.lstat()
            check(regular(info) and stat.S_ISREG(info.st_mode) and info.st_nlink==1)
        with part.open("r+b" if part.exists() else "x+b") as f:
            pos = f.seek(0,os.SEEK_END)
            if pos != item["size"]:
                pos = 0 if pos > item["size"] else pos - pos%CHUNK
                f.truncate(pos)
                f.seek(pos)
            while pos < item["size"]:
                reply = mailbox.file(auth,"file_read",dict(id=message["id"],slot=slot,pos=pos))
                block = decode(reply.get("data"), min(CHUNK,item["size"]-pos))
                f.write(block)
                pos += len(block)
            f.seek(0)
            if hash_stream(f) != item["sha256"]:
                f.truncate(0)
                raise ValueError("附件校验失败，稍后重传。")
            os.fsync(f.fileno())
        # Publish without replacing an existing file. Windows rename never overwrites.
        if os.name == "nt":
            part.rename(target)
        else:
            os.link(part,target)
            part.unlink()
    return entries
