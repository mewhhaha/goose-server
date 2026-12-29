#!/usr/bin/env bash
# Run complete compiled games through separate encrypted gateways.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
out=${BUILD_DIR:-"$here/../build"}
if [[ $# == 0 ]]; then set -- rts fps; fi
tests=()
for game in "$@"; do
    case "$game" in
        rts|fps) tests+=("SecureGames.test_$game") ;;
        *) echo "Usage: ./secure/games.sh [rts] [fps]" >&2; exit 2 ;;
    esac
    if [[ ! -x "$out/$game" ]]; then
        "$here/../build.sh" "$here/../examples/$game.goose"
    fi
done
if [[ ! -x "$out/secure-venv/bin/python" ]]; then "$here/setup.sh"; fi
exec timeout 90 "$out/secure-venv/bin/python" -B -Werror "$here/test.py" "${tests[@]}"
