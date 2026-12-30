#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
venv=${BUILD_DIR:-"$here/../build"}/secure-venv
if [[ ! -x "$venv/bin/python" ]] || ! cmp -s "$here/requirements.txt" "$venv/.goose-requirements.txt"; then
    echo "Install or refresh the optional transport with $here/setup.sh" >&2
    exit 1
fi
exec "$venv/bin/python" -B "$here/tunnel.py" "$@"
