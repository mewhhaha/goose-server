#!/usr/bin/env bash
# Build the headless games and drive independent game clients.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
case ${1:-both} in
    -h|--help) exec python3 -B "$here/tests/games.py" --help ;;
    rts|fps|both) ;;
    *) echo "Usage: ./games.sh [rts|fps|both] [--help]" >&2; exit 2 ;;
esac
for arg in "$@"; do
    if [[ $arg == --help || $arg == -h ]]; then exec python3 -B "$here/tests/games.py" --help; fi
    if [[ $arg == --secure ]]; then
        "$here/secure/setup.sh" --if-needed >&2
    fi
done
# Standalone game archives ship the same runner with prebuilt executables.
if [[ -f "$here/build.sh" ]]; then
    "$here/build.sh" "$here/examples/rts.goose" "$here/examples/fps.goose" >&2
else
    out=${BUILD_DIR:-"$here/build"}
    if [[ ! -x "$out/rts" || ! -x "$out/fps" ]]; then
        echo "Missing rts or fps executable in $out" >&2
        exit 1
    fi
fi
if [[ ${BACKEND:-x64} == aarch64 && $(uname -m) != aarch64 ]]; then
    export RUNNER=${RUNNER:-qemu-aarch64}
fi
exec python3 -B "$here/tests/games.py" "$@"
