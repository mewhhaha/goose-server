// Command-line and local recording helpers shared by the two example games.
namespace matchio;

import std;
import os;
import server.session;
import server.replay;
import server.metrics;

const DEFAULT_KIB: i64 = 16384;
const MAX_KIB: i64 = 131072;

fn number(text: const u8[:], lo: i64, hi: i64) -> i64 {
    let n, ok = parse_int(text);
    if !ok || n < lo || n > hi {
        print("expected number in range ", lo, "..", hi);
        exit(2);
    }
    return n;
}

fn endpoint(text: const u8[:], local: bool) -> udp::Address {
    let a, ok = udp::parse(text);
    if !ok || (!local && (a.port == 0 || udp::unspecified(a))) {
        write_stderr("Use a port, IPv4:port or [IPv6]:port\n");
        exit(2);
    }
    return a;
}

// The demo writes a valid initial checkpoint, records in bounded RAM, and
// saves atomically after closing the socket. Never block the simulation on
// file I/O. Use a unique file within an explicitly allowed directory.
fn reserve(path: const u8[:], j: const replay::Journal&) -> bool {
    if path.len == 0 { return true; }
    if file_exists(path) || !write_file_atomic(path, replay::bytes(j)) {
        write_stderr("Use a new replay filename in a directory granted with --allow-files.\n");
        return false;
    }
    return true;
}

fn finish(path: const u8[:], j: const replay::Journal&, turn: i64) -> bool {
    if path.len == 0 { return true; }
    if !write_file_atomic(path, replay::bytes(j)) {
        write_stderr("Could not save final replay\n");
        return false;
    }
    print("recorded_turns=", j.cursor.turn, " recording_bytes=", j.len);
    if j.cursor.turn != turn {
        write_stderr("Replay reached its size limit. Saved a verified prefix.\n");
        return false;
    }
    return true;
}

// The demo only reads locally generated files from a trusted directory.
fn load(path: const u8[:], data: u8[>..]&) -> bool {
    return read_file(path, data) && data.len <= MAX_KIB * 1024;
}

fn listen(
    s: server::Server&,
    where: udp::Address,
    players: i64,
    hz: i64,
    preserve_ticks: bool = false
) -> bool {
    let policy = channel::Policy { ping_us: 250000, timeout_us: 3000000, .. };
    let code = s.listen(
        where,
        server::Config {
            max_players: players,
            tick_hz: hz,
            preserve_ticks: preserve_ticks,
            watch_signals: true,
            allow_replacement: true,
            policy: policy,
            ..
        }
    );
    if code < 0 {
        print("listen failed ", code);
        return false;
    }
    return true;
}

fn connect(c: client::Client&, where: udp::Address, version: const u8[:]) -> bool {
    // Give an abandoned three-second challenge at a reused tunnel port
    // time to expire, then allow another handshake retry.
    let policy = channel::Policy { ping_us: 250000, timeout_us: 4000000, .. };
    let code = c.connect(where, version, policy);
    if code < 0 {
        print("connect failed ", code);
        return false;
    }
    return true;
}

fn report(game: const server::Server&, costs: const metrics::Series&) {
    var scratch: i64[8192] = [0; 8192];
    let stats = metrics::summary(costs, scratch[..]);
    let io = game.stats();
    print(
        "window=",
        stats.size,
        " p50_step_us=",
        stats.p50,
        " p95_step_us=",
        stats.p95,
        " p99_step_us=",
        stats.p99,
        " max_step_us=",
        costs.maximum,
        " over_budget=",
        costs.over,
        " skipped=",
        game.timer.skipped,
        " late_us=",
        game.timer.max_late_us,
        " catch_up_steps=",
        game.timer.catch_up_steps,
        " peak_backlog=",
        game.timer.max_behind,
        " dropped_updates=",
        io.dropped_updates,
        " bytes_in=",
        io.bytes_in,
        " bytes_out=",
        io.bytes_out,
        " limited=",
        io.limited,
        " send_errors=",
        io.send_errors,
        " retries=",
        io.retries
    );
}
