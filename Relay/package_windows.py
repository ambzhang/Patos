"""Build a Windows x64 one-file executable and an optional distribution ZIP."""
from pathlib import Path
import hashlib
import importlib.metadata
import os
import shutil
import struct
import subprocess
import sys
import zipfile


def package():
    if sys.platform != 'win32' or struct.calcsize("P") != 8 or sys.version_info < (3, 13):
        raise SystemExit("Use an x64 Windows Python 3.13 or newer.")
    root = Path(__file__).resolve().parent
    dest = Path(sys.argv[1] if len(sys.argv) > 1 else 'windows-dist').resolve()
    dest.mkdir(parents=True, exist_ok=True)
    build = dest/"build"
    build.mkdir(exist_ok=True)
    subprocess.run([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--noupx", "--onefile", "--console",
        "--name", "patos", "--paths", str(root), "--distpath", str(dest),
        "--workpath", str(build), "--specpath", str(build),
        "--add-data", f"{root / 'deepseek_host.mjs'};.",
        "--version-file", str(root/"windows/version.txt"),
        "--hidden-import", "windows_support", "--hidden-import", "host_connector",
        "--hidden-import", "cryptography.hazmat.bindings._rust",
        str(root/"windows/main.py"),
    ], check=True, cwd=root)
    binary = dest/"patos.exe"
    data = binary.read_bytes()
    pe = struct.unpack_from("<I", data, 0x3c)[0]
    if data[:2] != b'MZ' or data[pe:pe+6] != b'PE\0\0\x64\x86':
        raise RuntimeError("Expected x64 PE")
    bundle = dest/"Patos-Relay-CLI-0.8.20-Windows-x64.zip"
    with zipfile.ZipFile(bundle, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.write(binary, binary.name)
        archive.write(root.parent/"LICENSE", "LICENSE")
        for name in ("README.md", "README.en.md", "install.cmd"):
            archive.write(root/"windows"/name, name)
        license_file = Path(sys.base_prefix)/"LICENSE.txt"
        if license_file.exists():
            archive.write(license_file,"licenses/Python.txt")
        for distribution in ("PyInstaller","cryptography","cffi","pycparser","psutil"):
            dist = importlib.metadata.distribution(distribution)
            for f in dist.files or []:
                if f.name.upper().startswith(("LICENSE","COPYING","NOTICE")):
                    archive.write(dist.locate_file(f), "licenses/"+distribution+"/"+f.name)
    for file in (binary, bundle):
        checksum = hashlib.sha256(file.read_bytes()).hexdigest()
        (dest/(file.name+".sha256")).write_bytes(f"{checksum}  {file.name}\n".encode("ascii"))
        print(file.name, checksum)


if __name__ == "__main__":
    package()
