#!/usr/bin/env bash
# Install only the optional TLS/QUIC transport, in its own Python environment.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
venv=${BUILD_DIR:-"$here/../build"}/secure-venv
python=${PYTHON:-python3}
"$python" -c 'import sys; sys.version_info >= (3, 11) or sys.exit("Use Python 3.11 or newer")'
if [[ ! -x "$venv/bin/python" ]]; then
    "$python" -m venv "$venv"
fi
"$venv/bin/python" -m pip --disable-pip-version-check install \
    --only-binary=:all: --require-hashes -r "$here/requirements.txt"
"$venv/bin/python" -m pip check
