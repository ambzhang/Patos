"""Bindings between an invited relay member and one local desktop conversation."""
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import sqlite3
import threading
import subprocess
import sys
import time
from uuid import UUID, uuid5, NAMESPACE_URL

import lan_relay
import relay_files
import relay_delivery as delivery
from portable_mailbox import MailboxError, digest


def lock_file(file, exclusive=True, blocking=True):
    if sys.platform == "win32":
        from windows_support import lock_file as windows_lock
        windows_lock(file, exclusive, blocking)
    else:
        import fcntl
        mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        fcntl.flock(file, mode | (0 if blocking else fcntl.LOCK_NB))


INVITE = re.compile(r"PATOS-INVITE (" + lan_relay.CODE.pattern + ")")
OUTBOUND = re.compile(r"^PATOS_(SEND|FILE) (agent-[1-9]\d*|\*) ([^\r\n]{1,12000})\r?$", re.MULTILINE)
ENVELOPE = re.compile(r"^\[Patos ([0-9a-f]{24})/(\d+) 来自 agent-\d+\]\n")
CODEX_EXECUTABLES = (
    Path("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"),
    Path("Contents/Resources/codex"),
    Path("Contents/MacOS/codex"),
)


def codex_binary():
    if sys.platform == "win32":
        from windows_support import codex_binary as windows_codex
        return windows_codex()
    for folder in (Path("/Applications"), Path.home()/"Applications"):
        for app in ("ChatGPT.app", "Codex.app"):
            for relative in CODEX_EXECUTABLES:
                candidate = folder/app/relative
                if candidate.is_file() and os.access(candidate, os.X_OK):
                    return candidate
    return None


SCHEMA = """
CREATE TABLE IF NOT EXISTS desktop_invites (
 hash TEXT PRIMARY KEY, gid TEXT NOT NULL, member TEXT NOT NULL, expires INTEGER NOT NULL,
 used_by TEXT, UNIQUE(gid,member)
);
CREATE TABLE IF NOT EXISTS desktop_chats (
 platform TEXT NOT NULL, chat TEXT NOT NULL, gid TEXT NOT NULL, member TEXT NOT NULL,
 transcript TEXT NOT NULL, position INTEGER NOT NULL,
 PRIMARY KEY(platform,chat), UNIQUE(gid,member)
);
CREATE TABLE IF NOT EXISTS desktop_submissions (
 gid TEXT NOT NULL, member TEXT NOT NULL, message INTEGER NOT NULL,
 state TEXT NOT NULL, PRIMARY KEY(gid,member,message)
);
"""


def prepare(state):
    with state.mailbox.connect() as db:
        db.executescript(SCHEMA + lan_relay.SCHEMA + delivery.SCHEMA)
        if "scan_from" not in {r["name"] for r in db.execute("PRAGMA table_info(desktop_submissions)")}:
            db.execute("ALTER TABLE desktop_submissions ADD COLUMN scan_from INTEGER NOT NULL DEFAULT 0")


def invitation(state, group, member, db=None, endpoint=""):
    if db is None:
        with state.mailbox.connect() as connection:
            return invitation(state, group, member, connection, endpoint)
    token = endpoint + secrets.token_urlsafe(24)
    db.execute("INSERT INTO desktop_invites VALUES (?,?,?,?,NULL)",
               (digest(token), group, member, int(time.time()) + 86400))
    return token


@contextmanager
def delivery_lock(state, replacing=False):
    with (state.path / "desktop-delivery.lock").open("a") as descriptor:
        lock_file(descriptor, exclusive=replacing)
        yield


