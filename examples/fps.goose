// A 60 Hz authoritative shooter. The only client input is movement, a
// button mask, an aim direction and a snapshot acknowledgment.
import os;
import std;
import server.delta;
import server.controller;
import match_io;
import shooter;
import fps_view;

let VERSION: const u8[:] = "range-v2";
const BASELINES: i64 = 32;

fn serve(
    where: udp::Address,
    path: const u8[:],
    kib: i64,
    shared: bool,
    rate: i64,
    buffer: i64,
    slots: i64
) -> i32 {
    var world = shooter::World {};
    var trail_slots: history::Sample<lag::Frame>[16] = [history::Sample<lag::Frame> {}; 16];
    var trail = history::track(trail_slots[..]);
    var checkpoint: u8[shooter::SIZE] = [0; shooter::SIZE];
    let canonical = checkpoint[..shooter::size(slots)];
    shooter::save(world, canonical, slots);
    var storage: u8[>..] = [];
    var recording = path.len > 0;
    storage.resize(
        if recording { kib * 1024 } else { canonical.len + replay::HEADER },
        0
    );
    var journal, ok = replay::begin(storage[..], shooter::GAME, slots, 0, canonical);
    if !ok {
        write_stderr("Recording needs room for the initial checkpoint.\n");
        return 2;
    }
    var game = server::Server {};
    if !matchio::listen(game, where, slots, shooter::HZ, true) { return 1; }
    defer {
        game.close();
    }
    if !matchio::reserve(path, journal) { return 1; }
    var digest = journal.start.checksum;
    var room: session::Seat[shooter::PLAYERS] = [session::Seat {}; shooter::PLAYERS];
    let seats = room[..slots];
    var peers: shooter::Peer[shooter::PLAYERS] = [shooter::Peer {}; shooter::PLAYERS];
    var entries: delta::Entry[BASELINES * shooter::PLAYERS] = [delta::Entry {}; BASELINES * shooter::PLAYERS];
    let image_size = fpsview::size(slots);
    let groups = if shared { 1 } else { slots };
    // Size the heap buffer once. No per-tick allocation or large stack copy.
    var raw: u8[>..] = [];
    raw.resize(BASELINES * image_size * groups, 0);
    var caches: delta::Cache[shooter::PLAYERS] = default<delta::Cache[shooter::PLAYERS]>();
    for &cache, i in caches[..groups] {
        let start = i * BASELINES;
        let end = start + BASELINES;
        cache = delta::cache(entries[start..end], raw[start * image_size..end * image_size]);
    }
    var image: u8[fpsview::SIZE] = [0; fpsview::SIZE];
    var private_image: u8[fpsview::SIZE] = [0; fpsview::SIZE];
    let state = image[..image_size];
    let filtered = private_image[..image_size];
    var prepared: visibility::View[shooter::PLAYERS] = [visibility::View {}; shooter::PLAYERS];
    let views = prepared[..if shared { 0 } else { slots }];
    var hidden: i64 = 0;
    var variants: delta::Variant[4] = [delta::Variant {}; 4];
    var packets: u8[4 * fpsview::MAX_PACKET] = [0; 4 * fpsview::MAX_PACKET];
    var outgoing: u8[fpsview::MAX_PACKET * shooter::PLAYERS] = [0; fpsview::MAX_PACKET * shooter::PLAYERS];
    var frames: server::Snapshot[shooter::PLAYERS] = default<server::Snapshot[shooter::PLAYERS]>();
    var encoded: i64 = 0;
    var account: u64 = 0;
    var status: i32 = 0;
    var number: u32 = 0;
    var joins: i64 = 0;
    var received: i64 = 0;
    var trimmed: i64 = 0;
    var invalid: i64 = 0;
    var full: i64 = 0;
    var compressed: i64 = 0;
    var payload: i64 = 0;
    var timings: i64[8192] = [0; 8192];
    var costs = metrics::track(timings[..]);
    var latencies: i64[8192] = [0; 8192];
    var completions = metrics::track(latencies[..]);
    var catch_up: i64 = 0;
    var backlog: i64 = 0;
    var max_age: i64 = 0;
    var unavailable: i64 = 0;
    var clock_slots: history::Sample<i64>[16] = [history::Sample<i64> {}; 16];
    var turns = history::track(clock_slots[..]);
    var peak_players: i64 = 0;
    var full_room_ticks: i64 = 0;
    var player_ticks: i64 = 0;
    var snapshot_attempts: i64 = 0;
    var deadline_misses: i64 = 0;
    var first_tick: i64 = 0;
    var last_tick: i64 = 0;
    var first_us: i64 = 0;
    var last_us: i64 = 0;
    let settings: u8[5] = ['G', 'F', 2, rate as u8, slots as u8];
    print("ready ", game.port());
    flush_stdout();
    loop {
        match game.next() {
            Request r => {
                let fresh = r.ticket == VERSION;
                var i: i64 = -1;
                if fresh {
                    account++;
                    i = session::join(game, seats, account);
                } else {
                    i = session::resume(game, seats, r.ticket);
                }
                if i >= 0 {
                    let spawn = fresh || peers[i].fresh;
                    peers[i] = shooter::Peer { fresh: spawn, resume: !spawn, .. };
                    if !shared { delta::reset(caches[i]); }
                    // The ordered credential is followed by settings so
                    // interpolation and server rewind use the same rate.
                    assert(game.reliable(seats[i].player, settings[..]));
                    joins++;
                }
            },
            Update u => {
                let i = session::find(seats, u.player);
                if i < 0 { continue; }
                let view = game.view_tick(u.player, shooter::REWIND, rate);
                let audience = if shared { 0 } else { i };
                if fpsview::receive(peers[i], u.data, view, caches[audience], i) { received++; } else { invalid++; }
            },
            Tick tick => {
                if game.count == 0 && !session::occupied(seats, server::now_us()) { continue; }
                let start = clock_ns();
                let now = start / 1000;
                if first_tick == 0 {
                    first_tick = tick.number;
                    first_us = now;
                }
                last_tick = tick.number;
                last_us = now;
                if game.timer.behind > 0 { catch_up++; }
                backlog = max(backlog, game.timer.behind);
                player_ticks += game.count;
                peak_players = max(peak_players, game.count);
                if game.count == slots { full_room_ticks++; }
                var t = lockstep::Turn {
                    players: slots,
                    number: world.turn + 1,
                    before: digest,
                    ..
                };
                assert(history::record(turns, tick.number, t.number));
                for &seat, i in seats {
                    if session::reserved(seat, now) {
                        if seat.player != 0 {
                            trimmed += shooter::trim(peers[i], world.actors[i].life, buffer);
                        }
                        let age = shooter::advance(
                            t,
                            i,
                            peers[i],
                            seat.player != 0,
                            tick.number,
                            turns,
                            world.actors[i].life
                        );
                        if age < 0 { unavailable++; }
                        max_age = max(max_age, age);
                    }
                }
                if !shooter::step(world, trail, t) {
                    status = 1;
                    break;
                }
                shooter::save(world, canonical, slots);
                digest = lockstep::checksum(canonical);
                t.after = digest;
                if recording && !replay::append(journal, t) {
                    // Preserve the playable prefix and keep the match alive.
                    recording = false;
                }
                if game.snapshot_due(rate) {
                    number++;
                    // Shared packet reuse is opt-in. The default has a
                    // separate history for each player's filtered world.
                    fpsview::prepare(world, state, slots, views);
                    var batch = delta::batch(variants[..], packets[..], number, state);
                    var count_frames: i64 = 0;
                    for &seat, i in seats {
                        if seat.player == 0 { continue; }
                        let packet = outgoing[count_frames * fpsview::MAX_PACKET..(count_frames + 1) * fpsview::MAX_PACKET];
                        // Stagger periodic keyframes to smooth the outgoing burst.
                        let ack = if number % rate == i % rate { -1 } else {
                            peers[i].queue.snapshot_ack
                        };
                        var n: i64 = 0;
                        if shared {
                            let common = delta::packet(batch, caches[0], ack);
                            n = common.len;
                            packet[..n].copy_from(common);
                        } else {
                            let count = fpsview::project(world, views, i, state, filtered);
                            assert(count >= 0);
                            hidden += count;
                            n = delta::pack(caches[i], packet[..], number, filtered, ack);
                            encoded++;
                            assert(delta::remember(caches[i], number, filtered));
                        }
                        assert(n > 0);
                        let length = fpsview::finish(packet[..], n, world.actors[i], i);
                        snapshot_attempts++;
                        frames[count_frames] = server::Snapshot {
                            player: seat.player,
                            data: packet[..length],
                            ..
                        };
                        count_frames++;
                    }
                    let _ = game.snapshots(frames[..count_frames]);
                    for &frame in frames[..count_frames] {
                        if !frame.sent { continue; }
                        payload += frame.data.len;
                        if frame.data[3] == 1 { compressed++; } else { full++; }
                    }
                    encoded += batch.encoded;
                    if shared {
                        assert(delta::remember(caches[0], number, state));
                    }
                }
                let end = clock_ns();
                if timing::target_tick(game.timer, end / 1000) > tick.number { deadline_misses++; }
                assert(metrics::record(costs, (end - start) / 1000, 1000000 / shooter::HZ));
                assert(metrics::record(completions, end / 1000 - timing::scheduled_us(game.timer)));
            },
            Left l => {
                let _ = session::leave(seats, l.player);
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
    let pending = max(0, timing::target_tick(game.timer, server::now_us()) - game.timer.tick);
    game.close();
    if !matchio::finish(path, journal, world.turn) { status = 1; }
    matchio::report(game, costs);
    let completion = metrics::summary(completions, timings[..]);
    print(
        "slots=",
        slots,
        " peak_players=",
        peak_players,
        " full_room_ticks=",
        full_room_ticks,
        " player_ticks=",
        player_ticks,
        " snapshot_attempts=",
        snapshot_attempts,
        " deadline_misses=",
        deadline_misses,
        " p99_completion_us=",
        completion.p99,
        " max_completion_us=",
        completions.maximum,
        " active_catch_up_steps=",
        catch_up,
        " active_peak_backlog=",
        backlog,
        " first_tick=",
        first_tick,
        " last_tick=",
        last_tick,
        " elapsed_us=",
        last_us - first_us,
        " pending_ticks=",
        pending
    );
    print(
        "turns=",
        world.turn,
        " digest=",
        digest,
        " shots=",
        world.shots,
        " hits=",
        world.hits,
        " kills=",
        world.kills,
        " snapshot_hz=",
        rate,
        " buffer_ticks=",
        buffer,
        " trimmed=",
        trimmed,
        " inputs=",
        received,
        " invalid=",
        invalid,
        " joins=",
        joins,
        " hidden=",
        hidden,
        " encoded=",
        encoded,
        " full=",
        full,
        " deltas=",
        compressed,
        " bytes=",
        payload,
        " raw_bytes=",
        (full + compressed) * (image_size + fpsview::OWNER),
        " unavailable_views=",
        unavailable,
        " max_rewind=",
        max_age
    );
    return status;
}

fn playback(path: const u8[:]) -> i32 {
    var bytes: u8[>..] = [];
    if !matchio::load(path, bytes) { return 1; }
    var r, ok = replay::open(bytes[..], shooter::GAME);
    let slots = r.start.players;
    if !ok || slots < 1 || slots > shooter::PLAYERS || r.start.turn != 0 { return 1; }
    var world = shooter::World {};
    if !shooter::load(world, r.checkpoint, slots) || world.turn != 0 { return 1; }
    var trail_slots: history::Sample<lag::Frame>[16] = [history::Sample<lag::Frame> {}; 16];
    var trail = history::track(trail_slots[..]);
    var cursor = r.start;
    var t = lockstep::Turn {};
    var checkpoint: u8[shooter::SIZE] = [0; shooter::SIZE];
    let canonical = checkpoint[..shooter::size(slots)];
    while replay::next(r, t) {
        if !lockstep::expected(cursor, t) || !shooter::step(world, trail, t) { return 1; }
        shooter::save(world, canonical, slots);
        if !lockstep::verify(cursor, t, lockstep::checksum(canonical)) { return 1; }
    }
    if cursor.turn != r.end.turn || cursor.checksum != r.end.checksum { return 1; }
    print(
        "turns=",
        world.turn,
        " digest=",
        cursor.checksum,
        " shots=",
        world.shots,
        " hits=",
        world.hits,
        " kills=",
        world.kills
    );
    return 0;
}

// A headless player aiming at the interpolated position of its opponent.
// Replace this function with local controls to embed a graphical client.
fn controls(
    p: const controller::Player&,
    h: const history::History<lag::Frame>&,
    seat: i64,
    count: i64,
    tick: f64
) -> inputs::Move {
    let phase = (p.sent + 15) % 60;
    let sign: i64 = if seat % 2 == 0 { 1 } else { -1 };
    var m = inputs::Move { dy: if phase < 30 { sign } else { -sign }, jump: p.sent % 181 == 90, .. };
    let eye = fps::eye(p.body.pos);
    for j in count {
        let i = ((seat ^ 1) + j) % count;
        if i == seat { continue; }
        let target = lag::sample(h, tick, i, 12);
        if target.life == 0 { continue; }
        m.aim_x = target.feet.x - eye.x;
        m.aim_y = target.feet.y - eye.y;
        m.aim_z = target.feet.z + fps::HEIGHT / 2 - eye.z;
        if m.aim_x == 0 && m.aim_y == 0 && m.aim_z == 0 { m.aim_x = 1; }
        m.fire = true;
        break;
    }
    return m;
}

fn join(where: udp::Address, seconds: i64, recover: bool) -> i32 {
    var c = client::Client {};
    if !matchio::connect(c, where, VERSION) { return 1; }
    defer {
        c.close();
    }
    var key = session::Credential {};
    var seat: i64 = -1;
    var ready = false;
    var have_key = false;
    var rate: i64 = 0;
    var count: i64 = 0;
    var rejoin = false;
    var dropped = false;
    var reconnects: i64 = 0;
    var world = shooter::World {};
    var slots: prediction::Input<inputs::Move>[128] = [prediction::Input<inputs::Move> {}; 128];
    var local = controller::track(slots[..]);
    var stamps: metrics::Stamp[256] = [metrics::Stamp {}; 256];
    var flight = metrics::feedback(stamps[..]);
    var samples: i64[8192] = [0; 8192];
    var feedback = metrics::track(samples[..]);
    var frames: history::Sample<lag::Frame>[16] = [history::Sample<lag::Frame> {}; 16];
    var past = history::track(frames[..]);
    var entries: delta::Entry[BASELINES] = [delta::Entry {}; BASELINES];
    var raw: u8[BASELINES * fpsview::SIZE] = [0; BASELINES * fpsview::SIZE];
    var cache = delta::cache(entries[..], raw[..]);
    var scratch: u8[fpsview::SIZE] = [0; fpsview::SIZE];
    var ack: i64 = -1;
    var full: i64 = 0;
    var deltas: i64 = 0;
    var misses: i64 = 0;
    var repairs: i64 = 0;
    var aimed: i64 = 0;
    var forgotten = false;
    var repairing = false;
    let end = clock_ns() + seconds * 1000000000;
    var next_input = clock_ns();
    while clock_ns() < end {
        if recover && !dropped && deltas >= 30 && repairs > 0 {
            dropped = true;
            rejoin = true;
        }
        if rejoin {
            if reconnects >= 3 { return 1; }
            c.close();
            if session::reconnect(c, where, key) < 0 { return 1; }
            controller::reset(local);
            metrics::reset(flight);
            history::reset(past);
            delta::reset(cache);
            ack = -1;
            ready = false;
            have_key = false;
            rate = 0;
            rejoin = false;
            reconnects++;
        }
        let now = clock_ns();
        if ready && local.life != 0 && now >= next_input {
            let m = controls(local, past, seat, count, c.render_tick(rate));
            if m.fire { aimed++; }
            var packet: u8[inputs::MAX_PACKET] = [0; inputs::MAX_PACKET];
            let n = controller::input(local, packet[..], m, shooter::WALLS[..], ack);
            if n == 0 { return 1; }
            assert(metrics::sent(flight, local.sender.newest, server::now_us()));
            let _ = c.update(packet[..n]);
            let interval = 1000000000 / shooter::HZ;
            next_input += interval;
            if next_input <= now { next_input = now + interval; }
        }
        // The socket wakes immediately for a snapshot. Round up to avoid
        // repeated zero-duration waits near the input deadline.
        let wake = if ready && local.life != 0 { min(next_input, end) } else { end };
        let wait = (max(0, wake - clock_ns()) + 999) / 1000;
        match c.wait(wait) {
            Connected h => {
                if h.hz != shooter::HZ { return 1; }
            },
            Message m => {
                if !have_key {
                    if !session::remember(key, m.data) { return 1; }
                    let id = session::index(key);
                    if id < 0 || id >= shooter::PLAYERS || (seat >= 0 && id != seat) { return 1; }
                    seat = id;
                    have_key = true;
                    continue;
                }
                if ready ||
                    m.data.len != 5 ||
                    m.data[0] != 'G' ||
                    m.data[1] != 'F' ||
                    m.data[2] != 2 ||
                    m.data[3] < 20 ||
                    m.data[3] > shooter::HZ ||
                    m.data[4] <= seat ||
                    m.data[4] > shooter::PLAYERS { return 1; }
                rate = m.data[3];
                count = m.data[4];
                ready = true;
                print("connected ", seat);
                flush_stdout();
            },
            Update u => {
                if !ready { continue; }
                // Deliberately lose the baseline once in the recovery test.
                if recover &&
                    !forgotten &&
                    deltas >= 8 &&
                    delta::valid_header(u.data) &&
                    u.data[3] == 1 {
                    forgotten = true;
                    delta::reset(cache);
                }
                if !fpsview::install(world, cache, u.data, scratch[..], seat, count) {
                    misses++;
                    ack = -1;
                    repairing = true;
                    continue;
                }
                let me .= world.actors[seat];
                if !me.online || me.life == 0 { return 1; }
                ack = cache.latest;
                if u.data[3] == 0 {
                    full++;
                    if repairing {
                        repairs++;
                        repairing = false;
                    }
                } else { deltas++; }
                if !history::record(past, c.playback.latest_tick, shooter::frame(world, count)) { return 1; }
                if me.ready {
                    let _ = metrics::confirmed(flight, me.processed, server::now_us(), feedback);
                }
                let _ = controller::reconcile(
                    local,
                    me.life,
                    me.body,
                    me.ready,
                    me.processed,
                    shooter::WALLS[..]
                );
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
    if seat < 0 { return 1; }
    let net = c.quality().latency;
    var ordered_samples: i64[8192] = [0; 8192];
    let timing_stats = metrics::summary(feedback, ordered_samples[..]);
    print(
        "covered=",
        feedback.count,
        " p50_feedback_us=",
        timing_stats.p50,
        " p95_feedback_us=",
        timing_stats.p95,
        " p99_feedback_us=",
        timing_stats.p99,
        " max_feedback_us=",
        feedback.maximum,
        " evicted=",
        flight.evicted
    );
    print(
        "snapshots=",
        full + deltas,
        " snapshot_hz=",
        rate,
        " full=",
        full,
        " deltas=",
        deltas,
        " misses=",
        misses,
        " repairs=",
        repairs,
        " reconnects=",
        reconnects,
        " seat=",
        seat,
        " inputs=",
        local.sent,
        " confirmed=",
        local.confirmed,
        " replayed=",
        local.replayed,
        " corrected=",
        local.corrections,
        " resets=",
        local.resets,
        " aimed=",
        aimed,
        " score=",
        world.actors[seat].score,
        " rtt_us=",
        net.rtt_us,
        " jitter_us=",
        net.jitter_us
    );
    if recover && (!dropped || repairs == 0 || !ready || local.life == 0) { return 1; }
    return if deltas > 0 && local.confirmed > 0 { 0 } else { 1 };
}

fn main() {
    let argv = args();
    if argv.len >= 2 && (argv[1] == "serve" || argv[1] == "serve-public") {
        var index: i64 = 2;
        var rate: i64 = -1;
        var buffer: i64 = -1;
        var slots: i64 = -1;
        while index < argv.len {
            if argv[index] == "--snapshot-hz" {
                if index + 1 >= argv.len || rate >= 0 { exit(2); }
                rate = matchio::number(argv[index + 1], 20, shooter::HZ);
            } else if argv[index] == "--buffer-ticks" {
                if index + 1 >= argv.len || buffer >= 0 { exit(2); }
                buffer = matchio::number(argv[index + 1], 0, inputs::CAPACITY - 1);
            } else if argv[index] == "--slots" {
                if index + 1 >= argv.len || slots >= 0 { exit(2); }
                slots = matchio::number(argv[index + 1], 1, shooter::PLAYERS);
            } else { break; }
            index += 2;
        }
        if slots < 0 { slots = shooter::PLAYERS; }
        if rate < 0 { rate = shooter::SNAPSHOTS; }
        if buffer < 0 { buffer = shooter::BUFFER_TICKS; }
        let count = argv.len - index;
        if count > 3 { exit(2); }
        let address = if count >= 1 {
            matchio::endpoint(argv[index], true)
        } else { udp::loopback(7777) };
        let path: const u8[:] = if count >= 2 { argv[index + 1] } else { "" };
        let kib = if count == 3 {
            matchio::number(argv[index + 2], 1, matchio::MAX_KIB)
        } else { matchio::DEFAULT_KIB };
        exit(serve(address, path, kib, argv[1] == "serve-public", rate, buffer, slots));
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
    print(
        "fps -- serve [--slots 1..64] [--snapshot-hz 20..60] [--buffer-ticks 0..7] [endpoint [replay-file [limit-KiB]]]"
    );
    print("Use serve-public only to send an unfiltered world to every player.");
    print("fps -- join [endpoint [seconds [recover]]]");
    print("fps -- replay replay-file");
    if argv.len != 2 || (argv[1] != "-h" && argv[1] != "--help") { exit(2); }
}
