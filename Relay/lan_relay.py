"""Pinned TLS transport for invited peers on directly connected private IPv4 networks.

The local HTTP service, desktop identities and admin operations stay on loopback.
Only the server that created the group owns its queue, IDs and receipts.
"""
from hashlib import sha256
from functools import lru_cache
import hmac
from ipaddress import IPv4Address, IPv4Interface
import json
import relay_files
import relay_delivery
from urllib.parse import parse_qs
import os
from pathlib import Path
import re
import secrets
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from portable_mailbox import MailboxError, digest

# Hex encodes exactly one IPv4 address, port and SHA-256 certificate fingerprint.
# The final part is the existing random 192-bit, single-member invitation.
PREFIX = r"L1-[0-9a-f]{76}-"
CODE = re.compile(r"(?:" + PREFIX + r")?[A-Za-z0-9_-]{32}")
MEMBER = re.compile(r"agent-(?:[1-9]|[12][0-9]|3[0-2])")
FILE_LIMIT = 4 * (relay_files.CHUNK // 3) + 4096
SCHEMA = """
CREATE TABLE IF NOT EXISTS lan_host (
 gid TEXT PRIMARY KEY, endpoint TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS lan_device (
 id INTEGER PRIMARY KEY CHECK (id=1), secret BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS lan_routes (
 gid TEXT NOT NULL, member TEXT NOT NULL, endpoint TEXT NOT NULL, token TEXT NOT NULL,
 PRIMARY KEY(gid,member),
 FOREIGN KEY(gid,member) REFERENCES desktop_chats(gid,member) ON DELETE CASCADE
);
"""


def private(address):
    a, b = address.packed[:2]
    return a == 10 or (a == 172 and 16 <= b <= 31) or (a == 192 and b == 168)


def interfaces():
    if sys.platform == "win32":
        from windows_support import interfaces as windows_interfaces
        return windows_interfaces()
    if sys.platform != "darwin":
        return []
    # Ignore loopback, tunnels, peer-to-peer and VM interfaces.
    text = subprocess.check_output(["/sbin/ifconfig", "-a"], text=True, timeout=2)
    found = []
    for block in re.split(r"(?m)(?=^\w+: flags=)", text):
        if not re.match(r"en\d+: flags=.*<UP,", block) or "status: inactive" in block:
            continue
        for ip, mask in re.findall(r"\binet ([0-9.]+) netmask (0x[0-9a-fA-F]+)", block):
            iface = IPv4Interface(ip + "/" + str(IPv4Address(int(mask, 16))))
            if private(iface.ip) and iface.network.prefixlen >= 8:
                found.append(iface)
    return found


@lru_cache(maxsize=1)
def peer_networks(interval):
    # Bound polling cost to one local interface query per process per 10 seconds.
    return tuple(i.network for i in interfaces())


def adjacent(address, network):
    return (private(address) and address in network and
            address not in (network.network_address, network.broadcast_address))


def unpack(endpoint):
    if not re.fullmatch(PREFIX, endpoint):
        raise ValueError("局域网邀请格式无效。")
    address = IPv4Address(int(endpoint[3:11], 16))
    port = int(endpoint[11:15], 16)
    if not private(address) or port < 1024:
        raise ValueError("仅允许连接局域网内的 Patos 中继。")
    return address, port, endpoint[15:-1]


def server_identity(folder):
    pem = folder / "lan-identity.pem"
    if not pem.exists() and sys.platform == "win32":
        from windows_support import create_identity
        create_identity(pem)
    if not pem.exists():
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            key, cert = Path(tmp)/"key", Path(tmp)/"cert"
            subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                            "-nodes", "-days", "3650", "-subj", "/CN=Patos LAN",
                            "-keyout", str(key), "-out", str(cert)], check=True, timeout=8,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            bundle = Path(tmp)/"identity"
            bundle.write_bytes(cert.read_bytes() + key.read_bytes())
            bundle.chmod(0o600)
            bundle.replace(pem)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(pem))
    certificate = pem.read_text().split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
    return ctx, sha256(ssl.PEM_cert_to_DER_cert(certificate)).hexdigest()


def write_frame(channel, body):
    raw = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode()
    if len(raw) + 1 > FILE_LIMIT:
        raise ValueError("局域网消息过长。")
    channel.sendall(raw + b"\n")


