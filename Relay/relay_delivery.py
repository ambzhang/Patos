"""Desktop delivery bookkeeping. Never store message bodies or invitations here."""
import json
import re
import time

from portable_mailbox import MailboxError, now

SCHEMA = """
CREATE TABLE IF NOT EXISTS desktop_attempts (
 gid TEXT, member TEXT, message INTEGER, attempts INTEGER, due REAL,
 PRIMARY KEY(gid,member,message)
);
CREATE TABLE IF NOT EXISTS desktop_notices (
 gid TEXT, sender TEXT, rid TEXT, target TEXT, state TEXT, since REAL, created TEXT,
 PRIMARY KEY(gid,sender,rid)
);
CREATE TABLE IF NOT EXISTS desktop_reports (
 gid TEXT, member TEXT, message INTEGER, state TEXT,
 PRIMARY KEY(gid,member,message)
);
"""
LABELS = {
    "queued": "已发送 · 等待投递", "submitting": "正在投递", "accepted": "已提交 · 等待回执",
    "delivered": "已送达", "unknown": "投递结果未确认", "retry": "投递失败 · 重试中",
    "failed": "投递失败", "incomplete": "记录截断 · 等待完整内容", "missing": "记录不完整 · 未转发",
    "invalid": "发送失败 · 请求无效", "sending": "发送未确认 · 重试中", "offline": "无法查询远端回执",
}
RETRY_SECONDS = (2, 8, 30)
WAIT_SECONDS = 30


def reverse_lines(path):
    """Find a recent matching step without loading a growing transcript into memory."""
    with path.open("rb") as f:
        end = f.seek(0, 2)
        tail = b""
        while end:
            size = min(end, 65536)
            end -= size
            f.seek(end)
            lines = (f.read(size) + tail).split(b"\n")
            tail = lines[0]
            yield from reversed(lines[1:])
        yield tail


def complete_event(path, brief):
    """Use the full file only to recover a single newly observed public step."""
    step, created = brief.get("step_index"), brief.get("created_at")
    if type(step) is not int or not created:
        return None
    content = brief["content"]
    marker = re.search(r"\n<truncated (\d{1,12}) bytes>\n", content)
    if not marker:
        return None
    head, tail = content[:marker.start()], content[marker.end():]
    full = path.with_name("transcript_full.jsonl")
    if full.is_symlink():
        return None
    try:
        for raw in reverse_lines(full):
            if not raw:
                continue
            try:
                event = json.loads(raw)
            except (ValueError, RecursionError):
                continue
            if not isinstance(event, dict) or event.get("step_index") != step:
                continue
            if any(event.get(k) != brief.get(k) for k in ("created_at", "type", "source", "status")):
                continue
            text = event.get("content")
            if (event.get("tool_calls") or "content" in (event.get("truncated_fields") or [])
                    or not isinstance(text, str) or not text.startswith(head) or not text.endswith(tail)
                    or len(text.encode()) != len(head.encode()) + int(marker[1]) + len(tail.encode())):
                return None
            return event
    except OSError:
        pass
    return None


def notice(state, binding, rid, target, status):
    key = binding["gid"], binding["member"], rid
    with state.mailbox.connect() as db:
        if status is None:
            db.execute("DELETE FROM desktop_notices WHERE gid=? AND sender=? AND rid=?", key)
            return
        db.execute("INSERT INTO desktop_notices VALUES(?,?,?,?,?,?,?) "
                   "ON CONFLICT(gid,sender,rid) DO UPDATE SET state=excluded.state "
                   "WHERE state<>excluded.state", (*key, target, status, time.time(), now()))
        return db.execute("SELECT since FROM desktop_notices WHERE gid=? AND sender=? AND rid=?", key).fetchone()[0]


def recent(db, gid, sender=None):
    rows = db.execute("""
        SELECT m.id, m.created_at, m.sender_id AS sender, d.recipient_id AS target, d.delivered_at,
               CASE WHEN d.delivered_at IS NOT NULL THEN 'delivered'
                    ELSE COALESCE(s.state,r.state,'queued') END AS state
        FROM relay_messages m JOIN relay_deliveries d ON d.message_id=m.id AND d.group_id=m.group_id
        LEFT JOIN desktop_submissions s ON s.gid=m.group_id AND s.member=d.recipient_id AND s.message=m.id
        LEFT JOIN desktop_reports r ON r.gid=m.group_id AND r.member=d.recipient_id AND r.message=m.id
        WHERE m.group_id=? AND (? IS NULL OR m.sender_id=?) ORDER BY m.id DESC, d.recipient_id LIMIT 100
        """, (gid, sender, sender))
    return [dict(row) for row in rows]


def remote_status(mailbox, auth, op, body):
    with mailbox.connect() as db:
        me = mailbox.member(db, auth)
        gid, member = me["group_id"], me["id"]
        if op == "receipts":
            return {"rows": recent(db, gid, member)}
        if (not isinstance(body, dict) or type(body.get("id")) is not int or not 0 < body["id"] < 2**63
                or body.get("state") not in ("accepted", "unknown", "retry", "failed")):
            raise MailboxError(400, "无效的投递状态。")
        db.execute("INSERT OR REPLACE INTO desktop_reports SELECT group_id,recipient_id,message_id,? "
                   "FROM relay_deliveries WHERE group_id=? AND recipient_id=? AND message_id=? "
                   "AND delivered_at IS NULL", (body["state"], gid, member, body["id"]))
        return {}


def receipts(state, labels, selected=None):
    """Query the group owner for guest sends. Only return non-content metadata."""
    import lan_relay
    result = []
    with state.mailbox.connect() as db:
        routes = list(db.execute("SELECT * FROM lan_routes"))
        names = dict(labels)
        for route in routes:
            names.setdefault(route["gid"], route["gid"])
        for gid, name in names.items():
            if selected and name != selected:
                continue
            result.extend(dict(r, group=name) for r in recent(db, gid))
            for row in db.execute("SELECT sender,target,state,created AS created_at FROM desktop_notices "
                                  "WHERE gid=? ORDER BY created DESC LIMIT 100", (gid,)):
                result.append(dict(row, group=name, id=None, delivered_at=None))
    for route in routes:
        gid = route["gid"]
        if selected and gid != selected:
            continue
        try:
            data = lan_relay.request(route["endpoint"], {"op":"receipts", "token":route["token"]})
            for row in data["rows"][:100]:
                if (row["sender"] == route["member"] and lan_relay.MEMBER.fullmatch(row["target"])
                        and row["state"] in LABELS and type(row["id"]) is int
                        and isinstance(row["created_at"], str) and row["created_at"].isprintable()):
                    result.append(dict(group=gid, **{k: row[k] for k in
                                       ("id", "sender", "target", "state", "created_at", "delivered_at")}))
        except (OSError, ValueError, MailboxError, KeyError, TypeError):
            result.append(dict(group=gid, sender=route["member"], target="-", state="offline",
                               created_at=now(), delivered_at=None, id=None))
    return sorted(result, key=lambda r: r["created_at"], reverse=True)[:100]
