#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
python=${BUILD_DIR:-"$here/../build"}/secure-venv/bin/python
if [[ ! -x "$python" ]]; then
    echo "Install the optional transport first with $here/setup.sh" >&2
    exit 1
fi
exec "$python" -B "$here/tunnel.py" "$@"