def indexed_codex_transcript(home, sessions, chat):
    # Codex can keep the same chat ID while moving its live rollout to a new file.
    indexes = [p for p in home.glob("state_*.sqlite") if p.stem[6:].isdigit()]
    for index in sorted(indexes, key=lambda p: int(p.stem[6:]), reverse=True):
        try:
            with closing(sqlite3.connect(index.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.1)) as db:
                row = db.execute("SELECT rollout_path FROM threads WHERE id=?", (chat,)).fetchone()
            if not row or not row[0]:
                continue
            file = Path(row[0]).resolve()
            if not file.is_relative_to(sessions) or file.suffix != ".jsonl":
                continue
            with file.open("rb") as stream:
                header = json.loads(stream.readline(1024 * 1024))
            if header.get("type") == "session_meta" and (header.get("payload") or {}).get("id") == chat:
                return file
        except (OSError, ValueError, AttributeError, sqlite3.Error):
            continue
    return None


def transcript(platform, chat):
    if platform == "antigravity":
        return Path.home()/".gemini"/"antigravity"/"brain"/chat/".system_generated/logs/transcript.jsonl"
    home = Path(os.environ.get("CODEX_HOME") or Path.home()/".codex")
    sessions = (home/"sessions").resolve()
    live = indexed_codex_transcript(home, sessions, chat)
    if live:
        return live
    return next(sessions.glob("*/*/*/rollout-*-" + chat + ".jsonl"), None)


def claim(state, platform, chat, ticket):
    chat = str(UUID(chat))
    ticket = ticket.removeprefix("PATOS-INVITE ").strip()
    if not lan_relay.CODE.fullmatch(ticket):
        raise ValueError("邀请码格式无效。")
    path = transcript(platform, chat)
    if path is None or not path.is_file():
        raise ValueError("桌面对话尚未就绪。")
    return bind_owner(state, platform, chat, ticket, str(path), path.stat().st_size)


def bind_owner(state, platform, chat, ticket, location, position):
    owner = platform + "/" + chat
    with state.mailbox.connect() as db:
        db.execute("BEGIN IMMEDIATE")
        invite = db.execute("SELECT * FROM desktop_invites WHERE hash=?", (digest(ticket),)).fetchone()
        if not invite or invite["used_by"] not in (None, owner):
            raise ValueError("邀请码无效或已被其他对话使用。")
        group, member = invite["gid"], invite["member"]
        current = db.execute("SELECT gid,member FROM desktop_chats WHERE platform=? AND chat=?",
                             (platform, chat)).fetchone()
        if current and tuple(current) == (group, member):
            return member
        if invite["used_by"] or invite["expires"] < time.time():
            raise ValueError("邀请码已失效，请重新生成。")
        if current and current["gid"] == group:
            raise ValueError("同一协作组的两个成员需要两个不同的桌面对话。")
        db.execute("DELETE FROM desktop_chats WHERE platform=? AND chat=?", (platform, chat))
        db.execute("INSERT INTO desktop_chats VALUES (?,?,?,?,?,?)",
                   (platform, chat, group, member, location, position))
        db.execute("UPDATE desktop_invites SET used_by=? WHERE hash=?", (owner, digest(ticket)))
    return member


def transport(state, binding):
    with state.mailbox.connect() as db:
        route = db.execute("SELECT * FROM lan_routes WHERE gid=? AND member=?",
                           (binding["gid"], binding["member"])).fetchone()
    if route:
        return lan_relay.RemoteMailbox(state, route), None
    cfg = state.path/"groups"/binding["gid"]/(binding["member"] + ".json")
    return state.mailbox, "Bearer " + json.loads(cfg.read_text())["token"]


def events(path, start):
    """Read complete, newly appended rows only from this explicitly bound conversation."""
    with path.open("rb") as f:
        end = f.seek(0, os.SEEK_END)
        if end < start:
            yield end, None
            return
        f.seek(start)
        while f.tell() < end:
            raw = f.readline()
            if not raw.endswith(b"\n"):
                return
            try:
                row = json.loads(raw)
            except ValueError:
                row = None
            yield f.tell(), row


