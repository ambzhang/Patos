"""Durable mailboxes for locally paired Patos desktop-chat connectors."""

from contextlib import closing, contextmanager
from datetime import datetime, timezone
from hashlib import sha256
import secrets
import sqlite3
from threading import Condition
from time import monotonic
from urllib.parse import parse_qs
from uuid import UUID

MAX_MEMBERS = 32


class MailboxError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def digest(token):
    return sha256(token.encode("ascii")).hexdigest()


SCHEMA = """
CREATE TABLE IF NOT EXISTS relay_groups (
    id TEXT PRIMARY KEY
);
CREATE TABLE IF NOT EXISTS retired_relay_groups (
    group_id TEXT PRIMARY KEY REFERENCES relay_groups(id),
    retired_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS relay_names (
    name TEXT PRIMARY KEY NOT NULL,
    group_id TEXT NOT NULL UNIQUE REFERENCES relay_groups(id)
);
-- Older clients retire every other group. Abort their entire transaction
-- rather than allowing them to invalidate named groups in a shared state dir.
CREATE TRIGGER IF NOT EXISTS protect_named_groups
BEFORE INSERT ON retired_relay_groups
WHEN EXISTS (SELECT 1 FROM relay_names WHERE group_id = NEW.group_id)
BEGIN
    SELECT RAISE(ABORT, '请升级 Patos 中继工具后再创建协作组。');
END;
CREATE TABLE IF NOT EXISTS relay_members (
    group_id TEXT NOT NULL REFERENCES relay_groups(id),
    id TEXT NOT NULL,
    position INTEGER NOT NULL,
    name TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    PRIMARY KEY (group_id, id)
);
CREATE TABLE IF NOT EXISTS relay_messages (
    id INTEGER PRIMARY KEY,
    group_id TEXT NOT NULL,
    sender_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    target TEXT NOT NULL,
    text TEXT NOT NULL,
    created_at TEXT NOT NULL,
    FOREIGN KEY (group_id, sender_id) REFERENCES relay_members(group_id, id),
    UNIQUE (group_id, sender_id, request_id),
    UNIQUE (group_id, id)
);
CREATE TABLE IF NOT EXISTS relay_deliveries (
    group_id TEXT NOT NULL,
    message_id INTEGER NOT NULL,
    recipient_id TEXT NOT NULL,
    delivered_at TEXT,
    PRIMARY KEY (message_id, recipient_id),
    FOREIGN KEY (group_id, message_id) REFERENCES relay_messages(group_id, id),
    FOREIGN KEY (group_id, recipient_id) REFERENCES relay_members(group_id, id)
);
CREATE INDEX IF NOT EXISTS relay_pending
ON relay_deliveries (group_id, recipient_id, message_id) WHERE delivered_at IS NULL;
"""


def now():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def member_names(names):
    names = [name.strip() for name in names]
    if not 2 <= len(names) <= MAX_MEMBERS:
        raise ValueError(f"接入人数必须为 2–{MAX_MEMBERS}。")
    if any(not name or len(name) > 64 or not name.isprintable() for name in names):
        raise ValueError("每个名称必须是 1–64 个可打印字符。")
    if len({name.casefold() for name in names}) != len(names):
        raise ValueError("同一组内的名称须各不相同。")
    return names


def request_uuid(value):
    try:
        if isinstance(value, str):
            return str(UUID(value))
    except ValueError:
        pass
    raise MailboxError(400, "request_id 必须为 UUID。")


