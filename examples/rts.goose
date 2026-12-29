// A scheduled lockstep server, a verifying client and a replay reader.
// Every client simulates the same orders. State is transferred only on
// admission, reconnect or detected divergence.
import os;
import binary;
import std;
import server.catchup;
import match_io;
import strategy;

let VERSION: const u8[:] = "squads-v1";

struct Peer {
    link: catchup::Link = catchup::Link {},
    checkpoint: u8[24656] = [0; 24656],
    next_repair: i64 = 0,
    repair: bool = true,
    marker: bool = false,
}

fn serve(where: udp::Address, units: i64, path: const u8[:], kib: i64) -> i32 {
    var world = strategy::World {};
    var map = strategy::Map {};
    if !strategy::init(world, map, units) { return 2; }
    const assert strategy::MAX_STATE == 24656, "match checkpoint capacity";
    var canonical: u8[strategy::MAX_STATE] = [0; strategy::MAX_STATE];
    let size = strategy::save(world, canonical[..]);
    var storage: u8[>..] = [];
    var recording = path.len > 0;
    storage.resize(if recording { kib * 1024 } else { size + replay::HEADER }, 0);
    var journal, ok = replay::begin(
        storage[..],
        strategy::GAME,
        strategy::PLAYERS,
        0,
        canonical[..size]
    );
    if !ok {
        write_stderr("Recording needs room for the initial checkpoint.\n");
        return 2;
    }
    var game = server::Server {};
    if !matchio::listen(game, where, strategy::PLAYERS, strategy::HZ) { return 1; }
    defer {
        game.close();
    }
    if !matchio::reserve(path, journal) { return 1; }
    var coordinator = lockstep::Coordinator {};
    assert(lockstep::start(coordinator, strategy::PLAYERS));
    var recent: catchup::Record[256] = [catchup::Record {}; 256];
    var log = catchup::recent(recent[..], journal.start);
    var seats: session::Seat[strategy::PLAYERS] = [session::Seat {}; strategy::PLAYERS];
    var peers: Peer[strategy::PLAYERS] = [Peer {}; strategy::PLAYERS];
    var account: u64 = 0;
    var status: i32 = 0;
    var paths: i64 = 0;
    var missing: i64 = 0;
    var transfers: i64 = 0;
    var arrivals: i64 = 0;
    var orders: i64 = 0;
    var late: i64 = 0;
    var deferred: i64 = 0;
    var rejected: i64 = 0;
    var timings: i64[8192] = [0; 8192];
    var costs = metrics::track(timings[..]);
    print("ready ", game.port());
    flush_stdout();
    loop {
        match game.next() {
            Request r => {
                var i: i64 = -1;
                if r.ticket == VERSION {
                    account++;
                    i = session::join(game, seats[..], account);
                    if i >= 0 {
                        let _ = lockstep::discard(coordinator, i);
                    }
                } else {
                    i = session::resume(game, seats[..], r.ticket);
                }
                if i >= 0 {
                    peers[i] = Peer {};
                    arrivals++;
                }
            },
            Message m => {
                let i = session::find(seats[..], m.player);
                if i < 0 { continue; }
                if m.data == "sync" {
                    peers[i].repair = true;
                    continue;
                }
                var cmd = lockstep::Command {};
                if !lockstep::decode_command(m.data, cmd) || !strategy::valid(map, cmd.data[..]) {
                    continue;
                }
                if cmd.number <= coordinator.turn { late++; }
                // Only goal changes tolerate this short delay. Committed
                // turns and existing orders always remain unchanged.
                let assigned = lockstep::schedule(
                    coordinator,
                    i,
                    cmd.number,
                    cmd.sequence,
                    cmd.data[..],
                    8
                );
                if assigned == 0 { rejected++; }
                else if assigned != cmd.number { deferred++; }
            },
            Tick _t => {
                if game.count == 0 && !session::occupied(seats[..], server::now_us()) { continue; }
                let start = clock_ns();
                let absent = lockstep::missing(coordinator);
                missing += absent;
                orders += strategy::PLAYERS - absent;
                var t = lockstep::Turn {};
                assert(lockstep::advance(coordinator, t, log.cursor.checksum));
                let moved = strategy::step(world, map, t);
                if moved < 0 {
                    status = 1;
                    break;
                }
                paths += moved;
                assert(strategy::save(world, canonical[..]) == size);
                t.after = lockstep::checksum(canonical[..size]);
                if recording && !replay::append(journal, t) {
                    // Preserve the playable prefix and keep the match alive.
                    recording = false;
                }
                assert(catchup::append(log, t));
                for &peer, i in peers {
                    let player = seats[i].player;
                    if player == 0 { continue; }
                    // Limit repairs to one per second. Finish any earlier
                    // checkpoint first to avoid interleaving fragments.
                    if peer.repair &&
                        t.number >= peer.next_repair &&
                        (peer.link.stream.id == 0 || transfer::done(peer.link.stream)) {
                        peer.checkpoint[..size].copy_from(canonical[..size]);
                        assert(catchup::start(peer.link, log, peer.checkpoint[..size]));
                        peer.repair = false;
                        peer.marker = false;
                        peer.next_repair = t.number + strategy::HZ;
                        transfers++;
                    }
                    let progress = catchup::pump(
                        peer.link,
                        log,
                        peer.checkpoint[..size],
                        game,
                        player
                    );
                    // Keep the client from issuing stale orders while it
                    // simulates the backlog accumulated during admission.
                    if progress == catchup::Status.Current && !peer.marker {
                        peer.marker = game.reliable(player, "live");
                    }
                    if progress == catchup::Status.Rebase { peer.repair = true; }
                }
                assert(metrics::record(costs, (clock_ns() - start) / 1000, 1000000 / strategy::HZ));
            },
            Left l => {
                let _ = session::leave(seats[..], l.player);
            },
            Stopped => {
                break;
            },
            Error _e => {
                status = 1;
                break;
            },
            _ => {},
        }
    }
    game.close();
    if !matchio::finish(path, journal, world.turn) { status = 1; }
    matchio::report(game, costs);
    print(
        "turns=",
        world.turn,
        " digest=",
        log.cursor.checksum,
        " units=",
        units,
        " moves=",
        paths,
        " orders=",
        orders,
        " noops=",
        missing,
        " late=",
        late,
        " deferred=",
        deferred,
        " rejected=",
        rejected,
        " checkpoints=",
        transfers,
        " joins=",
        arrivals
    );
    return status;
}