def visible(row, platform):
    if not isinstance(row, dict):
        return "", ""
    if platform == "antigravity":
        content = row.get("content") or ""
        if row.get("type") == "USER_INPUT" and isinstance(content, str):
            return "user", content.removeprefix("<USER_REQUEST>\n").split("\n</USER_REQUEST>")[0]
        if row.get("type") == "SYSTEM_MESSAGE" and row.get("source") == "SYSTEM" and isinstance(content, str):
            delivery = re.search(r"\n\[Message\] timestamp=\S+ sender=system priority=\S+ content=(\[Patos .*?)\n</SYSTEM_MESSAGE>\s*$", content, re.DOTALL)
            if delivery:
                return "user", delivery[1]
        if row.get("type") == "PLANNER_RESPONSE" and not row.get("tool_calls") and isinstance(content, str):
            return "assistant", content
    elif row.get("type") == "response_item":
        payload = row.get("payload") or {}
        role = payload.get("role")
        if payload.get("type") == "message" and role in ("assistant", "user"):
            if role == "assistant" and payload.get("phase") not in (None, "final_answer"):
                return "", ""
            kind = "output_text" if role == "assistant" else "input_text"
            blocks = payload.get("content") or []
            return role, "\n".join(b["text"] for b in blocks if b.get("type") == kind and isinstance(b.get("text"),str))
    return "", ""


def advance(state, binding, auth, mailbox=None):
    platform, chat, group, member = (binding[k] for k in ("platform", "chat", "gid", "member"))
    file = Path(binding["transcript"])
    # Keep the legacy idempotency keys for original Codex rollouts and for Antigravity.
    source = f"/{file.name}" if platform == "codex" and not file.stem.endswith("-"+chat) else ""
    start = position = binding["position"]
    for end, event in events(file, start):
        role, body = visible(event, platform)
        if (platform == "antigravity" and isinstance(event, dict)
                and "content" in (event.get("truncated_fields") or [])
                and (role in ("user", "assistant") or event.get("type") == "SYSTEM_MESSAGE")):
            # Keep the brief byte cursor and UUIDs. Never iterate old full replies as new events.
            rid = f"step/{end}"
            complete = delivery.complete_event(file, event)
            if complete is None:
                since = delivery.notice(state, binding, rid, "-", "incomplete")
                if time.time() - since < delivery.WAIT_SECONDS:
                    break
                delivery.notice(state, binding, rid, "-", "missing")
                position = end
                continue
            delivery.notice(state, binding, rid, "-", None)
            role, body = visible(complete, platform)
        position = end
        if role == "assistant":
            for i, match in enumerate(OUTBOUND.finditer(body)):
                key = str(uuid5(NAMESPACE_URL, f"patos/{group}/{member}/{chat}{source}/{position}/{i}"))
                try:
                    payload = {"to":match[2], "text":match[3], "request_id":key}
                    if match[1] == "FILE":
                        try:
                            info = json.loads(match[3])
                        except (ValueError, RecursionError):
                            raise MailboxError(400, "请按邀请中的附件格式填写 JSON。")
                        relay_files.check(isinstance(info,dict))
                        payload["text"] = info.get("text","请查看附件。")
                        relay_files.send(binding, mailbox or state.mailbox, auth, payload, info.get("files"))
                    else:
                        (mailbox or state.mailbox).send(auth, payload)
                    delivery.notice(state, binding, key, match[2], None)
                except (MailboxError, OSError, ValueError) as exc:
                    if not isinstance(exc, MailboxError) or exc.status not in (400, 409, 413):
                        delivery.notice(state, binding, key, match[2], "sending")
                        raise
                    delivery.notice(state, binding, key, match[2], "invalid")
                    if match[1] == "FILE":
                        relay_files.note_error(state,binding,key,str(exc))
        elif role == "user":
            acknowledge_visible(state, group, member, auth, body, mailbox)
    if position != start:
        with state.mailbox.connect() as db:
            db.execute("UPDATE desktop_chats SET position=? WHERE platform=? AND chat=? AND gid=? AND member=?",
                       (position, platform, chat, group, member))


