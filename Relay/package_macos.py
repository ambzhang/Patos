#!/usr/bin/env python3
"""Freeze the Python relay into a macOS universal2 executable."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    relay = Path(__file__).resolve().parent
    with (relay.parent / "Resources" / "Info.plist").open("rb") as file:
        version = plistlib.load(file)["CFBundleShortVersionString"]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    name = f"Patos-Relay-CLI-{version}-macOS-universal2"
    archive = output / (name + ".tar.gz")
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        work = Path(temporary)
        subprocess.run([
            sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--noupx",
            "--onedir", "--target-arch", "universal2", "--name", "patos",
            "--workpath", str(work / "build"), "--distpath", str(work / "dist"),
            "--specpath", str(work), "--paths", str(relay),
            "--add-data", f"{relay / 'deepseek_host.mjs'}:.",
            str(relay / "patos"),
        ], check=True)
        runtime = work / "dist" / "patos"
        binary = runtime / "patos"
        architectures = subprocess.check_output(["/usr/bin/lipo", "-archs", str(binary)], text=True).split()
        if set(architectures) != {"x86_64", "arm64"}:
            raise RuntimeError(f"The build is not universal2: {architectures}")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", str(binary)], check=True)
        release = work / name
        shutil.copytree(runtime, release, symlinks=True)
        framework = release / "_internal" / "Python.framework"
        if framework.is_dir():
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(framework)], check=True)
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", str(framework)], check=True)
        shutil.copy2(relay.parent / "LICENSE", release / "LICENSE")
        for file in ("install.sh", "README.md", "README.en.md"):
            shutil.copy2(relay / "macos" / file, release / file)
        python_license = Path(os.__file__).with_name("LICENSE.txt")
        if python_license.is_file():
            shutil.copy2(python_license, release / "LICENSE-Python.txt")
        import PyInstaller
        package = Path(PyInstaller.__file__).resolve().parent.parent
        for candidate in package.glob("pyinstaller-*.dist-info/licenses/COPYING.txt"):
            shutil.copy2(candidate, release / "LICENSE-PyInstaller.txt")
            break
        staged = work / archive.name
        with tarfile.open(staged, "w:gz", format=tarfile.PAX_FORMAT) as stream:
            stream.add(release, arcname=name)
        checksum = hashlib.sha256(staged.read_bytes()).hexdigest()
        staged.replace(archive)
        (output / (archive.name + ".sha256")).write_text(f"{checksum}  {archive.name}\n", encoding="ascii")
    print(archive)


if __name__ == "__main__":
    main()
