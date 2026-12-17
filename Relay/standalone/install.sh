#!/bin/sh
set -eu
installer_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'Patos Relay CLI needs Python 3.9 or newer on PATH.' >&2
    exit 1
fi
exec python3 -B "$installer_dir/install.py" "$@"
