"""Windows-only runtime services for Patos. Import lazily on other platforms."""
from datetime import datetime, timedelta, timezone
import ctypes
from functools import lru_cache
from ipaddress import IPv4Interface
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile


def user_root():
    return Path(os.environ.get("LOCALAPPDATA") or Path.home()/"AppData/Local")


def lock_file(file, exclusive=True, blocking=True):
    """Lock a byte beyond EOF. Closing the file releases this lock on Windows."""
    import msvcrt
    from ctypes import wintypes as w
    class Overlapped(ctypes.Structure):
        _fields_ = [("Internal", ctypes.c_size_t), ("InternalHigh", ctypes.c_size_t),
                    ("Offset", w.DWORD), ("OffsetHigh", w.DWORD), ("hEvent", w.HANDLE)]
    lock = ctypes.WinDLL("kernel32", use_last_error=True).LockFileEx
    lock.argtypes = (w.HANDLE, w.DWORD, w.DWORD, w.DWORD, w.DWORD, ctypes.POINTER(Overlapped))
    lock.restype = w.BOOL
    flags = (2 if exclusive else 0) | (0 if blocking else 1)
    if not lock(msvcrt.get_osfhandle(file.fileno()), flags, 0, 1, 0, ctypes.byref(Overlapped())):
        error = ctypes.get_last_error()
        if not blocking and error == 33:
            raise BlockingIOError("已有相同的连接器在运行。")
        raise ctypes.WinError(error)


def interfaces():
    import psutil
    from lan_relay import private
    result = []
    stats = psutil.net_if_stats()
    for name, entries in psutil.net_if_addrs().items():
        if re.search(r"loopback|virtualbox|vmware|vethernet|hyper-v|tailscale|wireguard|zerotier|\bvpn\b", name, re.I):
            continue
        if name in stats and not stats[name].isup:
            continue
        for item in entries:
            if item.family != socket.AF_INET or not item.netmask:
                continue
            try:
                iface = IPv4Interface(item.address + "/" + item.netmask)
            except ValueError:
                continue
            if private(iface.ip) and 8 <= iface.network.prefixlen <= 30:
                result.append(iface)
    return result


def create_identity(path):
    """Create a fresh per-user TLS identity without an external openssl command."""
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    subject = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "Patos LAN")])
    now = datetime.now(timezone.utc)
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=3650))
            .sign(key, hashes.SHA256()))
    with tempfile.TemporaryDirectory(dir=path.parent) as folder:
        temp = Path(folder)/"identity.pem"
        temp.write_bytes(cert.public_bytes(serialization.Encoding.PEM) +
                         key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                           serialization.NoEncryption()))
        temp.replace(path)


def executable_on_path(name):
    # Ignore relative PATH entries and the current working directory for child programs.
    for entry in os.environ.get("PATH", "").split(os.pathsep):
        root = Path(entry.strip('"'))
        if root.is_absolute() and root != Path.cwd() and (root/name).is_file():
            return root/name
    return None


def agentapi_binary():
    local = Path.home()/".gemini/antigravity/bin/agentapi.exe"
    return local if local.is_file() else executable_on_path("agentapi.exe")


@lru_cache(maxsize=1)
def codex_binary():
    # Check the native desktop runtime before any independently installed CLI.
    local = user_root()
    roots = [local/"Programs"/name for name in ("Codex", "ChatGPT", "OpenAI Codex")]
    if os.environ.get("ProgramFiles"):
        roots += [Path(os.environ["ProgramFiles"])/name for name in ("Codex", "ChatGPT")]
    powershell = Path(os.environ.get("SystemRoot", r"C:\Windows"))/"System32/WindowsPowerShell/v1.0/powershell.exe"
    if powershell.is_file():
        command = ("[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; "
                   "Get-AppxPackage -Name 'OpenAI.*' | Where-Object { $_.Name -match '^OpenAI\\.(Codex|ChatGPT)' } "
                   "| ForEach-Object { $_.InstallLocation }")
        try:
            proc = subprocess.run([str(powershell), "-NoProfile", "-NonInteractive", "-Command", command],
                                  stdin=subprocess.DEVNULL, capture_output=True, timeout=6,
                                  creationflags=subprocess.CREATE_NO_WINDOW)
            for line in proc.stdout.decode("utf-8-sig").splitlines():
                folder = Path(line.strip())
                if folder.is_absolute():
                    roots.extend([folder/"app", folder])
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass
    for root in roots:
        for suffix in ("resources/codex.exe", "resources/codex-cli/codex.exe",
                       "resources/codex-cli/bin/codex.exe", "resources/bin/codex.exe"):
            if (root/suffix).is_file():
                return root/suffix
    return executable_on_path("codex.exe")


def add_user_path(folder):
    import winreg
    with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, "Environment", 0,
                            winreg.KEY_QUERY_VALUE | winreg.KEY_SET_VALUE) as key:
        try:
            value, kind = winreg.QueryValueEx(key, "Path")
        except FileNotFoundError:
            value, kind = "", winreg.REG_EXPAND_SZ
        if kind not in (winreg.REG_SZ, winreg.REG_EXPAND_SZ):
            raise ValueError("当前用户 Path 格式异常，已保留原值。")
        if any(Path(os.path.expandvars(v.strip('"'))) == folder for v in value.split(";")):
            return
        winreg.SetValueEx(key, "Path", 0, kind, value.rstrip(";") + (";" if value else "") + str(folder))
    # Ask Explorer to refresh environment variables for future terminal windows.
    ctypes.windll.user32.SendMessageTimeoutW(0xffff, 0x001a, 0, "Environment", 2, 300, None)


def install():
    if not getattr(sys, "frozen", False):
        raise ValueError("请使用 Windows 版 patos.exe 安装。")
    exe = Path(sys.executable).resolve()
    folder = user_root()/"Programs"/"Patos Relay"/"bin"
    target, marker = folder/"patos.exe", folder/"patos-install.txt"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if target != exe:
        if target.exists() and (not marker.is_file() or marker.read_bytes() != b"Patos Relay CLI\n"):
            raise ValueError("目标目录已有其他 patos.exe，已保留原文件。")
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            staged = Path(tmp)/"patos.exe"
            shutil.copyfile(exe, staged)
            try:
                staged.replace(target)
            except PermissionError as error:
                raise ValueError("请先退出使用 Patos 的客户端并停止旧版中继，然后重试安装。") from error
        marker.write_bytes(b"Patos Relay CLI\n")
    add_user_path(folder)
    print(f"已安装 {target}。请重新打开终端和 Agent 客户端。", flush=True)
    if target == exe:
        from portable_relay import main
        return main(["relay", "setup"])
    return subprocess.run([str(target), "relay", "setup"],
                          env=dict(os.environ, PYINSTALLER_RESET_ENVIRONMENT="1")).returncode
