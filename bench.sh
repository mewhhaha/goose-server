#!/usr/bin/env bash
# Measure synchronized player inputs against the compiled loopback game server.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    exec python3 -B bench/run.py --help
fi
./build.sh bench/room.goose bench/load.goose >&2
if [[ ${BACKEND:-x64} == aarch64 && $(uname -m) != aarch64 ]]; then
    export RUNNER=${RUNNER:-qemu-aarch64}
fi
exec python3 -B bench/run.py "$@"
