"""Run complete native matches, optionally through a lossy UDP relay."""

import argparse
from collections import Counter
from contextlib import ExitStack
from dataclasses import asdict, dataclass
import heapq
import json
import os
from pathlib import Path
from random import Random
import re
import select
import socket
from statistics import median
import struct
import subprocess
from tempfile import TemporaryDirectory
from time import monotonic

from integration import ACK, BUILD, BYE, HELLO, MESSAGE, UPDATE, Frame, program


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def fields(output):
    return {k: int(v) for k, v in re.findall(r"(\w+)=(-?\d+)", output)}


def cleanup(proc):
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)
    proc.stdout.close()
    if proc.stderr:
        proc.stderr.close()


TUNNEL = Path(__file__).resolve().parents[1] / "secure" / "run.sh"


def encrypted_ports(stack, game_port, count, client_cpus, workers):
    """Use a separate temporary identity directory outside the game's file grant."""
    keys = (
        Path(stack.enter_context(TemporaryDirectory(prefix="quic ", dir=BUILD.resolve()))) / "keys"
    )
    subprocess.run(
        [TUNNEL, "init", "--dir", keys, "--clients", str(count)],
        check=True,
        timeout=15,
        stdout=subprocess.DEVNULL,
    )
    processes = []

    def open_tunnel(*args):
        p = subprocess.Popen(
            [TUNNEL, *args], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        stack.callback(cleanup, p)
        if client_cpus:
            os.sched_setaffinity(p.pid, client_cpus)
        check(select.select([p.stdout], [], [], 15)[0], "tunnel setup timed out")
        line = p.stdout.readline().split()
        if len(line) != 2 or line[0] != "ready":
            if p.poll() is None:
                p.terminate()
            raise AssertionError(p.communicate(timeout=5)[1])
        processes.append(p)
        return line[1]

    # Divide credentials as well as ports. Sharing a token directory
    # would allow a player to occupy one connection on every gateway.
    grants = [keys / f"worker-{i}" for i in range(workers)]
    for directory in grants:
        directory.mkdir(mode=0o700)
    for i in range(1, count + 1):
        token = keys / "clients" / f"{i}.token"
        token.rename(grants[(i - 1) % workers] / token.name)
    gateways = [
        open_tunnel(
            "gateway",
            "--port",
            "0",
            "--game-port",
            game_port,
            "--cert",
            keys / "server.pem",
            "--key",
            keys / "server.key",
            "--clients",
            folder,
        )
        for folder in grants
    ]
    ports = []
    for i in range(1, count + 1):
        ports.append(
            open_tunnel(
                "client",
                "--host",
                "127.0.0.1",
                "--port",
                gateways[(i - 1) % workers],
                "--ca",
                keys / "ca.pem",
                "--token",
                grants[(i - 1) % workers] / f"{i}.token",
                "--local-port",
                "0",
            )
        )
    return ports, processes


def stop_tunnels(processes, workers):
    if not processes:
        return None
    gateways, clients = processes[:workers], processes[workers:]
    for p in clients:
        p.terminate()
    for p in clients:
        err = p.communicate(timeout=10)[1]
        check(p.returncode == 0, err)
    totals = Counter()
    for gateway in gateways:
        gateway.terminate()
        output = gateway.communicate(timeout=10)[1]
        check(gateway.returncode == 0, output)
        stats = {k: int(v) for k, v in re.findall(r"'(\w+)': (\d+)", output)}
        check(stats.get("received", 0) > 0 and stats.get("sent", 0) > 0, output)
        totals.update(stats)
    return dict(totals, workers=workers)


def start(stack, name, *args):
    proc = subprocess.Popen(program(name, *args), stdout=subprocess.PIPE, text=True)
    stack.callback(cleanup, proc)
    return proc


def finish(proc, deadline):
    output = proc.communicate(timeout=max(1, deadline - monotonic()))[0]
    check(proc.returncode == 0, f"{proc.args} exited {proc.returncode}\n{output}")
    return fields(output)


@dataclass(frozen=True)
class Link:
    """Extra local delay on each leg. Only game data and ACKs are eligible for loss."""

    rtt_ms: int
    jitter_ms: int
    loss_percent: float
    players: int

    def delay(self, rng, stats, kind, incoming):
        direction = "down" if incoming else "up"
        if kind in (UPDATE, MESSAGE, ACK):
            stats[direction] += 1
            if rng.random() * 100 < self.loss_percent:
                stats[direction + "_lost"] += 1
                return None
        return (self.rtt_ms / 2 + rng.uniform(-self.jitter_ms, self.jitter_ms)) / 1000


class Impairment:
    """One relay endpoint survives a change of the client's source port."""

    def __init__(self, stack, port, outage=False, link=None, player=0):
        self.outage = outage
        self.link = link
        self.rng = Random(player)
        self.start = None
        self.game = ("127.0.0.1", int(port))
        self.udp = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
        self.udp.bind(("127.0.0.1", 0))
        self.client = None
        self.queue = []
        self.stats = Counter()

    def route(self, data, source, now):
        f = Frame.decode(data)
        incoming = source == self.game
        if not incoming and f.kind == HELLO:
            self.client = source
        if not incoming and source != self.client:
            return
        dest = self.client if incoming else self.game
        if self.link:
            delay = self.link.delay(self.rng, self.stats, f.kind, incoming)
            if delay is not None:
                heapq.heappush(self.queue, (now + delay, data, dest))
            return
        if self.outage:
            if self.start is None and incoming and f.kind == MESSAGE and f.body.startswith(b"GR"):
                self.start = now
            if self.start is not None and 1 <= now - self.start < 6:
                self.stats["outage_drops"] += 1
                return
        delay = 0.015
        # Drop the old disconnect so a reconnect with the same endpoint
        # has to replace a live player. Keep credentials and seats private.
        if f.kind == BYE and not incoming:
            self.stats["disconnects_lost"] += 1
            return
        if f.kind == MESSAGE:
            for tag, direction, key in (
                (b"GC", True, "checkpoint_lost"),
                (b"GT", True, "batch_lost"),
                (b"GC", False, "order_lost"),
            ):
                if incoming == direction and f.body.startswith(tag) and not self.stats[key]:
                    self.stats[key] += 1
                    return
        if f.kind == ACK and not incoming and not self.stats["ack_lost"]:
            self.stats["ack_lost"] += 1
            return
        if f.kind == UPDATE:
            # Drop consecutive inputs, reorder others, duplicate snapshots.
            if incoming and f.sequence % 13 == 3:
                self.stats["snapshots_lost"] += 1
                return
            if not incoming and f.sequence % 23 in (7, 8):
                self.stats["inputs_lost"] += 1
                return
            delay += (f.sequence % 7) * 0.0007
            if f.sequence % 17 == 11:
                self.stats["delayed"] += 1
                delay += 0.085
            if incoming and f.sequence % 19 == 9:
                self.stats["duplicates"] += 1
                heapq.heappush(self.queue, (now + delay + 0.001, data, dest))
        heapq.heappush(self.queue, (now + delay, data, dest))


def serve_links(relays, clients, deadline):
    """Drain each player's own delayed datagrams, then wait for the nearest deadline."""
    sockets = {relay.udp: relay for relay in relays}
    watching = clients[: len(relays)]
    while any(proc.poll() is None for proc in watching):
        now = monotonic()
        check(now < deadline, "client deadline exceeded")
        wake = now + 0.02
        for relay in relays:
            while relay.queue and relay.queue[0][0] <= now:
                _, data, dest = heapq.heappop(relay.queue)
                relay.udp.sendto(data, dest)
            if relay.queue:
                wake = min(wake, relay.queue[0][0])
        for udp in select.select(list(sockets), [], [], max(0, wake - monotonic()))[0]:
            sockets[udp].route(*udp.recvfrom(65535), monotonic())


def inspect_turns(data):
    """Recover the checksum chain and per-seat command counts from a verified replay."""
    size, initial, count, length = struct.unpack_from("<IIII", data, 16)
    check(length == len(data), "wrong recording length")
    at = 36 + size
    hashes = {0: initial}
    applied = Counter()
    for i in range(1, count + 1):
        (n,) = struct.unpack_from("<H", data, at)
        at += 2
        tag, version, seats, number, before, after = struct.unpack_from("<2sBBQII", data, at)
        check((tag, version, number, before) == (b"GT", 1, i, hashes[i - 1]), "broken turn chain")
        hashes[i] = after
        # A nonempty command has a 32-bit sequence and the stated number of payload bytes.
        cursor, end = at + 20, at + n - 4
        for seat in range(seats):
            check(cursor < end, "missing seat in turn")
            length = data[cursor]
            cursor += 1
            if length:
                cursor += 4 + length
                applied[seat] += 1
        check(cursor == end, "wrong command length")
        at += n
    check(at == len(data), "trailing replay bytes")
    return hashes, applied


def verify_rts_clients(server, clients, hashes, applied):
    check(sum(applied.values()) == server["orders"], "applied order count differs from replay")
    for client in clients:
        # Clients can stop at different turns and still agree with the server.
        check(hashes[client["at"]] == client["digest"], "RTS client diverged")
        count = applied[client["seat"]]
        check(0 < count <= client["orders"], f"seat {client['seat']} applied {count} orders")
        client["applied_orders"] = count
    check(set(applied) == {c["seat"] for c in clients}, "orders from an unoccupied seat")


def verify_files(name, file, server, clients, negative):
    cmd = ["--output-limit", str(16 * 1024**2), "--allow-files", str(file.parent), "--", "replay"]
    result = subprocess.run(
        program(name, *cmd, str(file)),
        text=True,
        capture_output=True,
        timeout=max(90, server["turns"] // 10),
        check=True,
    )
    playback = fields(result.stdout)
    keys = (
        ("turns", "digest", "units")
        if name == "rts"
        else ("turns", "digest", "shots", "hits", "kills")
    )
    for key in keys:
        check(playback[key] == server[key], f"{key} diverged during replay")
    data = file.read_bytes()
    hashes, applied = inspect_turns(data)
    check(hashes[server["turns"]] == server["digest"], "recording end differs from server")
    if name == "rts":
        verify_rts_clients(server, clients, hashes, applied)
    if negative:
        damaged = file.with_name("damaged.gsr")
        changed = bytearray(data)
        changed[len(data) // 2] ^= 0x40
        for contents in (data[:-1], changed):
            damaged.write_bytes(contents)
            bad = subprocess.run(program(name, *cmd, str(damaged)), timeout=10, capture_output=True)
            check(bad.returncode == 1, "damaged recording did not fail cleanly")
        other = "rts" if name == "fps" else "fps"
        wrong = subprocess.run(program(other, *cmd, str(file)), timeout=10, capture_output=True)
        check(wrong.returncode == 1, "wrong game accepted replay")
        denied = subprocess.run(
            program(name, "--", "replay", str(file)), timeout=10, capture_output=True
        )
        check(denied.returncode == 1, "replay read without file access")
    return len(data)


def validate(name, server, clients, recover, network, outage):
    seats = {p["seat"] for p in clients}
    check(len(seats) == len(clients), "clients shared a seat")
    check(server["joins"] == len(clients) + int(recover or outage), "unexpected number of joins")
    check(server["window"] > 0 and server["send_errors"] == 0, server)
    for i, p in enumerate(clients):
        reconnect = int(i == 0 and (recover or outage))
        repair = int(i == 0 and recover)
        check(p["reconnects"] == reconnect, p)
        if name == "rts":
            check(p["checkpoints"] >= 1 + reconnect + repair and p["desyncs"] == repair, p)
            check(p["orders"] > 0 and p["turns"] > 0, p)
        else:
            check(p["deltas"] > 0 and p["full"] > 0 and p["confirmed"] > 0, p)
            check(p["aimed"] > 0 and p["repairs"] >= repair and (outage or p["resets"] == 0), p)
    if name == "fps":
        check(0 < server["hits"] <= server["shots"] and server["kills"] > 0, server)
        check(0 < server["max_rewind"] <= 12 and server["invalid"] == 0, server)
        check(server["bytes"] < server["raw_bytes"], server)
    else:
        check(server["moves"] > 0 and server["orders"] > 0, server)
    if network is not None:
        if outage:
            check(network["outage_drops"] > 0, network)
        check(network["ack_lost"] and (not recover or network["disconnects_lost"]), network)
        if name == "rts":
            check(
                network["checkpoint_lost"] and network["batch_lost"] and network["order_lost"],
                network,
            )
            check(server["retries"] > 0, server)
        else:
            check(network["inputs_lost"] >= 2 and network["snapshots_lost"] > 0, network)
            check(network["delayed"] > 0 and network["duplicates"] > 0, network)


def short_journal(name, folder):
    """A full journal must not terminate the match or overwrite another recording."""
    with ExitStack() as stack:
        path = Path(folder) / "short.gsr"
        game_args = ["--allow-files", folder, "--", "serve", "0"]
        if name == "rts":
            game_args.append("16")
        game_args.extend((str(path), "1"))
        proc = start(stack, name, *game_args)
        check(select.select([proc.stdout], [], [], 10)[0], "no server ready message")
        ready, port = proc.stdout.readline().split()
        check(ready == "ready", "short journal startup")
        bot = start(stack, name, "--", "join", port, "2")
        finish(bot, monotonic() + 10)
        check(proc.poll() is None, "full journal ended match")
        proc.terminate()
        result = fields(proc.communicate(timeout=10)[0])
        check(proc.returncode == 1 and 0 < result["recorded_turns"] < result["turns"], result)
        check(path.stat().st_size <= 1024, "journal exceeded cap")
        data = path.read_bytes()
        hashes, _ = inspect_turns(data)
        replay = subprocess.run(
            program(name, "--allow-files", folder, "--", "replay", str(path)),
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        end = fields(replay.stdout)
        check(
            end["turns"] == result["recorded_turns"] and end["digest"] == hashes[end["turns"]], end
        )
        exists = subprocess.run(program(name, *game_args), capture_output=True, timeout=5)
        check(
            exists.returncode == 1 and data == path.read_bytes(), "existing recording was changed"
        )


def invalid_fps_options():
    for flags in (
        ("--buffer-ticks",),
        ("--buffer-ticks", "-1"),
        ("--buffer-ticks", "8"),
        ("--buffer-ticks", "1", "--buffer-ticks", "2"),
        ("--snapshot-hz", "61", "--buffer-ticks", "2"),
        ("--snapshot-hz", "20", "--snapshot-hz", "60"),
    ):
        result = subprocess.run(
            program("fps", "--", "serve", *flags), capture_output=True, timeout=5
        )
        check(result.returncode == 2, f"invalid FPS options accepted: {flags}")


def usage(proc):
    """Linux high-water RSS and process CPU time just before shutdown."""
    folder = Path("/proc") / str(proc.pid)
    try:
        # Everything after the closing parenthesis starts at /proc field 3.
        status = (folder / "status").read_text()
        peak = re.search(r"^VmHWM:\s+(\d+)", status, re.M)
        fields = (folder / "stat").read_text().rsplit(")", 1)[1].split()
        cpu = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
        return {"peak_kib": int(peak[1]) if peak else None, "cpu_seconds": round(cpu, 4)}
    except (OSError, ValueError, IndexError):
        return None


def match(name, args):
    with ExitStack() as stack:
        folder = stack.enter_context(TemporaryDirectory(prefix="match ", dir=BUILD.resolve()))
        file = Path(folder) / "match.gsr"
        units = [str(args.units)] if name == "rts" else []
        mode = "serve-public" if name == "fps" and args.shared_world else "serve"
        options = []
        if name == "fps":
            options.extend(("--snapshot-hz", str(args.snapshot_hz)))
            if args.buffer_ticks is not None:
                options.extend(("--buffer-ticks", str(args.buffer_ticks)))
        proc = start(
            stack,
            name,
            "--allow-files",
            folder,
            "--",
            mode,
            *options,
            "0",
            *units,
            str(file),
        )
        check(select.select([proc.stdout], [], [], 10)[0], "no server ready message")
        ready = proc.stdout.readline().split()
        check(len(ready) == 2 and ready[0] == "ready", f"server startup failed {ready}")
        port = ready[1]
        client_cpus = None
        if args.isolate:
            cpus = sorted(os.sched_getaffinity(0))
            check(len(cpus) >= 2, "--isolate requires at least two allowed CPUs")
            os.sched_setaffinity(proc.pid, {cpus[-1]})
            client_cpus = cpus[:-1]
        ports, tunnels = ([port] * args.players, [])
        if args.secure:
            ports, tunnels = encrypted_ports(stack, port, args.players, client_cpus, args.gateways)
        relays = [
            Impairment(stack, ports[i], args.outage, args.link, i)
            for i in range(args.link.players if args.link else int(args.impaired))
        ]
        bots = []
        for i in range(args.players):
            target = str(relays[i].udp.getsockname()[1]) if i < len(relays) else ports[i]
            flags = ["recover"] if i == 0 and args.recover else []
            bots.append(start(stack, name, "--", "join", target, str(args.seconds), *flags))
            if args.isolate:
                os.sched_setaffinity(bots[-1].pid, cpus[:-1])
        deadline = monotonic() + args.seconds + 10
        if relays:
            if client_cpus:
                os.sched_setaffinity(0, client_cpus)
            try:
                serve_links(relays, bots, deadline)
            finally:
                if client_cpus:
                    os.sched_setaffinity(0, cpus)
        clients = [finish(bot, deadline) for bot in bots]
        resources = {"server": usage(proc)}
        if tunnels:
            resources["gateways"] = [usage(p) for p in tunnels[: args.gateways]]
        proc.terminate()
        server = finish(proc, monotonic() + 10)
        gateway = stop_tunnels(tunnels, args.gateways)
        network = relays[0].stats if args.impaired else None
        if args.link:
            for relay in relays:
                check(relay.stats["up"] > 0 and relay.stats["down"] > 0, relay.stats)
        validate(name, server, clients, args.recover, network, args.outage)
        if name == "fps":
            check(server["snapshot_hz"] == args.snapshot_hz, server)
            target = 2 if args.buffer_ticks is None else args.buffer_ticks
            check(server["buffer_ticks"] == target and server["trimmed"] >= 0, server)
            if target == 7:
                check(server["trimmed"] == 0, server)
            check(all(p["snapshot_hz"] == args.snapshot_hz for p in clients), clients)
            updates = server["full"] + server["deltas"]
            if args.shared_world:
                check(server["hidden"] == 0 and 0 < server["encoded"] <= updates, server)
            else:
                check(server["encoded"] >= updates, server)
            check(
                all(p["covered"] > 0 and p["p95_feedback_us"] > 0 for p in clients),
                clients,
            )
        if gateway is not None:
            check(gateway.get("admitted") == args.players, gateway)
        size = verify_files(name, file, server, clients, args.check_invalid)
        if args.check_invalid:
            short_journal(name, folder)
            if name == "fps":
                invalid_fps_options()
        if args.record:
            with args.record.open("xb") as dest:
                dest.write(file.read_bytes())
        result = dict(
            game=name,
            seconds=args.seconds,
            players=args.players,
            separate_server_cpu=args.isolate,
            shared_world=name == "rts" or args.shared_world,
            server=server,
            resources=resources,
            clients=clients,
            relay=network,
            gateway=gateway,
            verified_replay_bytes=size,
        )
        if args.link:
            result["link"] = dict(**asdict(args.link), traffic=[r.stats for r in relays])
        return result


def feedback_group(clients, label):
    p95 = median(c["p95_feedback_us"] for c in clients) / 1000
    metric = (
        f"{label} p95" if len(clients) == 1 else f"median p95 for {len(clients)} {label} clients"
    )
    return f"{p95:.1f} ms {metric}"


def summary(result):
    """Render the counters already collected by the runner after replay verification."""
    server, clients = result["server"], result["clients"]
    fps = result["game"] == "fps"
    hz = 60 if fps else 20
    workers = (result["gateway"] or {}).get("workers", 0)
    path = "direct UDP"
    if workers:
        path = f"{workers} QUIC gateway" + ("s" if workers != 1 else "")
    lines = [
        f"{result['game'].upper()}   {len(clients)} players   {result['seconds']} s   "
        f"{hz} Hz   {path}",
        f"Simulation   {server['turns']:,} steps   "
        f"{server['p99_step_us'] / 1000:.2f} ms p99   {1000 / hz:.2f} ms budget",
        f"Deadlines    {server['max_step_us'] / 1000:.2f} ms worst step   "
        f"{server['over_budget']:,} over budget   clock skips {server['skipped']:,}",
    ]
    link = result.get("link")
    affected = link["players"] if link else int(result["relay"] is not None)
    if link:
        stats = Counter()
        for player in link["traffic"]:
            stats.update(player)
        lost = stats["up_lost"] + stats["down_lost"]
        total = stats["up"] + stats["down"]
        lines += [
            f"Test link    {affected} of {len(clients)} clients   {link['rtt_ms']} ms added RTT   "
            f"±{link['jitter_ms']} ms per leg   {lost:,}/{total:,} data and ACK packets dropped",
        ]
    if fps:
        groups = []
        if affected < len(clients):
            groups.append(feedback_group(clients[affected:], "regular"))
        if affected:
            groups.append(feedback_group(clients[:affected], "simulated" if link else "impaired"))
        saving = 100 * (1 - server["bytes"] / server["raw_bytes"])
        lines += [
            "Feedback     " + "   ".join(groups),
            f"Input queue  {server['buffer_ticks']}-tick target   excess moves retired {server['trimmed']:,}",
            f"Snapshots    {server['snapshot_hz']} Hz target   {saving:.1f}% smaller than full state",
            f"Combat       {server['shots']:,} shots   {server['hits']:,} hits   "
            f"{server['kills']:,} eliminations",
        ]
    else:
        lines += [
            f"World        {server['units']:,} units   {server['moves']:,} moves",
            f"Orders       {server['orders']:,} applied   {server['late']:,} late   "
            f"{server['deferred']:,} deferred   {server['rejected']:,} rejected",
        ]
    lines += [
        f"Recovery     reconnects {sum(c['reconnects'] for c in clients)}   "
        f"repairs {sum(c['repairs' if fps else 'desyncs'] for c in clients)}",
        f"Replay       verified   {result['verified_replay_bytes']:,} bytes   "
        f"final checksum {server['digest']}",
    ]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("game", choices=["rts", "fps", "both"], nargs="?", default="both")
    parser.add_argument("--players", type=int, default=2)
    parser.add_argument("--units", type=int, default=2048, help="RTS units (16 to 8192)")
    parser.add_argument("--seconds", type=int, default=5)
    parser.add_argument(
        "--snapshot-hz",
        type=int,
        default=20,
        help="FPS snapshots per second (20 to 60)",
    )
    parser.add_argument(
        "--buffer-ticks", type=int, help="FPS target input backlog (0..7, default 2)"
    )
    parser.add_argument(
        "--impaired",
        action="store_true",
        help="delay, drop and reorder packets for one seat",
    )
    link = parser.add_argument_group("custom links (instead of --impaired or --outage)")
    link.add_argument("--rtt-ms", type=int, help="added round-trip time in ms (0 to 400)")
    link.add_argument("--jitter-ms", type=int, help="vary each leg by up to ±N ms")
    link.add_argument("--loss-percent", type=float, help="data and ACK loss (0 to 20)")
    link.add_argument(
        "--link-players", type=int, help="apply the link to the first N players (default 1)"
    )
    parser.add_argument(
        "--no-recovery",
        dest="recover",
        action="store_false",
        help="skip the deliberate recovery test",
    )
    parser.add_argument(
        "--isolate",
        action="store_true",
        help="pin the server and bots to disjoint CPU sets",
    )
    parser.add_argument(
        "--secure",
        action="store_true",
        help="run each client over a separate QUIC connection",
    )
    parser.add_argument(
        "--shared-world",
        action="store_true",
        help="FPS only, opt into sending every actor to every viewer",
    )
    parser.add_argument(
        "--gateways",
        type=int,
        default=1,
        help="split encrypted players over separate gateway processes",
    )
    parser.add_argument(
        "--outage",
        action="store_true",
        help="replace deliberate recovery with five seconds of total link loss",
    )
    parser.add_argument("--check-invalid", action="store_true", help="both binaries required")
    parser.add_argument("--record", type=Path, help="keep a verified recording in a new file")
    parser.add_argument(
        "--summary", action="store_true", help="print a short report in place of JSON"
    )
    args = parser.parse_args()
    limit = 16 if args.game == "fps" else 8
    if not (2 <= args.players <= limit and 16 <= args.units <= 8192 and 5 <= args.seconds <= 900):
        parser.error(f"use 2..{limit} players, 16..8192 units and 5..900 seconds")
    if not 20 <= args.snapshot_hz <= 60 or (args.game == "rts" and args.snapshot_hz != 20):
        parser.error("--snapshot-hz selects 20..60 Hz for FPS matches")
    if args.buffer_ticks is not None and (args.game == "rts" or not 0 <= args.buffer_ticks <= 7):
        parser.error("--buffer-ticks selects a 0..7 tick backlog for FPS matches")
    if not 1 <= args.gateways <= args.players or (args.gateways != 1 and not args.secure):
        parser.error("use --secure and 1..players gateways")
    if args.shared_world and args.game == "rts":
        parser.error("RTS already shares the complete world")
    if args.outage:
        if args.seconds < 10:
            parser.error("--outage requires at least 10 seconds")
        args.impaired = True
        args.recover = False
    args.link = None
    if any(
        v is not None for v in (args.rtt_ms, args.jitter_ms, args.loss_percent, args.link_players)
    ):
        if args.impaired:
            parser.error("use custom links separately from --impaired and --outage")
        rtt = args.rtt_ms or 0
        jitter = args.jitter_ms or 0
        loss = args.loss_percent or 0
        count = args.link_players if args.link_players is not None else 1
        if not 0 <= rtt <= 400 or not 0 <= 2 * jitter <= rtt:
            parser.error("use --rtt-ms 0..400 and --jitter-ms 0..half the RTT")
        if not 0 <= loss <= 20 or not 1 <= count <= args.players:
            parser.error("use --loss-percent 0..20 and --link-players 1..players")
        args.link = Link(rtt, jitter, loss, count)
    if args.record and (args.game == "both" or args.record.exists()):
        parser.error("--record requires a single game and a new filename")
    if args.record and not args.record.parent.is_dir():
        parser.error("--record needs an existing output directory")
    for name in ("rts", "fps") if args.game == "both" else (args.game,):
        result = match(name, args)
        print(
            summary(result) if args.summary else json.dumps(result, sort_keys=True),
            flush=True,
        )


if __name__ == "__main__":
    main()
