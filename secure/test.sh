#!/usr/bin/env bash
# Standalone or after ./test.sh in x86-64 CI.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
out=${BUILD_DIR:-"$here/../build"}
if [[ ! -x "$out/secure-venv/bin/python" ]]; then "$here/setup.sh"; fi
if [[ ! -x "$out/fixture" ]]; then "$here/../build.sh" "$here/../tests/fixture.goose"; fi
exec timeout 90 "$out/secure-venv/bin/python" -B -Werror "$here/test.py"
