#!/usr/bin/env bash
# No arguments starts a private match against a bot. An endpoint joins an
# arena that is already running. Restore the terminal even on interruption.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "Usage: ./play.sh [endpoint]"
    echo "No arguments starts a private match against a bot."
    echo "Join a server using a port, IPv4:port or [IPv6]:port."
    echo "WASD moves, X stops, Space tags and Q quits."
    exit 0
fi
if [[ ! -t 0 || ! -t 1 || $# -gt 1 ]]; then
    echo "Run ./play.sh [endpoint] in an interactive terminal." >&2
    exit 2
fi
out=${BUILD_DIR:-build}
# The standalone demo archive contains only the two prebuilt binaries.
if [[ -f ./build.sh ]]; then ./build.sh; fi
if [[ ! -x $out/client || ! -x $out/arena ]]; then
    echo "Missing arena or client executable in $out" >&2
    exit 1
fi
settings=$(stty -g)
server_pid=
bot_pid=
cleanup() {
    local status=$?
    stty "$settings" || true
    printf '\033[0m\033[?25h\033[?1049l' || true
    for pid in "$bot_pid" "$server_pid"; do
        if [[ $pid ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    if [[ $status != 0 && $status != 130 ]]; then
        echo "The match ended with status $status. Check the server and endpoint." >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
if [[ $# == 0 ]]; then
    coproc ARENA { exec "$out/arena" -- 0; }
    server_pid=$ARENA_PID
    read -r -t 5 ready port <&"${ARENA[0]}"
    [[ $ready == ready ]]
    "$out/client" -- "$port" bot >/dev/null &
    bot_pid=$!
else
    port=$1
fi
stty -echo -icanon min 1 time 0
printf '\033[?1049h\033[?25l\033[2J\033[H'
printf 'Connecting to the arena... Q cancels.\n'
"$out/client" -- "$port"
