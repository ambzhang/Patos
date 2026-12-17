"""Register the local connectors used by a desktop pairing."""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

from desktop_bridge import codex_binary, registry
from hashlib import sha256


HARNESS_MARKER = "# Patos managed desktop connector"
HARNESS_INSERT = re.compile(
    rf"^{re.escape(HARNESS_MARKER)}\n- insert:\n    - id: patos-chat-relay\n"
    r'      name: ("(?:[^"\\]|\\.)*")$',
    re.MULTILINE,
)


def bundled_connector(path, filename):
    return isinstance(path, str) and Path(path).parts[-5:] == (
        "Patos.app", "Contents", "Resources", "Relay", filename
    )


def installed_connector(path, filename):
    return isinstance(path, str) and Path(path).parts[-3:] == ("patos-relay", "current", filename)


def can_migrate(path, filename):
    managed_host = filename == "deepseek_host.mjs" and isinstance(path, str) and Path(path).parts[-2:] == (
        "relay-connectors", filename
    )
    return managed_host or bundled_connector(path, filename) or installed_connector(path, filename)


def enable_harness(profile, module, standalone=False):
    """Add or migrate the Patos-managed Cordis insert and preserve explicit overrides."""
    from portable_relay import private_text
    file = profile / "cordis.patch.yml"
    row = "- insert:\n    - id: patos-chat-relay\n      name: " + json.dumps(str(module))
    previous = file.read_text(encoding="utf-8") if file.is_file() else ""
    if HARNESS_MARKER in previous or "id: patos-chat-relay" in previous:
        managed = HARNESS_INSERT.search(previous)
        if not standalone or not managed:
            return
        old_module = json.loads(managed[1])
        if old_module == str(module) or not can_migrate(old_module, "deepseek_host.mjs"):
            return
        updated = previous[:managed.start()] + HARNESS_MARKER + "\n" + row + previous[managed.end():]
    else:
        body = "\n".join(line for line in previous.splitlines() if line.strip() and not line.lstrip().startswith("#")).strip()
        if body == "[]":
            base = "\n".join(line for line in previous.splitlines() if line.strip() != "[]")
        elif not body or body.startswith("-"):
            base = previous
        else:
            raise ValueError("桌面配置不是可追加的插件列表，已保留原配置。")
        updated = base.rstrip() + "\n\n" + HARNESS_MARKER + "\n" + row + "\n"
    if file.is_file() and file.read_text(encoding="utf-8") != previous:
        raise ValueError("桌面配置刚刚变更，请重试。")
    if previous:
        backup = profile / "cordis.patch.before-patos.yml"
        if not backup.exists():
            private_text(backup, previous)
    private_text(file, updated)


def packaged_binary(path):
    if not isinstance(path, str):
        return False
    executable = Path(path)
    if sys.platform == "win32":
        from windows_support import user_root
        return executable == user_root()/"Programs"/"Patos Relay"/"bin"/"patos.exe"
    if executable.name != "patos":
        return False
    return executable.parts[-3:] == ("patos-relay", "binary", "patos") or bool(
        re.fullmatch(r"Patos-Relay-CLI-[0-9]+(?:\.[0-9]+){2}-macOS-universal2", executable.parent.name)
    )


def configure_codex(binary, bridge, python, standalone, frozen=False):
    executable, args = (str(bridge), ["desktop", "codex"]) if frozen else (python, ["-B", str(bridge), "codex"])
    command = [str(binary), "mcp"]
    current = subprocess.run([*command, "get", "patos", "--json"], capture_output=True, text=True, encoding="utf-8", timeout=10)
    if current.returncode == 0:
        entry = json.loads(current.stdout)
        transport = entry.get("transport") or {}
        if entry.get("enabled") is False:
            raise ValueError("Codex 中的 Patos MCP 未启用。")
        old_args = transport.get("args")
        old_executable = transport.get("command")
        if old_executable == executable and old_args == args:
            return
        custom = any(transport.get(key) for key in ("cwd", "env", "env_vars")) or any(
            entry.get(key) for key in ("enabled_tools", "disabled_tools", "startup_timeout_sec", "tool_timeout_sec")
        )
        python_bridge = (isinstance(old_args, list) and len(old_args) == 3
                         and old_args[0] == "-B" and old_args[2] == "codex"
                         and can_migrate(old_args[1], "desktop_bridge.py")
                         and Path(str(old_executable)).name.startswith("python3"))
        binary_bridge = old_args == ["desktop", "codex"] and packaged_binary(old_executable)
        if not (standalone and not custom and (python_bridge or binary_bridge)):
            raise ValueError("Codex 中已存在其他名为 patos 的 MCP 配置，已保留原配置。")
    else:
        listing = subprocess.run([*command, "list", "--json"], capture_output=True, text=True, encoding="utf-8", timeout=10, check=True)
        entries = json.loads(listing.stdout)
        if not isinstance(entries, list) or any(item.get("name") == "patos" for item in entries):
            raise ValueError("无法安全确认 Codex 的 patos MCP 配置，已保留原配置。")
    subprocess.run([*command, "add", "patos", "--", executable, *args],
                   check=True, stdout=subprocess.DEVNULL, timeout=15)


