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
    if [[ $arg == --secure && ! -x ${BUILD_DIR:-"$here/build"}/secure-venv/bin/python ]]; then
        "$here/secure/setup.sh" >&2
    fi
done
"$here/build.sh" "$here/examples/rts.goose" "$here/examples/fps.goose" >&2
if [[ ${BACKEND:-x64} == aarch64 && $(uname -m) != aarch64 ]]; then
    export RUNNER=${RUNNER:-qemu-aarch64}
fi
exec python3 -B "$here/tests/games.py" "$@"
