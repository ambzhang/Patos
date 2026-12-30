#!/usr/bin/env python3
"""Install the bundled relay for the current user."""

import argparse
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import sys
import subprocess
from tempfile import TemporaryDirectory

FILES = (
    "patos", "relay_delivery.py", "relay_files.py", "lan_relay.py", "portable_relay.py", "portable_mailbox.py", "desktop_bridge.py",
    "desktop_setup.py", "host_connector.py", "deepseek_host.mjs",
)


def select_release(base, runtime, python):
    marker = json.loads((runtime / "standalone.json").read_text(encoding="utf-8"))
    version = marker["version"]
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){2}", version):
        raise ValueError("安装包版本无效。")
    marker["python"] = python
    configuration = json.dumps(marker, sort_keys=True) + "\n"
    fingerprint = sha256(configuration.encode())
    for name in FILES:
        fingerprint.update((runtime / name).read_bytes())
    releases = base / "releases"
    releases.mkdir(exist_ok=True)
    release = releases / (version + "-" + fingerprint.hexdigest()[:16])
    if not release.exists():
        with TemporaryDirectory(dir=releases) as temp:
            stage = Path(temp) / "release"
            stage.mkdir()
            for name in FILES:
                shutil.copy2(runtime / name, stage / name)
            (stage / "standalone.json").write_text(configuration, encoding="utf-8")
            launch = stage / "launch"
            command = shlex.join([python, "-B", str(base / "current" / "patos")])
            launch.write_text('#!/bin/sh\nexec ' + command + ' "$@"\n', encoding="utf-8")
            launch.chmod(0o755)
            stage.rename(release)
    return release


def install(prefix, name):
    runtime = Path(__file__).resolve().parent / "relay"
    base = prefix / "share" / "patos-relay"
    target = base / "current" / "launch"
    launcher = prefix / "bin" / name
    base.mkdir(parents=True, exist_ok=True)
    launcher.parent.mkdir(parents=True, exist_ok=True)
    with (base / "install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if os.path.lexists(launcher):
            if not launcher.is_symlink() or Path(os.readlink(launcher)) != target:
                raise ValueError(f"{launcher} 已有其他命令。可加 --command patos-relay 单独安装。")
        current = base / "current"
        if os.path.lexists(current) and not current.is_symlink():
            raise ValueError(f"{current} 已有文件，未覆盖。")
        release = select_release(base, runtime, sys.executable)
        with TemporaryDirectory(dir=base) as temp:
            pointer = Path(temp) / "current"
            pointer.symlink_to(release.relative_to(base), target_is_directory=True)
            pointer.replace(current)
        if not os.path.lexists(launcher):
            launcher.symlink_to(target)
    return launcher


def main():
    if sys.version_info < (3, 9):
        raise SystemExit("Patos Relay CLI 需要 Python 3.9 或更新版本。")
    arguments = argparse.ArgumentParser(description="为当前用户安装独立的 Patos 中继。")
    arguments.add_argument("--prefix", type=Path, default=Path.home() / ".local",
                           help="安装目录，默认 ~/.local")
    arguments.add_argument("--command", choices=["patos", "patos-relay"], default="patos",
                           help="终端里的命令名，默认 patos")
    args = arguments.parse_args()
    try:
        command = install(args.prefix.expanduser().resolve(), args.command)
    except (OSError, ValueError, KeyError) as error:
        arguments.exit(1, f"安装失败。{error}\n")
    print(f"已安装 {command}")
    if sys.platform == "darwin":
        subprocess.run([str(command), "relay", "setup"], check=True)
    print("只在发起端运行 " + shlex.join([str(command), "start", "-n", "2"]))
    if not shutil.which(args.command) or Path(shutil.which(args.command)).resolve() != command.resolve():
        print("也可把安装目录加入 PATH 后使用命令名。")
        print(f'export PATH={shlex.quote(str(command.parent))}:"$PATH"')


if __name__ == "__main__":
    main()