def configure(bridge, state, standalone=False):
    if sys.platform not in ("darwin", "win32") or os.environ.get("PATOS_DISABLE_DESKTOP") == "1":
        return
    from portable_relay import private_text
    frozen = getattr(sys, "frozen", False)
    python = sys.executable if standalone else "/usr/bin/python3"
    prefix = [str(bridge), "desktop"] if frozen else [python, "-B", str(bridge)]
    registry().mkdir(mode=0o700,parents=True,exist_ok=True)
    key = sha256(os.fsencode(state.path)).hexdigest()
    private_text(registry()/(key+".json"), json.dumps({"directory":str(state.path),"port":state.port}))
    profile = Path(os.environ.get("DSH_HOME") or Path.home()/".dsh")/"profiles"/"desktop"
    windows = sys.platform == "win32"
    clients = []
    if (profile/"package.json").is_file() and (windows or Path("/Applications/DeepSeek Harness.app").is_dir()):
        if frozen:
            module = registry().parent / "relay-connectors" / "deepseek_host.mjs"
            module.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            adapter = Path(__file__).with_name("deepseek_host.mjs").read_text(encoding="utf-8")
            payload = "const patosRelayExecutable = " + json.dumps(str(bridge), ensure_ascii=True) + ";\n" + adapter
            if not module.is_file() or module.read_text(encoding="utf-8") != payload:
                private_text(module, payload)
        else:
            module = bridge.with_name("deepseek_host.mjs")
        enable_harness(profile, module, standalone)
        clients.append("DeepSeek Harness")
    root = Path.home()/".gemini"/"config"
    name = "patos-chat-relay"
    if (root/"config.json").is_file() and (windows or Path("/Applications/Antigravity.app").exists()):
        plugin = root/"plugins"/name
        side = plugin/"sidecars"/"delivery"
        side.mkdir(parents=True,exist_ok=True)
        if windows:
            if any(c in prefix[0] for c in ('%', '!', '"', '\n', '\r')):
                raise ValueError("请将 Patos 安装在不含 %、! 或引号的路径。")
            cmd = '"' + prefix[0] + '" ' + subprocess.list2cmdline([*prefix[1:], "hook"])
        else:
            cmd = shlex.join([*prefix, "hook"])
        records = {
            plugin/"plugin.json":{"name":name,"version":"1.0.0","display_name":"Patos 对话中继",
                                  "description":"将邀请绑定到当前对话，并接收本机和局域网协作消息。"},
            plugin/"hooks.json":{name:{"PreInvocation":[{"type":"command","command":cmd,"timeout":12}]}},
            side/"sidecar.json":{"display_name":"Patos 收件","command":prefix[0],
                                "args":[*prefix[1:],"sidecar"],"restart_policy":"always"},
        }
        for dest,item in records.items():
            if not dest.exists() or json.loads(dest.read_text(encoding="utf-8")) != item:
                private_text(dest,json.dumps(item,ensure_ascii=False,indent=2)+"\n")
        config = root/"config.json"
        original = config.read_bytes()
        settings = json.loads(original)
        changed = False
        for field,key in (("plugins",name),("sidecars",name+"/delivery")):
            entry = settings.setdefault(field,{}).setdefault(key,{})
            if entry.get("enabled") is False:
                raise ValueError("Patos 插件已被关闭，请在反重力的扩展设置中启用。")
            if not entry.get("enabled"):
                entry["enabled"] = True
                changed = True
        if changed:
            if config.read_bytes()!=original:
                raise ValueError("反重力设置刚刚发生更改，请重试。")
            private_text(config,json.dumps(settings,ensure_ascii=False,indent=2)+"\n")
        clients.append("Antigravity")
    codex_home = Path(os.environ.get("CODEX_HOME") or Path.home()/".codex")
    binary = codex_binary()
    if binary and (standalone or (codex_home/"config.toml").is_file()):
        configure_codex(binary, bridge, python, standalone, frozen)
        clients.append("Codex")
    return clients