// Validate the whole command stream and re-run every deterministic step.
// Nested state like the grid cache is rebuilt from the checkpoint.
fn playback(path: const u8[:]) -> i32 {
    var bytes: u8[>..] = [];
    if !matchio::load(path, bytes) { return 1; }
    var r, ok = replay::open(bytes[..], strategy::GAME);
    if !ok || r.start.players != strategy::PLAYERS { return 1; }
    var w = strategy::World {};
    var map = strategy::Map {};
    if !strategy::load(w, map, r.checkpoint) || w.turn != r.start.turn { return 1; }
    var cursor = r.start;
    var t = lockstep::Turn {};
    var out: u8[strategy::MAX_STATE] = [0; strategy::MAX_STATE];
    while replay::next(r, t) {
        if !lockstep::expected(cursor, t) || strategy::step(w, map, t) < 0 { return 1; }
        let size = strategy::save(w, out[..]);
        if !lockstep::verify(cursor, t, lockstep::checksum(out[..size])) { return 1; }
    }
    if cursor.turn != r.end.turn || cursor.checksum != r.end.checksum { return 1; }
    print("turns=", cursor.turn, " digest=", cursor.checksum, " units=", w.count);
    return 0;
}

// A headless player. Use the same path for UI commands. Allow enough
// turns for an order to cross the network and tolerate timing variation.
fn issue(c: client::Client&, map: const strategy::Map&, seat: i64, turn: i64, seq: u32) -> bool {
    let net = c.quality().latency;
    let us = 1000000 / strategy::HZ;
    let lead = clamp(2 + (net.rtt_us + 2 * net.jitter_us + us - 1) / us, 3, 12);
    var order: u8[3] = [0; 3];
    order[0] = (seq % 2) as u8;
    strategy::put16(order[..], 1, strategy::goal(map, seat * 173 + turn * 137 + 113));
    var packet: u8[lockstep::MAX_COMMAND_BYTES] = [0; lockstep::MAX_COMMAND_BYTES];
    let n = lockstep::encode_command(packet[..], turn + lead, seq, order[..]);
    return n > 0 && c.reliable(packet[..n]);
}

