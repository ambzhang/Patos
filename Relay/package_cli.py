#!/usr/bin/env python3
"""Build the standalone Patos relay archive from the checked-in relay sources."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import plistlib
import shutil
import tarfile
from tempfile import TemporaryDirectory

from standalone.install import FILES


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Directory for the archive and checksum")
    args = parser.parse_args()
    source = Path(__file__).resolve().parent
    with (source.parent / "Resources" / "Info.plist").open("rb") as file:
        version = plistlib.load(file)["CFBundleShortVersionString"]
    label = f"Patos-Relay-CLI-{version}"
    args.output.mkdir(parents=True, exist_ok=True)
    archive = args.output / (label + ".tar.gz")
    with TemporaryDirectory(dir=args.output) as temp:
        folder = Path(temp) / label
        runtime = folder / "relay"
        runtime.mkdir(parents=True)
        shutil.copy2(source.parent / "LICENSE", folder / "LICENSE")
        for name in FILES:
            shutil.copy2(source / name, runtime / name)
        for name in ("install.py", "install.sh", "README.md", "README.en.md"):
            shutil.copy2(source / "standalone" / name, folder / name)
        (runtime / "standalone.json").write_text(json.dumps({"version": version}) + "\n", encoding="utf-8")
        staged = Path(temp) / archive.name
        with tarfile.open(staged, "w:gz", format=tarfile.PAX_FORMAT) as output:
            output.add(folder, arcname=label)
        checksum = sha256(staged.read_bytes()).hexdigest()
        staged.replace(archive)
        (args.output / (archive.name + ".sha256")).write_text(
            f"{checksum}  {archive.name}\n", encoding="ascii",
        )
    print(archive)


if __name__ == "__main__":
    main()
