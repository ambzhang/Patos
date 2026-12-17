"""Local stdio contract for a trusted desktop host. Never expose this process as a model shell."""
import json
import re
import sys
from uuid import NAMESPACE_URL, uuid5
from portable_mailbox import digest, MailboxError
import lan_relay
import relay_files
from desktop_bridge import INVITE, bind_owner, envelope, states, transport


def platform(name):
    if not isinstance(name, str) or not re.fullmatch(r"[a-z][a-z0-9-]{0,47}", name):
        raise ValueError("客户端标识无效。")
    return "host." + name


def instances(default):
    seen = set()
    for state in states(default):
        if state.path in seen or not state.mailbox.database.is_file():
            continue
        seen.add(state.path)
        with state.mailbox.connect() as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_invites'").fetchone():
                yield state


def bindings(default, client, chat=None):
    for state in instances(default):
        with state.mailbox.connect() as db:
            if chat is None:
                rows = db.execute("SELECT * FROM desktop_chats WHERE platform=?", (client,)).fetchall()
            else:
                rows = db.execute("SELECT * FROM desktop_chats WHERE platform=? AND chat=?", (client,chat)).fetchall()
        for row in rows:
            yield state, row


def receipt_id(row, mid):
    return str(uuid5(NAMESPACE_URL, f"patos-host/{row['gid']}/{row['member']}/{mid}"))


def handle(default, client, msg):
    op = msg["op"]
    if op == "bindings":
        return [{"chat":r["chat"],"group":r["gid"],"member":r["member"],"cursor":r["position"]} for _,r in bindings(default,client)]
    chat = msg.get("chat")
    if not isinstance(chat,str) or not 1 <= len(chat) <= 256 or not chat.isprintable():
        raise ValueError("缺少宿主提供的当前对话标识。")
    if op == "bind":
        ticket = msg["invite"].removeprefix("PATOS-INVITE ").strip()
        if not INVITE.fullmatch("PATOS-INVITE " + ticket):
            raise ValueError("邀请码无效。")
        cursor = msg.get("cursor", 0)
        if type(cursor) is not int or not 0 <= cursor < 2**63:
            raise ValueError("无效的会话位置。")
        for state in instances(default):
            with state.mailbox.connect() as db:
                invite = db.execute("SELECT gid FROM desktop_invites WHERE hash=?", (digest(ticket),)).fetchone()
            if invite:
                if any(other.path != state.path for other,_ in bindings(default,client,chat)):
                    raise ValueError("此对话已绑定到另一中继实例。")
                member = bind_owner(state,client,chat,ticket,"",cursor)
                relay_files.announce(invite["gid"],member)
                return {"group":invite["gid"],"member":member,"chat":chat}
        if len(ticket) > 32:
            if any(other.path != default.path for other, _ in bindings(default, client, chat)):
                raise ValueError("此对话已绑定到另一中继实例。")
            gid, member = lan_relay.join(default, client, chat, ticket, "", cursor)
            return {"group": gid, "member": member, "chat": chat}
        raise ValueError("本机未找到该邀请。")
    for state,row in bindings(default,client,chat):
        if msg.get("group") != row["gid"]:
            raise ValueError("对话绑定已变更。")
        if op == "checkpoint":
            cursor=msg["cursor"]
            if type(cursor) is not int or not 0 <= cursor < 2**63: raise ValueError("无效的会话位置。")
            with state.mailbox.connect() as db:
                db.execute("UPDATE desktop_chats SET position=max(position,?) WHERE platform=? AND chat=? AND gid=?",(cursor,client,chat,row["gid"]))
            return {"cursor":cursor}
        mailbox, token = transport(state, row)
        if op == "send":
            eid=msg["event"]
            if not isinstance(eid,str) or not 1 <= len(eid) <= 256:
                raise ValueError("需要宿主提供稳定的消息事件标识。")
            payload = {"to":msg["to"],"text":msg.get("text","请查看附件。") if "files" in msg else msg["text"],
                       "request_id":str(uuid5(NAMESPACE_URL, f"patos-send/{row['gid']}/{row['member']}/{eid}"))}
            if "files" in msg:
                try:
                    _,result=relay_files.send(row,mailbox,token,payload,msg["files"])
                except MailboxError as exc:
                    if exc.status == 400:
                        relay_files.note_error(state,row,payload["request_id"],str(exc))
                        raise ValueError("附件未发送：" + str(exc)) from exc
                    raise
            else:
                _,result=mailbox.send(token,payload)
            return {"id":result["id"]}
        pending=mailbox.pending(token,"limit=1")["messages"]
        if op == "pending":
            if not pending:
                return []
            m = pending[0]
            files = relay_files.download(row, mailbox, token, m)
            entry = {"id":m["id"],"requestId":receipt_id(row,m["id"]),
                     "text":envelope(row["gid"],m["id"],m["from_id"],relay_files.display(m,files))}
            if files:
                entry["files"] = files
            return [entry]
        if op == "ack" and pending:
            m=pending[0]
            if msg.get("requestId")==receipt_id(row,m["id"]) and msg.get("text")==envelope(row["gid"],m["id"],m["from_id"],relay_files.display(m,relay_files.locations(row,m,mailbox))):
                return mailbox.acknowledge(token,{"id":m["id"]})
        raise ValueError("操作无效或回执与待投递原文不一致。")
    raise ValueError("当前对话尚未绑定。")


def serve_stdio(default, name):
    from sqlite3 import Error
    client=platform(name)
    for raw in sys.stdin:
        request_id=None
        try:
            if len(raw)>100000: raise ValueError("请求过长。")
            msg=json.loads(raw)
            request_id=msg["id"]
            result={"result":handle(default,client,msg)}
        except (OSError,ValueError,KeyError,TypeError,AttributeError,RuntimeError,Error,MailboxError) as exc:
            result={"error":str(exc)}
        print(json.dumps(dict(result,id=request_id),ensure_ascii=False),flush=True)
    return 0