def read_frame(channel):
    with channel.makefile("rb") as stream:
        line = stream.readline(FILE_LIMIT + 1)
    if not line.endswith(b"\n") or len(line) > FILE_LIMIT:
        raise ValueError("局域网中继响应不完整。")
    body = json.loads(line)
    if not isinstance(body, dict):
        raise ValueError("局域网中继响应格式无效。")
    return body


def redeem(state, ticket, owner):
    if (not isinstance(ticket, str) or len(ticket) == 32 or not CODE.fullmatch(ticket)
            or not isinstance(owner, str) or not re.fullmatch("[0-9a-f]{64}", owner)):
        raise MailboxError(400, "局域网邀请格式无效。")
    identity = "lan/" + owner
    with state.mailbox.connect() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT i.* FROM desktop_invites i JOIN lan_host h ON i.gid=h.gid "
                         "WHERE i.hash=? AND h.endpoint=?", (digest(ticket), ticket[:-32])).fetchone()
        if not row or row["used_by"] not in (None, identity):
            raise MailboxError(403, "邀请无效、已换组或已由其他对话绑定。")
        if row["used_by"] is None:
            if row["expires"] < time.time():
                raise MailboxError(403, "邀请已过期，请重新生成。")
            if db.execute("SELECT 1 FROM desktop_invites WHERE gid=? AND used_by=?",
                          (row["gid"], identity)).fetchone():
                raise MailboxError(409, "同一组的两个成员需要不同的桌面对话。")
            db.execute("UPDATE desktop_invites SET used_by=? WHERE hash=?", (identity, digest(ticket)))
        cfg = state.path/"groups"/row["gid"]/(row["member"] + ".json")
        return {"group": row["gid"], "member": row["member"], "token": json.loads(cfg.read_text())["token"]}


def dispatch(state, request, endpoint):
    op = request.get("op")
    if op == "bind":
        ticket = request.get("invite")
        if not isinstance(ticket, str) or not ticket.startswith(endpoint):
            raise MailboxError(403, "邀请与当前局域网端点不匹配。")
        return redeem(state, ticket, request.get("owner"))
    if op not in ("send", "pending", "ack", "peers", "receipts", "report") + relay_files.OPS:
        raise MailboxError(404, "不支持的局域网操作。")
    token = request.get("token")
    if not isinstance(token, str) or not re.fullmatch("[A-Za-z0-9_-]{43}", token):
        raise MailboxError(401, "需要有效的局域网成员凭据。")
    with state.mailbox.connect() as db:
        valid = db.execute("SELECT 1 FROM relay_members m JOIN desktop_invites i "
                           "ON m.group_id=i.gid AND m.id=i.member JOIN lan_host h ON h.gid=i.gid "
                           "WHERE m.token_hash=? AND h.endpoint=? AND i.used_by LIKE 'lan/%'",
                           (digest(token), endpoint)).fetchone()
        if not valid:
            raise MailboxError(401, "局域网绑定已失效，请使用新邀请。")
    auth = "Bearer " + token
    if op in ("receipts", "report"):
        return relay_delivery.remote_status(state.mailbox, auth, op, request.get("body"))
    if op == "peers":
        return {"members":state.mailbox.peer_ids(auth)}
    if op in relay_files.OPS:
        return state.mailbox.file(auth, op, request.get("body"))
    if op == "send":
        body = request.get("body")
        if isinstance(body, dict) and isinstance(body.get("text"), str) and "\x00" in body["text"]:
            raise MailboxError(400, "消息包含无效字符。")
        return state.mailbox.send(auth, body)[1]
    if op == "ack":
        return state.mailbox.acknowledge(auth, request.get("body"))
    after = request.get("body") or 0
    if type(after) is not int or not 0 <= after < 2**63:
        raise MailboxError(400, "无效的信箱位置。")
    result = state.mailbox.pending(auth, f"limit=1&after={after}")
    if any(m.get("files") or m.get("local_ref") for m in result["messages"]) and request.get("files") != 1:
        raise MailboxError(426, "请升级 Patos 以接收附件。")
    return result


class PeerHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        try:
            with self.server.context.wrap_socket(self.request, server_side=True) as channel:
                try:
                    result = dispatch(self.server.state, read_frame(channel), self.server.endpoint)
                    reply = {"result": result}
                except MailboxError as error:
                    reply = {"error": str(error), "status": error.status}
                write_frame(channel, reply)
        except (OSError, ValueError, RecursionError):
            return


class PeerServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = sys.platform != "win32"
    request_queue_size = 32

    def __init__(self, state, iface):
        self.state, self.iface = state, iface
        self.slots = threading.BoundedSemaphore(32)
        self.context, pin = server_identity(state.path)
        self.endpoint = f"L1-{int(iface.ip):08x}{state.port:04x}{pin}-"
        super().__init__((str(iface.ip), state.port), PeerHandler)

    def verify_request(self, request, client_address):
        return adjacent(IPv4Address(client_address[0]), self.iface.network) and self.slots.acquire(False)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


class Listener:
    """One listener per active LAN address, shared by groups on that address."""

    def __init__(self, state):
        self.state = state
        self.servers = {}
        self.lock = threading.RLock()

    @property
    def endpoint(self):
        with self.lock:
            return next((s.endpoint for s in self.servers.values()), "")

    def _listen(self, iface):
        key = str(iface.ip)
        server = self.servers.get(key)
        if server and server.iface != iface:
            self._stop(key)
            server = None
        if not server:
            server = PeerServer(self.state, iface)
            threading.Thread(target=server.serve_forever, args=(0.1,), daemon=True).start()
            self.servers[key] = server
        return server.endpoint

    @staticmethod
    def _report(error):
        # No invitation, certificate, user path or command arguments in diagnostics.
        print(f"LAN listener: {type(error).__name__} errno={getattr(error, 'errno', None)}",
              file=sys.stderr, flush=True)

    def prepare(self, selection="", restoring=False):
        with self.lock:
            if not restoring and selection == "off":
                return ""
            try:
                choices = {str(i.ip): i for i in interfaces()}
                if not restoring:
                    iface = choices.get(selection) if selection else next(iter(choices.values()), None)
                    if not iface:
                        print("LAN listener: interface unavailable", file=sys.stderr, flush=True)
                        return ""
                    return self._listen(iface)
                with self.state.mailbox.connect() as db:
                    active = {str(unpack(r[0])[0]) for r in db.execute("SELECT DISTINCT endpoint FROM lan_host")}
                for key in self.servers.keys() - active:
                    self._stop(key)
                for key in choices.keys() & active:
                    try:
                        self._listen(choices[key])
                    except (OSError, ValueError, subprocess.SubprocessError) as error:
                        self._report(error)
                return self.endpoint
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                self._report(error)
                return ""

    def _stop(self, key):
        server = self.servers.pop(key)
        server.shutdown()
        server.server_close()

    def close(self):
        with self.lock:
            for key in list(self.servers):
                self._stop(key)


