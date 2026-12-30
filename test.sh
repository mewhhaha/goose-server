#!/usr/bin/env bash
# Keep all tests on the same compilation path as a game.
set -euo pipefail
cd "$(dirname "$0")"
out=${BUILD_DIR:-build}
tests=(tests/*_test.goose examples/*_test.goose)
./build.sh "${tests[@]}" tests/fixture.goose examples/arena.goose examples/client.goose \
    examples/rts.goose examples/fps.goose
runner=()
if [[ ${BACKEND:-x64} == aarch64 && $(uname -m) != aarch64 ]]; then
    export RUNNER=${RUNNER:-qemu-aarch64}
fi
if [[ -n ${RUNNER:-} ]]; then runner=("$RUNNER"); fi
for test in "${tests[@]}"; do
    timeout 30 "${runner[@]}" "$out/$(basename "$test" .goose)"
done
# No service should start with the monotonic clock disabled.
rc=0
timeout 5 "${runner[@]}" "$out/arena" --no-clock -- 0 > "$out/clock-test.log" || rc=$?
if [[ $rc != 1 ]] || ! grep -q '^listen failed -5$' "$out/clock-test.log"; then
    echo 'Expected --no-clock startup to fail' >&2
    exit 1
fi
timeout 45 python3 -B -Werror tests/samples.py
timeout 90 python3 -B -Werror tests/integration.py
timeout 30 python3 -B -Werror tests/match.py
timeout 10 python3 -B -Werror tests/links.py
# Run a late-joining, reconnecting client on a lossy link. Keep emulated
# map work below the 50 ms simulation budget on slower CI workers.
units=2048
if [[ -n ${RUNNER:-} ]]; then units=256; fi
timeout 150 python3 -B -Werror tests/games.py both --units "$units" --impaired --check-invalid