def acknowledge_visible(state, group, member, auth, body, mailbox=None):
    mark = ENVELOPE.match(body)
    if not mark or mark[1] != group:
        return
    mid = int(mark[2])
    if mid >= 2**63:
        return
    if isinstance(mailbox, lan_relay.RemoteMailbox):
        with state.mailbox.connect() as db:
            submitted = db.execute("SELECT 1 FROM desktop_submissions WHERE gid=? AND member=? AND message=?",
                                   (group, member, mid)).fetchone()
        if submitted:
            pending = mailbox.pending(auth, f"limit=1&after={mid-1}")["messages"]
            if pending and pending[0]["id"] == mid and body.strip() == envelope(
                    group, mid, pending[0]["from_id"], relay_files.display(pending[0], relay_files.locations(
                        {"gid":group,"member":member},pending[0],mailbox))).strip():
                mailbox.acknowledge(auth, {"id": mid})
        return
    with state.mailbox.connect() as db:
        original = db.execute(
            "SELECT m.text,m.sender_id FROM desktop_submissions s JOIN relay_messages m ON m.id=s.message "
            "WHERE s.gid=? AND s.member=? AND s.message=?", (group, member, mid)
        ).fetchone()
        if original:
            message = dict(id=mid, text=original["text"], from_id=original["sender_id"], **relay_files.metadata(db,mid,member))
            expected = relay_files.display(message,relay_files.locations({"gid":group,"member":member},message,state.mailbox))
    if original and body.strip() == envelope(group, mid, original["sender_id"], expected).strip():
        (mailbox or state.mailbox).acknowledge(auth, {"id": mid})


def reconcile(state, binding, auth, mailbox=None):
    group, member = binding["gid"], binding["member"]
    with state.mailbox.connect() as db:
        if isinstance(mailbox, lan_relay.RemoteMailbox):
            offset = db.execute("SELECT min(scan_from) FROM desktop_submissions WHERE gid=? AND member=?",
                                (group, member)).fetchone()[0]
        else:
            offset = db.execute(
                "SELECT min(s.scan_from) FROM desktop_submissions s JOIN relay_deliveries d "
                "ON d.group_id=s.gid AND d.message_id=s.message AND d.recipient_id=s.member "
                "WHERE s.gid=? AND s.member=? AND d.delivered_at IS NULL", (group,member)
            ).fetchone()[0]
    if offset is not None:
        file = Path(binding["transcript"])
        for _, row in events(file, offset):
            if (binding["platform"] == "antigravity" and isinstance(row, dict)
                    and row.get("type") in ("USER_INPUT", "SYSTEM_MESSAGE")
                    and "content" in (row.get("truncated_fields") or [])):
                row = delivery.complete_event(file, row)
            role, text = visible(row, binding["platform"])
            if role == "user":
                acknowledge_visible(state, group, member, auth, text, mailbox)


def envelope(group, mid, sender, text):
    return f"[Patos {group}/{mid} 来自 {sender}]\n{text}"


def deliver(state, binding, auth, mailbox=None):
    active = mailbox or state.mailbox
    group, member = binding["gid"], binding["member"]
    after = 0
    while True:
        messages = active.pending(auth, f"limit=1&after={after}")["messages"]
        if not messages or messages[0]["id"] <= after:
            return
        message = messages[0]
        key = (group, member, message["id"])
        with state.mailbox.connect() as db:
            prior = db.execute("SELECT s.state,a.due FROM desktop_submissions s "
                               "LEFT JOIN desktop_attempts a USING(gid,member,message) "
                               "WHERE gid=? AND member=? AND message=?", key).fetchone()
        if not prior or (prior["state"] == "retry" and prior["due"] <= time.time()):
            break
        if prior["due"] and prior["due"] > time.time():
            return
        # Never replay uncertain submissions, including pre-upgrade failures.
        # Leave them unacknowledged, but let newer messages pass.
        after = message["id"]
    entries = relay_files.download(binding, active, auth, message)
    with delivery_lock(state):
        status = deliver_in_group(state, binding, message, entries)
    if status and isinstance(active, lan_relay.RemoteMailbox):
        active.call("report", {"id": message["id"], "state": status})