def request(endpoint, body):
    address, port, pin = unpack(endpoint)
    try:
        networks = peer_networks(int(time.monotonic() // 10))
    except (OSError, subprocess.SubprocessError) as exc:
        raise ValueError("暂时无法检查局域网连接。") from exc
    if not any(adjacent(address, network) for network in networks):
        raise ValueError("邀请的发起端不在当前局域网网段。请检查两台电脑的网络。")
    # Trust only the exact certificate in the user-supplied invitation. No DNS,
    # proxies, redirects or application bytes before the fingerprint comparison.
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    try:
        with socket.create_connection((str(address), port), timeout=2) as raw:
            if body.get("op") in relay_files.OPS:
                raw.settimeout(15)
            with ctx.wrap_socket(raw) as channel:
                actual = sha256(channel.getpeercert(binary_form=True)).hexdigest()
                if not hmac.compare_digest(actual, pin):
                    raise ValueError("局域网中继证书不匹配，未发送凭据。请向发起端核对邀请。")
                write_frame(channel, body)
                reply = read_frame(channel)
    except (OSError, RecursionError) as exc:
        raise ValueError("无法连接局域网中继，请检查发起端是否在线、地址和防火墙。") from exc
    if "error" in reply:
        if reply.get("status") == 401:
            raise MailboxError(401, "局域网绑定已失效，请使用新邀请。")
        if body.get("op") in relay_files.OPS:
            if reply.get("status") == 404:
                raise MailboxError(400, "附件不可用，请确认双方均已升级至 0.8.19。")
            raise MailboxError(400, "中继拒绝附件，请检查文件、容量及收件人。")
        if reply.get("status") == 400:
            raise MailboxError(400, "收件成员或消息格式无效。")
        raise ValueError("邀请已被使用、过期或已换组。请核对当前协作组和邀请。")
    if not isinstance(reply.get("result"), dict):
        raise ValueError("局域网中继未确认请求。")
    return reply["result"]


def join(state, platform, chat, ticket, location, position):
    endpoint = ticket[:-32]
    unpack(endpoint)
    # A fresh installation may have registered the connector but never hosted a group.
    with state.lock():
        state.start()
        with state.mailbox.connect() as db:
            db.execute("INSERT OR IGNORE INTO lan_device VALUES(1,?)", (secrets.token_bytes(32),))
            secret = db.execute("SELECT secret FROM lan_device").fetchone()[0]
        owner = hmac.new(secret, f"{endpoint}/{platform}/{chat}".encode(), sha256).hexdigest()
        try:
            result = request(endpoint, {"op": "bind", "invite": ticket, "owner": owner})
        except MailboxError as error:
            raise ValueError(str(error)) from error
        gid, member, token = (result.get(k) for k in ("group", "member", "token"))
        if (not all(isinstance(v, str) for v in (gid, member, token)) or not re.fullmatch("[a-f0-9]{24}", gid)
                or not MEMBER.fullmatch(member) or not re.fullmatch("[A-Za-z0-9_-]{43}", token)):
            raise ValueError("局域网绑定响应无效。")
        with state.mailbox.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT 1 FROM relay_groups WHERE id=?", (gid,)).fetchone():
                raise ValueError("局域网协作组与本机记录冲突。")
            current = db.execute("SELECT gid,member FROM desktop_chats WHERE platform=? AND chat=?",
                                 (platform, chat)).fetchone()
            if current and tuple(current) == (gid, member):
                return gid, member
            if current and current["gid"] == gid:
                raise ValueError("同组成员需要不同的桌面对话。")
            db.execute("DELETE FROM desktop_chats WHERE platform=? AND chat=?", (platform, chat))
            db.execute("INSERT INTO desktop_chats VALUES(?,?,?,?,?,?)", (platform, chat, gid, member, location, position))
            db.execute("INSERT INTO lan_routes VALUES(?,?,?,?)", (gid, member, endpoint, token))
    relay_files.announce(gid,member)
    return gid, member


class RemoteMailbox:
    def __init__(self, state, route):
        self.state, self.route = state, route
        self.local_store = state.mailbox

    def peer_ids(self,auth):
        members = self.call("peers").get("members")
        if not isinstance(members,list) or not members or not all(isinstance(m,str) and MEMBER.fullmatch(m) for m in members):
            raise ValueError("局域网成员列表无效。")
        return members

    def call(self, op, body=None):
        try:
            return request(self.route["endpoint"], {"op": op, "token": self.route["token"], "body": body, "files": 1})
        except MailboxError as error:
            if error.status == 401:
                with self.state.mailbox.connect() as db:
                    key = (self.route["gid"], self.route["member"])
                    db.execute("DELETE FROM desktop_chats WHERE gid=? AND member=?", key)
                    db.execute("DELETE FROM desktop_submissions WHERE gid=? AND member=?", key)
            raise

    def file(self, auth, op, body):
        return self.call(op, body)

    def send(self, auth, payload):
        result = self.call("send", payload)
        if type(result.get("id")) is not int:
            raise ValueError("局域网中继未确认发送。")
        return 200, result

    def pending(self, auth, query):
        after = int(parse_qs(query).get("after", ["0"])[0])
        result = self.call("pending", after)
        messages = result.get("messages")
        if not isinstance(messages, list) or len(messages) > 1:
            raise ValueError("局域网消息队列无效。")
        for m in messages:
            if (not isinstance(m, dict) or type(m.get("id")) is not int or not 0 < m["id"] < 2**63
                    or not isinstance(m.get("from_id"), str) or not MEMBER.fullmatch(m["from_id"])
                    or not isinstance(m.get("text"), str) or not 1 <= len(m["text"]) <= 12000
                    or "\x00" in m["text"]):
                raise ValueError("局域网消息格式无效。")
            if "files" in m:
                relay_files.manifest(m["files"])
        return result

    def acknowledge(self, auth, payload):
        result = self.call("ack", payload)
        if result.get("id") != payload["id"]:
            raise ValueError("局域网中继未确认回执。")
        with self.state.mailbox.connect() as db:
            db.execute("DELETE FROM desktop_submissions WHERE gid=? AND member=? AND message=?",
                       (self.route["gid"], self.route["member"], payload["id"]))
        return result