class Mailbox:
    def __init__(self, database):
        self.database = database
        self.changed = Condition()

    @contextmanager
    def connect(self):
        with closing(sqlite3.connect(self.database, timeout=5)) as db:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys = ON")
            with db:
                yield db

    def initialize(self):
        with self.connect() as db:
            db.execute("PRAGMA journal_mode = WAL")
            import relay_files
            db.executescript(SCHEMA + relay_files.SCHEMA)

    def file(self, authorization, op, body):
        import relay_files
        return relay_files.dispatch(self, authorization, op, body)

    def create_group(self, names, db=None):
        if db is None:
            with self.connect() as connection:
                return self.create_group(names, connection)
        names = member_names(names)
        group_id = secrets.token_hex(12)
        members = [
            {"id": f"agent-{index}", "name": name, "token": secrets.token_urlsafe(32)}
            for index, name in enumerate(names, 1)
        ]
        db.execute("INSERT INTO relay_groups(id) VALUES (?)", (group_id,))
        db.executemany(
            "INSERT INTO relay_members VALUES (?, ?, ?, ?, ?)",
            [(group_id, member["id"], index, member["name"], digest(member["token"]))
             for index, member in enumerate(members, 1)],
        )
        return group_id, members

    @staticmethod
    def member(db, authorization):
        scheme, _, token = (authorization or "").partition(" ")
        if (scheme.lower() != "bearer" or len(token) != 43 or not token.isascii()
                or not all(char.isalnum() or char in "-_" for char in token)):
            raise MailboxError(401, "需要本组的接入凭据。")
        row = db.execute(
            "SELECT group_id, id, name FROM relay_members WHERE token_hash = ?", (digest(token),)
        ).fetchone()
        if row is None:
            raise MailboxError(401, "接入凭据无效。")
        return row

    @staticmethod
    def peers(db, group_id, member_id):
        return db.execute(
            "SELECT id, name FROM relay_members WHERE group_id = ? AND id <> ? ORDER BY position",
            (group_id, member_id),
        ).fetchall()

    def roster(self, authorization):
        with self.connect() as db:
            me = self.member(db, authorization)
            return {
                "group_id": me["group_id"], "self": {"id": me["id"], "name": me["name"]},
                "peers": [dict(peer) for peer in self.peers(db, me["group_id"], me["id"])],
            }

    def peer_ids(self, authorization):
        return [m["id"] for m in self.roster(authorization)["peers"]]

    def send(self, authorization, payload):
        if not isinstance(payload, dict):
            raise MailboxError(400, "请求体必须为 JSON 对象。")
        import relay_files
        request_id = request_uuid(payload.get("request_id"))
        text = payload.get("text")
        if not isinstance(text, str) or not text.strip() or len(text) > 12_000:
            raise MailboxError(400, "text 必须是 1–12000 个字符的有效文本。")
        try:
            text.encode("utf-8")
        except UnicodeEncodeError:
            raise MailboxError(400, "text 必须是有效的 Unicode 文本。")
        target = payload.get("to")
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            me = self.member(db, authorization)
            group_id, sender = me["group_id"], me["id"]
            peers = [row["id"] for row in self.peers(db, group_id, sender)]
            if target is None and len(peers) == 1:
                target = peers[0]
            if target != "*" and target not in peers:
                raise MailboxError(400, "to 必须为本组对端 ID，或使用 * 发送给全部对端。")
            recipients = peers if target == "*" else [target]
            previous = db.execute(
                "SELECT id, target, text FROM relay_messages "
                "WHERE group_id = ? AND sender_id = ? AND request_id = ?",
                (group_id, sender, request_id),
            ).fetchone()
            if previous:
                if previous["target"] != target or previous["text"] != text:
                    raise MailboxError(409, "该 request_id 已用于其他内容或收件方。")
                relay_files.link(db, group_id, sender, request_id, target, previous["id"], payload.get("files"),
                                 payload.get("local",[]),recipients,replay=True)
                return 200, {"id": previous["id"]}
            message_id = db.execute(
                "INSERT INTO relay_messages(group_id, sender_id, request_id, target, text, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?)",
                (group_id, sender, request_id, target, text, now()),
            ).lastrowid
            relay_files.link(db, group_id, sender, request_id, target, message_id, payload.get("files"),
                             payload.get("local",[]),recipients)
            db.executemany(
                "INSERT INTO relay_deliveries(group_id, message_id, recipient_id) VALUES (?, ?, ?)",
                [(group_id, message_id, recipient) for recipient in recipients],
            )
        with self.changed:
            self.changed.notify_all()
        return 201, {"id": message_id}

    def pending(self, authorization, query):
        fields = parse_qs(query, keep_blank_values=True)
        try:
            after = int(fields.get("after", ["0"])[0])
            limit = int(fields.get("limit", ["20"])[0])
            wait = int(fields.get("wait", ["0"])[0])
            if not 1 <= limit <= 100 or not 0 <= wait <= 25 or not 0 <= after < 2**63:
                raise ValueError
        except ValueError:
            raise MailboxError(400, "limit 必须为 1–100，wait 必须为 0–25 秒。")
        deadline = monotonic() + wait
        with self.changed:
            while True:
                with self.connect() as db:
                    db.execute("BEGIN")
                    me = self.member(db, authorization)
                    rows = db.execute(
                        'SELECT m.id, m.sender_id AS from_id, s.name AS "from", m.text, m.created_at '
                        "FROM relay_deliveries d JOIN relay_messages m ON m.id = d.message_id "
                        "JOIN relay_members s ON s.group_id = m.group_id AND s.id = m.sender_id "
                        "WHERE d.group_id = ? AND d.recipient_id = ? AND d.delivered_at IS NULL "
                        "AND m.id > ? ORDER BY m.id LIMIT ?",
                        (me["group_id"], me["id"], after, limit),
                    ).fetchall()
                    messages = [dict(row) for row in rows]
                    if messages:
                        import relay_files
                        for message in messages:
                            message.update(relay_files.metadata(db,message["id"],me["id"]))
                remaining = deadline - monotonic()
                if rows or remaining <= 0:
                    return {"messages": messages}
                self.changed.wait(min(remaining, 0.5))

    def acknowledge(self, authorization, payload):
        message_id = payload.get("id") if isinstance(payload, dict) else None
        if type(message_id) is not int or not 0 < message_id < 2**63:
            raise MailboxError(400, "id 必须为有效消息编号。")
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            me = self.member(db, authorization)
            key = (me["group_id"], me["id"], message_id)
            cursor = db.execute(
                "UPDATE relay_deliveries SET delivered_at = COALESCE(delivered_at, ?) "
                "WHERE group_id = ? AND recipient_id = ? AND message_id = ?", (now(), *key),
            )
            if cursor.rowcount != 1:
                raise MailboxError(404, "此消息不在你的信箱中。")
            import relay_files
            relay_files.release(db, message_id)
            row = db.execute(
                "SELECT delivered_at FROM relay_deliveries "
                "WHERE group_id = ? AND recipient_id = ? AND message_id = ?", key,
            ).fetchone()
        return {"id": message_id, "delivered_at": row["delivered_at"]}

    def receipt(self, authorization, query):
        request_id = request_uuid(parse_qs(query).get("request_id", [None])[0])
        with self.connect() as db:
            me = self.member(db, authorization)
            message = db.execute(
                "SELECT id FROM relay_messages WHERE group_id = ? AND sender_id = ? AND request_id = ?",
                (me["group_id"], me["id"], request_id),
            ).fetchone()
            if message is None:
                raise MailboxError(404, "此发信记录不存在。")
            rows = db.execute(
                "SELECT s.id AS recipient_id, s.name, d.delivered_at "
                "FROM relay_deliveries d JOIN relay_members s "
                "ON s.group_id = d.group_id AND s.id = d.recipient_id "
                "WHERE d.message_id = ? ORDER BY s.position", (message["id"],),
            ).fetchall()
        return {"id": message["id"], "recipients": [dict(row) for row in rows]}
