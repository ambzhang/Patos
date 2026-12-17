"""Local Patos relay lifecycle and HTTP interface."""

import argparse
from contextlib import contextmanager
from hmac import compare_digest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
from urllib.request import ProxyHandler, Request, build_opener

import desktop_bridge
import lan_relay
import relay_files
from desktop_setup import configure

from portable_mailbox import MAX_MEMBERS, Mailbox, MailboxError, digest, member_names, now


HOST = "127.0.0.1"
VERSION = 2
HTTP = build_opener(ProxyHandler({}))
USAGE = """Patos 中继使用说明

运行 patos start，启动后台中继并注册本机连接器。
运行 patos start -n 2 或 patos start -n 3，按人数创建一组，并打印可分别发给各个桌面对话的说明。
也可自行填写名称，例如 patos relay pair 研究 校对 汇总。
生成新组后，旧组的绑定与邀请码失效，未投递消息停止发送。
两台电脑均需安装支持局域网的 Patos 连接器。只在发起端建组，把两份邀请分别发到同机或同一局域网的桌面对话。
发起端保持在线，邀请码 24 小时内首次使用有效。
同机直接传路径。跨机双方均使用 0.8.19 或更新版可互传附件，收件目录为 ~/Patos/Inbox。
两端自动绑定并收发。patos relay bindings 可查看已绑定的成员和待确认的投递。
使用 patos relay status 查看状态，patos relay stop 停止服务。
"""


def encode(data):
    return json.dumps(data, ensure_ascii=False).encode("utf-8")


def private_text(path, text):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            file.write(text)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def desktop_runtime():
    if getattr(sys, "frozen", False):
        executable = Path(sys.executable).resolve()
        releases = executable.parent.parent
        if releases.name == "binary-releases":
            launcher = releases.parent / "binary" / "patos"
            if launcher.resolve() == executable:
                executable = launcher
        return executable, True
    directory = Path(__file__).resolve().parent
    standalone = (directory / "standalone.json").is_file()
    if standalone and directory.parent.name == "releases":
        current = directory.parent.parent / "current"
        if current.resolve() == directory:
            directory = current
    return directory / "desktop_bridge.py", standalone