fn join(where: udp::Address, seconds: i64, recover: bool) -> i32 {
    var c = client::Client {};
    if !matchio::connect(c, where, VERSION) { return 1; }
    defer {
        c.close();
    }
    var key = session::Credential {};
    var seat: i64 = -1;
    var world = strategy::World {};
    var map = strategy::Map {};
    var cursor = lockstep::Cursor {};
    var rx = transfer::Stream {};
    var buffer: u8[strategy::MAX_STATE] = [0; strategy::MAX_STATE];
    var waiting = true;
    var repair = false;
    var rejoin = false;
    var dropped = false;
    var ready = false;
    var live = false;
    var verified: i64 = 0;
    var orders: u32 = 0;
    var checkpoints: i64 = 0;
    var desyncs: i64 = 0;
    var reconnects: i64 = 0;
    let end = clock_ns() + seconds * 1000000000;
    while clock_ns() < end {
        if recover &&
            !dropped &&
            verified >= 32 &&
            checkpoints >= 2 &&
            !waiting {
            dropped = true;
            rejoin = true;
        }
        if rejoin {
            if reconnects >= 3 { return 1; }
            c.close();
            if session::reconnect(c, where, key) < 0 { return 1; }
            reconnects++;
            rejoin = false;
            rx = transfer::Stream {};
            waiting = true;
            repair = false;
            ready = false;
            live = false;
        }
        if repair && c.reliable("sync") { repair = false; }
        match c.wait(5000) {
            Message m => {
                if !ready {
                    if !session::remember(key, m.data) { return 1; }
                    let id = session::index(key);
                    if id < 0 || id >= strategy::PLAYERS || (seat >= 0 && seat != id) { return 1; }
                    seat = id;
                    ready = true;
                    print("connected ", seat);
                    flush_stdout();
                    continue;
                }
                if m.data == "live" {
                    live = !waiting;
                    continue;
                }
                if transfer::fragment(m.data) {
                    live = false;
                    waiting = true;
                    match transfer::receive(rx, m.data, buffer[..]) {
                        Invalid => {
                            return 1;
                        },
                        Partial => {},
                        Complete => {
                            let data = buffer[..rx.size];
                            if !strategy::load(world, map, data) || world.turn < cursor.turn { return 1; }
                            cursor = lockstep::Cursor {
                                strategy::PLAYERS,
                                world.turn,
                                lockstep::checksum(data)
                            };
                            checkpoints++;
                            rx = transfer::Stream {};
                            waiting = false;
                            repair = false;
                        },
                    }
                    continue;
                }
                if waiting { continue; }
                var t = lockstep::Turn {};
                var candidate = world;
                var verified_step = false;
                if lockstep::decode(m.data, t) &&
                    lockstep::expected(cursor, t) &&
                    strategy::step(candidate, map, t) >= 0 {
                    // The recovery demo injects a real local state error.
                    if recover && verified >= 8 && desyncs == 0 { candidate.score[0]++; }
                    let size = strategy::save(candidate, buffer[..]);
                    verified_step = lockstep::verify(cursor, t, lockstep::checksum(buffer[..size]));
                }
                if !verified_step {
                    desyncs++;
                    waiting = true;
                    repair = true;
                    continue;
                }
                world = candidate;
                verified++;
                if live && world.turn % 2 == seat % 2 && issue(c, map, seat, world.turn, orders + 1) { orders++; }
            },
            Disconnected d => {
                if d.reason == wire::SHUTDOWN { break; }
                if d.reason != wire::TIMEOUT && d.reason != wire::UNDELIVERED { return 1; }
                rejoin = true;
            },
            Error _e => {
                return 1;
            },
            _ => {},
        }
    }
    let net = c.quality().latency;
    print(
        "turns=",
        verified,
        " at=",
        cursor.turn,
        " digest=",
        cursor.checksum,
        " seat=",
        seat,
        " checkpoints=",
        checkpoints,
        " desyncs=",
        desyncs,
        " reconnects=",
        reconnects,
        " orders=",
        orders,
        " rtt_us=",
        net.rtt_us,
        " jitter_us=",
        net.jitter_us
    );
    if recover && (!dropped || desyncs != 1 || checkpoints < 3 || waiting) { return 1; }
    return if verified > 0 && orders > 0 { 0 } else { 1 };
}

fn main() {
    let argv = args();
    if argv.len >= 2 && argv[1] == "serve" && argv.len <= 6 {
        let address = if argv.len >= 3 { matchio::endpoint(argv[2], true) } else {
            udp::loopback(7777)
        };
        let units = if argv.len >= 4 {
            matchio::number(argv[3], strategy::GROUPS, strategy::CAPACITY)
        } else { 2048 };
        let path: const u8[:] = if argv.len >= 5 { argv[4] } else { "" };
        let kib = if argv.len == 6 {
            matchio::number(argv[5], 1, matchio::MAX_KIB)
        } else { matchio::DEFAULT_KIB };
        exit(serve(address, units, path, kib));
    }
    if argv.len >= 2 &&
        argv[1] == "join" &&
        argv.len <= 5 &&
        (argv.len < 5 || argv[4] == "recover") {
        let address = if argv.len >= 3 {
            matchio::endpoint(argv[2], false)
        } else { udp::loopback(7777) };
        let seconds = if argv.len >= 4 {
            matchio::number(argv[3], 1, 86400)
        } else { 10 };
        exit(join(address, seconds, argv.len == 5));
    }
    if argv.len == 3 && argv[1] == "replay" { exit(playback(argv[2])); }
    print("rts -- serve [endpoint [units [replay-file [limit-KiB]]]]");
    print("rts -- join [endpoint [seconds [recover]]]");
    print("rts -- replay replay-file");
    if argv.len != 2 || (argv[1] != "-h" && argv[1] != "--help") { exit(2); }
}