def deliver_in_group(state, binding, message, entries):
    group, member, chat = (binding[k] for k in ("gid", "member", "chat"))
    key = (group, member, message["id"])
    if binding["platform"] == "antigravity":
        if sys.platform == "win32":
            from windows_support import agentapi_binary
            binary = agentapi_binary()
        else:
            local = Path.home()/".gemini/antigravity/bin/agentapi"
            binary = str(local) if local.is_file() and os.access(local, os.X_OK) else shutil.which("agentapi")
        cmd = [binary, "send-message", chat]
    else:
        binary = codex_binary()
        cmd = [str(binary), "queue", "--resume", "--thread", chat, "--message"]
    text = envelope(group, message["id"], message["from_id"], relay_files.display(message, entries))
    with state.mailbox.connect() as db:
        db.execute("BEGIN IMMEDIATE")
        if not db.execute("SELECT 1 FROM desktop_chats WHERE platform=? AND chat=? AND gid=? AND member=?",
                          (binding["platform"], chat, group, member)).fetchone():
            return
        row = db.execute("SELECT s.state,a.attempts,a.due FROM desktop_submissions s "
                         "LEFT JOIN desktop_attempts a USING(gid,member,message) "
                         "WHERE gid=? AND member=? AND message=?", key).fetchone()
        if row:
            if row["state"] != "retry" or row["due"] > time.time():
                return
            attempts = row["attempts"] + 1
            db.execute("UPDATE desktop_submissions SET state='submitting' WHERE gid=? AND member=? AND message=?", key)
        else:
            attempts = 1
            db.execute("INSERT INTO desktop_submissions(gid,member,message,state,scan_from) "
                       "VALUES (?,?,?,'submitting',?)", (*key, Path(binding["transcript"]).stat().st_size))
        db.execute("INSERT OR REPLACE INTO desktop_attempts VALUES(?,?,?,?,?)",
                   (*key, attempts, time.time() + delivery.WAIT_SECONDS))
    try:
        if not binary:
            raise FileNotFoundError()
        result = subprocess.run(cmd + [text], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, timeout=30,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        status = "accepted" if result.returncode == 0 else ("unknown" if result.returncode < 0 else "failed")
    except subprocess.TimeoutExpired:
        status = "unknown"
    except (OSError, ValueError):
        status = "failed"
    due = time.time() + delivery.WAIT_SECONDS
    if status == "failed":
        if attempts <= len(delivery.RETRY_SECONDS):
            status = "retry"
            due = time.time() + delivery.RETRY_SECONDS[attempts-1]
        else:
            due = 0
    with state.mailbox.connect() as db:
        db.execute("UPDATE desktop_submissions SET state=? WHERE gid=? AND member=? AND message=?", (status,*key))
        db.execute("UPDATE desktop_attempts SET due=? WHERE gid=? AND member=? AND message=?", (due,*key))
    return status


def follow_codex_transcript(state, binding, auth, mailbox=None):
    home = Path(os.environ.get("CODEX_HOME") or Path.home()/".codex")
    live = indexed_codex_transcript(home, (home/"sessions").resolve(), binding["chat"])
    if live is None or str(live) == binding["transcript"]:
        return binding

    # Existing text in a replacement rollout may include copied history.
    # Acknowledge known submissions but do not forward old assistant replies again.
    try:
        reconcile(state, binding, auth, mailbox)
    except FileNotFoundError:
        pass
    with live.open("rb") as stream:
        end = stream.seek(0, os.SEEK_END)
        # Preserve a partially written row so it can be evaluated after its newline arrives.
        while end:
            start = max(0, end - 65536)
            stream.seek(start)
            tail = stream.read(end - start)
            newline = tail.rfind(b"\n")
            if newline >= 0:
                end = start + newline + 1
                break
            end = start

    owner = tuple(binding[k] for k in ("platform", "chat", "gid", "member"))
    with state.mailbox.connect() as db:
        changed = db.execute(
            "UPDATE desktop_chats SET transcript=?,position=? "
            "WHERE platform=? AND chat=? AND gid=? AND member=? AND transcript=? AND position=?",
            (str(live), end, *owner, binding["transcript"], binding["position"]),
        )
        if changed.rowcount and isinstance(mailbox, lan_relay.RemoteMailbox):
            db.execute("UPDATE desktop_submissions SET scan_from=0 WHERE gid=? AND member=?", owner[2:])
        elif changed.rowcount:
            db.execute(
                "UPDATE desktop_submissions SET scan_from=0 WHERE gid=? AND member=? "
                "AND message IN (SELECT message_id FROM relay_deliveries "
                "WHERE group_id=? AND recipient_id=? AND delivered_at IS NULL)", owner[2:] * 2,
            )
        return db.execute("SELECT * FROM desktop_chats WHERE platform=? AND chat=? AND gid=? AND member=?",
                          owner).fetchone()


def worker(state, platform, running=lambda: True):
    while running() and not state.path.exists():
        time.sleep(1)
    with (state.path/(platform + ".worker.lock")).open("a") as lock:
        try:
            lock_file(lock, blocking=False)
        except BlockingIOError:
            return
        prepare(state)
        reconciled = set()
        while running():
            try:
                if platform == "antigravity" and not state.status():
                    time.sleep(2)
                    continue
                with state.mailbox.connect() as db:
                    bindings = db.execute("SELECT * FROM desktop_chats WHERE platform=?", (platform,)).fetchall()
                for binding in bindings:
                    try:
                        mailbox, auth = transport(state, binding)
                        if platform == "codex":
                            binding = follow_codex_transcript(state, binding, auth, mailbox)
                            if binding is None:
                                continue
                        key = (binding["gid"], binding["member"], binding["chat"], binding["transcript"])
                        if key not in reconciled:
                            reconcile(state, binding, auth, mailbox)
                            reconciled.add(key)
                        advance(state, binding, auth, mailbox)
                        deliver(state, binding, auth, mailbox)
                    except (MailboxError, OSError, ValueError, sqlite3.Error):
                        continue
            except sqlite3.Error:
                pass
            time.sleep(1)


def registry():
    if sys.platform == "win32":
        from windows_support import user_root
        return user_root()/"Patos"/"relay-instances"
    return Path.home() / "Library/Application Support/Patos/relay-instances"


def states(default):
    from portable_relay import State
    yield default
    if os.environ.get("PATOS_DISABLE_DESKTOP") == "1":
        return
    for path in registry().glob("*.json"):
        try:
            data = json.loads(path.read_text())
            state = State(data["directory"], data["port"])
            if state.path != default.path and state.mailbox.database.is_file():
                yield state
        except (KeyError, OSError, ValueError):
            continue


def latest_user_invitation(path, ticket):
    # Only a fresh user paste may direct a desktop tool to a LAN host.
    # Read a bounded tail, excluding assistant replies, tools and relayed envelopes.
    with path.open("rb") as stream:
        length = stream.seek(0, os.SEEK_END)
        stream.seek(max(0, length - 2 * 1024 * 1024))
        lines = stream.read().splitlines()
    for raw in reversed(lines):
        try:
            role, body = visible(json.loads(raw), "codex")
        except (ValueError, AttributeError, TypeError):
            continue
        if role == "user":
            body = body.strip()
            return bool(body) and body.splitlines()[0].strip() == "PATOS-INVITE " + ticket
    return False


def claim_invitation(default, platform, chat, ticket):
    ticket = ticket.removeprefix("PATOS-INVITE ").strip()
    if not lan_relay.CODE.fullmatch(ticket):
        raise ValueError("邀请码格式无效。")
    for state in states(default):
        if not state.mailbox.database.is_file():
            continue
        with state.mailbox.connect() as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_invites'").fetchone() and db.execute(
                "SELECT 1 FROM desktop_invites WHERE hash=?", (digest(ticket),)
            ).fetchone():
                member = claim(state,platform,chat,ticket)
                gid=db.execute("SELECT gid FROM desktop_invites WHERE hash=?", (digest(ticket),)).fetchone()
                if gid:
                    relay_files.announce(gid[0],member)
                return member
    if len(ticket) > 32:
        chat = str(UUID(chat))
        path = transcript(platform, chat)
        if path is None or not path.is_file():
            raise ValueError("桌面对话尚未就绪。")
        if platform == "codex" and not latest_user_invitation(path, ticket):
            raise ValueError("本次用户消息中未找到这份完整的局域网邀请，请将邀请原文单独发到本对话。")
        return lan_relay.join(default, platform, chat, ticket, str(path), path.stat().st_size)[1]
    raise ValueError("未找到本机签发的邀请码。")


