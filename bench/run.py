"""Measure UDP echo latency or time to authoritative snapshots on this machine."""

import argparse
import json
import os
from pathlib import Path
import select
import subprocess


BUILD = Path(os.environ.get("BUILD_DIR") or Path(__file__).resolve().parents[1] / "build")


def program(name, *args):
    runner = [os.environ["RUNNER"]] if os.environ.get("RUNNER") else []
    return [*runner, BUILD / name, "--", *map(str, args)]


def metrics(line):
    return {k: int(v) for k, v in (pair.split("=") for pair in line.split())}


def main():
    parser = argparse.ArgumentParser(prog="./bench.sh", description=__doc__)
    parser.add_argument("--players", type=int, default=64)
    parser.add_argument("--seconds", type=int, default=5)
    parser.add_argument("--hz", type=int, default=60, help="update rate per player")
    parser.add_argument("--size", type=int, default=32, help="payload bytes per update")
    parser.add_argument("--snapshot-hz", type=int, default=0,
                        help="broadcast rate at 1..60 Hz, or 0 for immediate echoes")
    args = parser.parse_args()
    if not 0 <= args.snapshot_hz <= 60:
        parser.error("snapshot rate must be 0..60 Hz")
    if not 1 <= args.players <= 256 or not 1 <= args.hz <= 240 or not 1 <= args.seconds <= 3600:
        parser.error("use 1..256 players, 1..240 Hz and 1..3600 seconds")
    if not 4 <= args.size <= 1168:
        parser.error("payload must be 4..1168 bytes")
    if args.players * args.hz * args.seconds > 2_000_000:
        parser.error("choose at most two million samples per run")

    server = subprocess.Popen(
        program("room", args.players, args.snapshot_hz), stdout=subprocess.PIPE, text=True
    )
    try:
        if not select.select([server.stdout], [], [], 5)[0]:
            raise TimeoutError("server did not start")
        ready, port = server.stdout.readline().split()
        if ready != "ready":
            raise RuntimeError("server did not start")
        driver = subprocess.check_output(
            program("load", port, args.players, args.hz, args.seconds, args.size, args.snapshot_hz),
            text=True, timeout=args.seconds * 2 + 15,
        )
        result = metrics(driver)
        # Read the server itself, excluding build tools and the load generator.
        proc = Path("/proc") / str(server.pid)
        status = (proc / "status").read_text().splitlines()
        peak_kib = next(int(line.split()[1]) for line in status if line.startswith("VmHWM:"))
        stat = (proc / "stat").read_text().split()
        cpu = (int(stat[13]) + int(stat[14])) / os.sysconf("SC_CLK_TCK")
    finally:
        server.terminate()
        try:
            output, _ = server.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()
            raise
    if server.returncode:
        raise RuntimeError(f"server exited with {server.returncode}")
    if args.snapshot_hz:
        result["snapshot_bytes"] = args.players * 4
        result["unconfirmed"] = result.pop("missing")
    else:
        del result["covered"], result["coalesced"]
    timing_key = "feedback_us" if args.snapshot_hz else "rtt_us"
    result[timing_key] = {key: result.pop(key) for key in ("p50", "p95", "p99", "max")}
    result["server"] = dict(metrics(output), peak_rss_kib=peak_kib, cpu_s=cpu)
    expected = args.players * args.hz * args.seconds
    if result["sent"] != expected or not 0 < result["server"]["inputs"] <= expected:
        raise RuntimeError(f"invalid input counts: {result}")
    inputs = result["server"]["inputs"]
    replies = result["received"]
    if args.snapshot_hz:
        distinct = result["covered"] - result["coalesced"]
        if (result["covered"] + result["unconfirmed"] != expected
                or not 0 < distinct <= min(replies, inputs)
                or replies > result["server"]["broadcasts"] * args.players):
            raise RuntimeError(f"invalid snapshot counts: {result}")
    elif replies + result["missing"] != expected or replies > inputs:
        raise RuntimeError(f"invalid echo counts: {result}")
    print(json.dumps({**vars(args), **result}, indent=2))


if __name__ == "__main__":
    main()
