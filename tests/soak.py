"""Exercise a full arena, repeated slot reuse, idle expiry and clean shutdown."""

import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import select
import subprocess

from integration import program
from match import stop


def launch(stack, name, *args):
    process = subprocess.Popen(program(name, "--", *args), stdout=subprocess.PIPE, text=True)
    stack.callback(stop, process)
    return process


def line(process, prefix):
    if not select.select([process.stdout], [], [], 10)[0]:
        raise TimeoutError(f"{process.args} waiting for {prefix}")
    data = process.stdout.readline().strip()
    if not data.startswith(prefix + " "):
        raise RuntimeError(f"expected {prefix}, got {data!r}")
    return int(data.split()[1])


def finish(process, seconds):
    code = process.wait(timeout=seconds)
    output = process.stdout.read().strip()
    if code != 0:
        raise RuntimeError(f"{process.args} exited {code}: {output}")
    return output


def metrics(data):
    return {key: int(value) for key, value in (pair.split("=") for pair in data.split())}


def sample(pid):
    proc = Path("/proc") / str(pid)
    status = (proc / "status").read_text().splitlines()
    rss = next(int(row.split()[1]) for row in status if row.startswith("VmRSS:"))
    return rss, len(list((proc / "fd").iterdir()))


def run(waves, seconds):
    seen = set()
    totals = dict(snapshots=0, replies=0, score=0)
    with ExitStack() as lifetime:
        arena = launch(lifetime, "arena", "0")
        port = str(line(arena, "ready"))

        def join(stack, count, *duration):
            players = [launch(stack, "client", port, "bot", *duration) for _ in range(count)]
            for bot in players:
                handle = line(bot, "connected")
                if not handle or handle in seen:
                    raise RuntimeError(f"invalid or reused handle {handle}")
                seen.add(handle)
            return players

        # Half of the clients stay for the entire test. Fill the other
        # sixteen slots afresh each wave. One connection vanishes without BYE.
        steady = join(lifetime, 16)
        samples = []
        for wave in range(waves):
            with ExitStack() as group:
                dropped, *active = join(group, 16, str(seconds))
                dropped.kill()
                dropped.wait(timeout=5)
                for player in active:
                    result = metrics(finish(player, seconds + 10))
                    if not result["snapshots"] or not result["samples"]:
                        raise RuntimeError(f"incomplete session: {result}")
                    for key in totals:
                        totals[key] += result[key]
            if any(bot.poll() is not None for bot in steady):
                raise RuntimeError("long-lived client disconnected early")
            rss, files = sample(arena.pid)
            samples.append((rss, files))
            print(f"wave {wave + 1}/{waves}  rss_kib={rss}  fds={files}  joins={len(seen)}", flush=True)

        arena.terminate()
        server = metrics(finish(arena, 5))
        for bot in steady:
            if finish(bot, 15) != "disconnected 4":
                raise RuntimeError("steady client missed shutdown")
        if server["joins"] != len(seen) or server["timeouts"] != waves:
            raise RuntimeError(f"unexpected admission or timeout count: {server}")
        if len({files for _, files in samples}) != 1 or not totals["score"]:
            raise RuntimeError(f"descriptor count changed or nobody scored: {samples}, {totals}")
        print(json.dumps(dict(server=server, rotating_bots=totals, samples=samples), indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--waves", type=int, default=3)
    parser.add_argument("--seconds", type=int, default=12, help="duration of each wave")
    args = parser.parse_args()
    if not 1 <= args.waves <= 1000 or not 12 <= args.seconds <= 3600:
        parser.error("use 1..1000 waves and 12..3600 seconds per wave")
    run(args.waves, args.seconds)