def antigravity_service(default):
    workers = {}
    while True:
        for state in states(default):
            if not state.mailbox.database.is_file():
                continue
            thread = workers.get(state.path)
            if not thread or not thread.is_alive():
                thread = threading.Thread(target=worker,args=(state,"antigravity"),daemon=True)
                workers[state.path] = thread
                thread.start()
        time.sleep(3)


def codex_mcp(state):
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        response = {"jsonrpc":"2.0","id":msg["id"]}
        params = msg.get("params") or {}
        method = msg.get("method")
        if method == "initialize":
            result = {"protocolVersion":params.get("protocolVersion","2025-06-18"),"capabilities":{"tools":{}},
                      "serverInfo":{"name":"patos","version":"1"}}
        elif method == "tools/list":
            result = {"tools":[{"name":"bind_chat","description":"Bind this original desktop chat to the participant in the user's Patos invitation. Pass the entire first line, including the LAN prefix when present.",
                       "inputSchema":{"type":"object","properties":{"invite":{"type":"string"}},"required":["invite"]}}]}
        elif method == "tools/call" and params.get("name") == "bind_chat":
            try:
                meta = params.get("_meta") or {}
                chat = meta.get("threadId") or os.environ.get("CODEX_THREAD_ID")
                member = claim_invitation(state, "codex", chat or "", params["arguments"]["invite"])
                result = {"content":[{"type":"text","text":f"当前对话已绑定为 {member}。"}]}
            except (OSError, ValueError, TypeError, KeyError, RuntimeError, sqlite3.Error) as error:
                result = {"isError":True,"content":[{"type":"text","text":f"无法绑定当前对话。{error}"}]}
        elif method == "ping":
            result = {}
        else:
            response["error"] = {"code":-32601,"message":"Method not found"}
            result = None
        if result is not None:
            response["result"] = result
        print(json.dumps(response),flush=True)


def main(mode=None):
    from portable_relay import State
    state = State()
    mode = mode or sys.argv[1]
    if mode == "codex":
        codex_mcp(state)
    elif mode == "sidecar":
        antigravity_service(state)
    elif mode == "hook":
        data = json.load(sys.stdin)
        prompt = data.get("lastUserInput") or ""
        match = INVITE.fullmatch(prompt.strip().split("\n",1)[0])
        if match:
            try:
                member = claim_invitation(state,"antigravity",data["conversationId"],match[1])
                message = f"Patos 已将当前桌面对话绑定为 {member}。"
            except (KeyError, OSError, ValueError, RuntimeError, sqlite3.Error) as error:
                message = f"Patos 绑定失败。{error}"
            print(json.dumps({"injectSteps":[{"systemMessage":{"systemMessage":message}}]}))
        else:
            print("{}")


if __name__ == "__main__":
    main()