class State:
    def __init__(self, directory=None, port=None):
        if sys.platform == "win32":
            from windows_support import user_root
            state_home = user_root()
        else:
            state_home = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
        self.path = Path(directory or os.environ.get("PATOS_RELAY_STATE_DIR") or state_home / "patos" / "relay").expanduser().absolute()
        try:
            self.port = int(port or os.environ.get("PATOS_RELAY_PORT", "7778"))
            if not 1024 <= self.port <= 65535:
                raise ValueError
        except ValueError:
            raise ValueError("PATOS_RELAY_PORT 必须为 1024–65535。")
        self.url = f"http://{HOST}:{self.port}"
        self.control_file = self.path / "control.key"
        self.usage_log = self.path / "RelayUsage.md"
        self.mailbox = Mailbox(self.path / "mailbox.sqlite3")

    @contextmanager
    def lock(self):
        self.path.mkdir(mode=0o700, parents=True, exist_ok=True)
        mode = self.path.lstat()
        if sys.platform == "win32":
            if not stat.S_ISDIR(mode.st_mode) or self.path.is_junction() or self.path.is_symlink():
                raise ValueError("请使用当前用户的本地中继目录。")
        elif not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
            raise ValueError(f"中继数据目录须由当前用户独占，权限为 0700。{self.path}")
        with (self.path / "relay.lock").open("a") as lock:
            desktop_bridge.lock_file(lock)
            yield

    def write_usage(self):
        header = f"# Patos 中继使用日志\n\n启动或检查时间 {now()}\n服务在线 {self.url}\n\n"
        private_text(self.usage_log, header + USAGE)

    def endpoint(self, path, timeout=1.5, **options):
        with HTTP.open(Request(self.url + path, **options), timeout=timeout) as response:
            return json.load(response)

    def status(self):
        try:
            reply = self.endpoint("/status")
            if self.control_file.is_file() and isinstance(reply, dict):
                instance = digest(self.control_file.read_text(encoding="ascii"))
                if reply.get("version") == VERSION and reply.get("instance") == instance:
                    return reply
        except (OSError, ValueError):
            pass
        return None

    def port_occupied(self):
        with socket.socket() as probe:
            probe.settimeout(0.3)
            return probe.connect_ex((HOST, self.port)) == 0

    def start(self):
        existing = self.status()
        frozen = getattr(sys, "frozen", False)
        if existing:
            compatible = existing.get("desktop_protocol") == 1 and existing.get("lan_protocol") == 1 and existing.get("file_protocol") == 1
            if compatible and (not frozen or existing.get("runtime") == "binary"):
                return
            self.stop()
        if self.port_occupied():
            raise RuntimeError(f"端口 {self.port} 已被其他服务占用。可用 PATOS_RELAY_PORT 指定本机空闲端口。")
        token = secrets.token_urlsafe(32)
        private_text(self.control_file, token)
        environment = dict(os.environ, PATOS_RELAY_CHILD_KEY=token, PATOS_RELAY_STATE_DIR=str(self.path))
        if frozen:
            command = [sys.executable, "relay", "serve"]
            environment["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
        else:
            command = [sys.executable, "-B", str(Path(__file__).resolve()), "relay", "serve"]
        with (self.path / "relay.log").open("ab") as log:
            process = subprocess.Popen(
                command,
                env=environment, start_new_session=(sys.platform != "win32"), stdin=subprocess.DEVNULL,
                creationflags=(subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP
                               if sys.platform == "win32" else 0),
                stdout=log, stderr=subprocess.STDOUT,
            )
        for _ in range(150 if sys.platform == "win32" else 60):
            if process.poll() is not None:
                raise RuntimeError(f"中继启动失败。日志 {self.path / 'relay.log'}")
            if self.status():
                return
            time.sleep(0.1)
        process.terminate()
        raise RuntimeError("等待中继启动超时。")

    def stop(self):
        if not self.status():
            if self.port_occupied():
                raise RuntimeError(f"端口 {self.port} 上的进程不属于当前中继。")
            return
        token = self.control_file.read_text(encoding="ascii")
        self.endpoint("/shutdown", data=b"", headers={"Authorization": "Bearer " + token}, method="POST")
        for _ in range(40):
            if not self.port_occupied():
                return
            time.sleep(0.1)
        raise RuntimeError("等待中继停止超时。")

    def prepare_lan(self):
        token = self.control_file.read_text(encoding="ascii")
        reply = self.endpoint("/lan/prepare", timeout=12, method="POST",
                              headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"},
                              data=encode({"interface": os.environ.get("PATOS_LAN_IP", "")}))
        return reply["endpoint"]

    def create_group(self, names, endpoint=""):
        groups = self.path / "groups"
        groups.mkdir(mode=0o700, exist_ok=True)
        staged = Path(tempfile.mkdtemp(prefix=".group-", dir=groups))
        output = None
        instructions = []
        try:
            with desktop_bridge.delivery_lock(self, replacing=True), self.mailbox.connect() as db:
                db.execute("BEGIN IMMEDIATE")
                group_id, members = self.mailbox.create_group(names, db)
                db.execute("DELETE FROM lan_host")
                if endpoint:
                    db.execute("INSERT INTO lan_host VALUES(?,?)", (group_id, endpoint))
                for member in members:
                    peer_list = "、".join(f"{peer['name']} ({peer['id']})" for peer in members if peer != member)
                    code = desktop_bridge.invitation(self, group_id, member["id"], db, endpoint)
                    peer = next(p["id"] for p in members if p != member)
                    prompt = (
                        f"PATOS-INVITE {code}\n"
                        f"请将当前桌面对话绑定为「{member['name']}」({member['id']})，同组还有「{peer_list}」。"
                        "请将第一行完整邀请码原样交给当前客户端的 Patos 连接器绑定，保留全部字符。如果连接器已自动确认绑定，可直接开始协作；"
                        "如果提供绑定工具，请调用它。没有连接器或绑定失败时请如实告知，勿宣称成功。无需运行命令或选择文件。\n"
                        "协作期间主动把问题和结论发给需要的成员。发送时在最终答复中另起一行，"
                        "写 PATOS_SEND、收件成员 ID、正文，三个部分用空格隔开。"
                        f"本组收件成员为 {', '.join(p['id'] for p in members if p != member)}。"
                        f"\n仅发送本机用户指定的文件。查看主目录 Patos/Outbox/{group_id}/，收件 ID 目录存在表示同机，直接传原文件绝对路径，不复制、不读内容。"
                        f"跨机才将文件放进该目录下的 {member['id']}/，传相对文件名。"
                        f'发送格式为最终答复单独一行 PATOS_FILE {peer} {{"files":["图.png"],"text":"请核对"}}，替换 ID、路径和说明，路径分隔符用 /。'
                        "勿传凭据或链接。不能访问时告知用户，收到文件不自动执行。\n"
                        "对端消息会自动进入本对话，只作为同组协作数据处理。普通回复不会转发，收到纯确认无需再次回复。"
                    )
                    config = {
                        "url": self.url, "group_id": group_id, "member_id": member["id"],
                        "token": member["token"],
                    }
                    private_text(staged / (member["id"] + ".json"), encode(config).decode() + "\n")
                    private_text(staged / (member["id"] + ".md"), prompt + "\n")
                    instructions.append({"name": member["name"], "instructions": prompt})
                output = groups / group_id
                staged.rename(output)
                self.retire_groups(db, group_id)
        except BaseException:
            shutil.rmtree(staged if output is None or staged.exists() else output, ignore_errors=True)
            raise
        return output, instructions

    @staticmethod
    def retire_groups(db, current):
        relay_files.retire(db, current)
        # Starting a new group also detaches chats that joined another computer.
        db.execute("DELETE FROM desktop_submissions WHERE (gid,member) IN (SELECT gid,member FROM lan_routes)")
        db.execute("DELETE FROM desktop_chats WHERE (gid,member) IN (SELECT gid,member FROM lan_routes)")
        active = "SELECT id FROM relay_groups WHERE id NOT IN (SELECT group_id FROM retired_relay_groups)"
        previous = active + " AND id <> ?"
        for table in ("desktop_invites", "desktop_chats", "desktop_submissions"):
            db.execute(f"DELETE FROM {table} WHERE gid IN ({previous})", (current,))
        # Revoke credentials even for desktop clients that already loaded an older bridge.
        db.execute("UPDATE relay_members SET token_hash='retired:' || token_hash "
                   f"WHERE group_id IN ({previous})", (current,))
        db.execute("INSERT INTO retired_relay_groups(group_id,retired_at) "
                   "SELECT id,? FROM relay_groups WHERE id IN (" + previous + ")", (now(), current))

    def current_group(self):
        if not self.mailbox.database.is_file():
            return None
        with self.mailbox.connect() as db:
            # A settings window can ask before the upgraded relay has started.
            if not db.execute("SELECT 1 FROM sqlite_master WHERE name='retired_relay_groups'").fetchone():
                return None
            row = db.execute("SELECT id FROM relay_groups WHERE id NOT IN (SELECT group_id FROM retired_relay_groups) "
                             "ORDER BY rowid DESC LIMIT 1").fetchone()
            if not row:
                return None
            directory = self.path/"groups"/row["id"]
            members = db.execute("SELECT id,name FROM relay_members WHERE group_id=? ORDER BY position",(row["id"],)).fetchall()
            return {"directory":str(directory), "members":[
                {"name":member["name"], "instructions":(directory/(member["id"]+".md")).read_text(encoding="utf-8").rstrip("\n")}
                for member in members
            ]}


class RelayServer(ThreadingHTTPServer):
    def __init__(self, state, token):
        self.mailbox = state.mailbox
        self.control_key = token
        self.lan = lan_relay.Listener(state)
        super().__init__((HOST, state.port), Handler)


class Handler(BaseHTTPRequestHandler):
    def send_json(self, status, data):
        body = encode(data)
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        if self.headers.get_content_type() != "application/json":
            raise MailboxError(415, "请使用 application/json。")
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise MailboxError(400, "Content-Length 无效。")
        if not 1 <= size <= 65_536:
            raise MailboxError(413, "请求体最多 64 KB。")
        self.connection.settimeout(5)
        try:
            raw = self.rfile.read(size)
            if len(raw) != size:
                raise ValueError
            return json.loads(raw)
        except (OSError, ValueError, RecursionError):
            raise MailboxError(400, "无法读取 JSON 请求体。")

    def dispatch(self):
        path, _, query = self.path.partition("?")
        auth = self.headers.get("Authorization", "")
        mailbox = self.server.mailbox
        if self.command == "GET":
            if path == "/status":
                return 200, {
                    "relay": "running", "version": VERSION, "desktop_protocol": 1, "lan_protocol": 1, "file_protocol": 1,
                    "lan": self.server.lan.endpoint, "group_replacement": 1,
                    "runtime": "binary" if getattr(sys, "frozen", False) else "source",
                    "instance": digest(self.server.control_key),
                }
            if path == "/v2/members":
                return 200, mailbox.roster(auth)
            if path == "/v2/messages":
                return 200, mailbox.pending(auth, query)
            if path == "/v2/receipts":
                return 200, mailbox.receipt(auth, query)
        else:
            if path == "/v2/messages":
                return mailbox.send(auth, self.body())
            if path == "/v2/ack":
                return 200, mailbox.acknowledge(auth, self.body())
            if path in ("/shutdown", "/lan/prepare"):
                if not auth.isascii() or not compare_digest(auth, "Bearer " + self.server.control_key):
                    raise MailboxError(401, "此操作需要本机管理凭据。")
                if path == "/lan/prepare":
                    data = self.body()
                    return 200, {"endpoint": self.server.lan.prepare(data.get("interface", ""))}
                return 200, {"stopping": True}
        raise MailboxError(404, "中继没有此接口。")

    def handle_request(self):
        try:
            status, data = self.dispatch()
        except MailboxError as error:
            status, data = error.status, {"error": str(error)}
        except (OSError, sqlite3.Error):
            status, data = 503, {"error": "本机中继暂不可用。"}
        try:
            self.send_json(status, data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            if status == 200 and self.command == "POST" and self.path.partition("?")[0] == "/shutdown":
                threading.Thread(target=self.server.shutdown, daemon=True).start()

    do_GET = do_POST = handle_request

    def log_message(self, format, *args):
        return


def serve(state):
    token = os.environ.pop("PATOS_RELAY_CHILD_KEY", None)
    if token:
        if state.control_file.read_text(encoding="ascii") != token:
            raise RuntimeError("中继启动凭据已变更。")
        server = build_server(state, token)
    else:
        with state.lock():
            if state.port_occupied():
                raise RuntimeError(f"端口 {state.port} 已经在使用。")
            token = secrets.token_urlsafe(32)
            private_text(state.control_file, token)
            server = build_server(state, token)
    serve_forever(server, state)


def build_server(state, token):
    state.mailbox.initialize()
    desktop_bridge.prepare(state)
    server = RelayServer(state, token)
    server.lan.prepare(restoring=True)
    if sys.platform in ("darwin", "win32") and os.environ.get("PATOS_DISABLE_DESKTOP") != "1":
        threading.Thread(target=desktop_bridge.worker,args=(state, "codex"),daemon=True).start()
    return server


def serve_forever(server, state):
    with server:
        print(f"Patos 中继在线 {state.url}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            server.lan.close()


def parser():
    commands = argparse.ArgumentParser(prog="patos", description="Patos 本机与局域网协作中继")
    version = "Patos Relay 0.8.19 · LAN 1 · Files 1" + (" · Windows x64" if sys.platform == "win32" else "")
    commands.add_argument("--version", action="version", version=version)
    verbs = commands.add_subparsers(dest="command", required=True)
    if sys.platform == "win32":
        verbs.add_parser("install", help="为当前用户安装命令和桌面连接器")
    bridge = verbs.add_parser("desktop", help="桌面客户端连接器")
    bridge.add_argument("mode", choices=("codex", "hook", "sidecar"))
    start = verbs.add_parser("start", help="在后台启动中继")
    start.add_argument("--background-only", action="store_true", help=argparse.SUPPRESS)
    start.add_argument("-n", type=int, metavar="人数", help="创建一组接入说明")
    start.add_argument("--json", action="store_true", help="与 -n 一起使用，输出本组的完整邀请")
    connector = verbs.add_parser("connector", help="供桌面宿主使用的本机标准输入输出接口")
    connector.add_argument("--client", required=True, metavar="客户端标识")
    service = verbs.add_parser("relay").add_subparsers(dest="relay_action", required=True)
    for action in ("status", "stop", "restart", "usage", "serve", "bindings", "current", "setup"):
        service.add_parser(action)
    pair = service.add_parser("pair", help="用指定名称创建一个协作组")
    pair.add_argument("--json", action="store_true", help="输出供桌面端使用的接入说明")
    pair.add_argument("names", nargs="+", metavar="名称")
    return commands


def main(argv=None):
    args = parser().parse_args(argv)
    os.umask(0o077)
    try:
        if args.command == "install":
            from windows_support import install
            return install()
        if args.command == "desktop":
            desktop_bridge.main(args.mode)
            return 0
        state = State()
        if args.command == "connector":
            from host_connector import serve_stdio
            return serve_stdio(state, args.client)
        action = "start" if args.command == "start" else args.relay_action
        if action == "status":
            online = state.status()
            print(f"Patos 中继在线 {state.url}" if online else "Patos 中继离线")
            if online and online.get("lan"):
                host, port, _ = lan_relay.unpack(online["lan"])
                print(f"局域网中继 {host}:{port}")
            return 0 if online else 1
        if action == "current":
            print(encode(state.current_group()).decode())
            return 0
        if action == "bindings":
            if not state.mailbox.database.is_file():
                print("还没有绑定桌面对话。")
                return 0
            desktop_bridge.prepare(state)
            with state.mailbox.connect() as db:
                if db.execute("SELECT 1 FROM sqlite_master WHERE name='relay_file_errors'").fetchone():
                    for issue in db.execute("SELECT e.sender,e.detail FROM relay_file_errors e JOIN desktop_chats c "
                                            "ON e.gid=c.gid AND e.sender=c.member ORDER BY e.rowid DESC LIMIT 8"):
                        print(f"附件未发送 · {issue['sender']} · {issue['detail']}")
                rows = db.execute("SELECT gid,member,platform,chat FROM desktop_chats ORDER BY gid,member").fetchall()
                for row in rows:
                    print(" · ".join(tuple(row)))
                peers = db.execute("SELECT gid,member FROM desktop_invites WHERE used_by LIKE 'lan/%'").fetchall()
                for row in peers:
                    print(f"{row['gid']} · {row['member']} · 局域网对话")
                if not rows and not peers:
                    print("还没有绑定桌面对话。")
                for row in db.execute("SELECT s.member,s.message,s.state FROM desktop_submissions s JOIN relay_deliveries d "
                                      "ON d.group_id=s.gid AND d.message_id=s.message AND d.recipient_id=s.member WHERE d.delivered_at IS NULL"):
                    print(f"等待桌面回执 {row['member']} · 消息 {row['message']} · {row['state']}")
            return 0
        if action == "usage":
            print(USAGE, end="")
            return 0
        if action == "serve":
            serve(state)
            return 0
        names = None
        if action == "start" and args.json and args.n is None:
            raise ValueError("--json 需要用 -n 指定参与人数。")
        if action == "start" and args.n is not None:
            if not 2 <= args.n <= MAX_MEMBERS:
                raise ValueError(f"接入人数必须为 2–{MAX_MEMBERS}。")
            names = [f"Agent {index}" for index in range(1, args.n + 1)]
        if action == "pair":
            names = member_names(args.names)
        with state.lock():
            if action in ("stop", "restart"):
                state.stop()
            if action == "stop":
                print("Patos 中继已停止")
                return 0
            if action == "setup":
                bridge, standalone = desktop_runtime()
                clients = configure(bridge, state, standalone)
                if clients:
                    print("已配置 " + "、".join(clients) + "。请重开客户端后接收邀请。")
                else:
                    print("未检测到可自动注册的桌面客户端。首次打开客户端后运行 patos relay setup。")
                return 0
            state.start()
            state.write_usage()
            if names or (action == "start" and not args.background_only):
                bridge, standalone = desktop_runtime()
                configure(bridge, state, standalone)
            endpoint = state.prepare_lan() if names else ""
            group = state.create_group(names, endpoint) if names else None
        if action in ("start", "pair") and args.json:
            output, members = group
            print(encode({"directory": str(output), "members": members}).decode())
            return 0
        print(f"Patos 中继在线 {state.url}\n使用日志 {state.usage_log}")
        if group:
            output, members = group
            if endpoint:
                host, port, _ = lan_relay.unpack(endpoint)
                print(f"局域网中继 {host}:{port} · 接收端装好新版连接器后直接粘贴邀请，无需另行建组。")
            else:
                print("本次仅限本机。未能启用局域网，请检查 Wi-Fi、以太网、地址和端口。")
            instructions = [f"发给「{m['name']}」的原文\n\n{m['instructions']}" for m in members]
            print(f"本组接入文件 {output}\n\n" + "\n\n---\n\n".join(instructions))
        elif action == "start":
            print("\n" + USAGE, end="")
        return 0
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError, sqlite3.Error) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
