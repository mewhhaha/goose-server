import shooter;
import fps_view;
import server.replay;

namespace sim = shooter;

fn turn(number: i64) -> lockstep::Turn {
    return lockstep::Turn { players: sim::PLAYERS, number: number, .. };
}

fn player(t: lockstep::Turn&, slot: i64, fire: bool, age: i64 = 0) {
    let m = inputs::Move { fire: fire, aim_x: if slot == 0 { 1 } else { -1 }, .. };
    let s = sim::Step { online: true, ready: true, fresh: t.number == 1, age: age, move: m, .. };
    sim::command(t, slot, t.number as u32, s);
}

fn canonical() {
    var w = sim::World { turn: 0x123456789, shots: 19, hits: 9, kills: 2, .. };
    for &a, i in w.actors {
        sim::spawn(a, i);
        a.online = true;
        a.ready = true;
        a.processed = 0xffffffff;
        a.body.velocity.x = -20;
    }
    var bytes: u8[sim::SIZE] = [255; sim::SIZE];
    sim::save(w, bytes[..]);
    assert(bytes[..4] == "FPS1" && binary::u64le(bytes[..], 4) == w.turn as u64);
    var restored = sim::World {};
    assert(sim::load(restored, bytes[..]));
    assert(restored.actors[0].body.pos.x == -7000 && restored.actors[0].body.velocity.x == -20);
    assert(restored.actors[15].processed == 0xffffffff && restored.turn == w.turn);
    assert(!sim::load(restored, bytes[..sim::SIZE - 1]));
    let p = sim::HEADER;
    let bad: i64[6] = [0, 11, p + 12, p + 13, p + 14, p + 15];
    for at in bad {
        let value = bytes[at];
        bytes[at] = 255;
        assert(!sim::load(restored, bytes[..]));
        bytes[at] = value;
    }
    var invalid = bytes;
    sim::write_vec(invalid[..], p + 16, fps::Vec { 0, 5000, 0 });
    assert(!sim::load(restored, invalid[..]));
    sim::save(restored, invalid[..]);
    assert(invalid[..] == bytes[..]);
}

fn simultaneous() {
    var w = sim::World {};
    var buffer: history::Sample<lag::Frame>[16] = default<history::Sample<lag::Frame>[16]>();
    var trail = history::track(buffer[..]);
    // Both eyes can see over the low cover. Holding fire only discharges
    // at turns 1, 9 and 17. Lethal hits in the same turn both count.
    for n in 1..18 {
        var t = turn(n);
        player(t, 0, true);
        player(t, 1, true);
        assert(sim::step(w, trail, t));
        let shots = 1 + (n - 1) / sim::INTERVAL;
        assert(w.shots == 2 * shots && w.hits == w.shots);
        for i in 2 {
            assert(w.actors[i].cooldown == sim::INTERVAL - (n - 1) % sim::INTERVAL);
            if n < 17 {
                assert(w.actors[i].health == 100 - 34 * shots);
            }
        }
    }
    assert(w.kills == 2 && w.actors[0].score == 1 && w.actors[1].score == 1);
    let recorded = history::lookup(trail, 17);
    guard recorded else {
        abort("missing post-respawn frame");
    }
    for i in 2 {
        assert(w.actors[i].health == 100 && w.actors[i].life != 1);
        assert(recorded.state.targets[i].life == w.actors[i].life);
    }
    // Move the same pair behind a tall wall for their next shots.
    for i in 2 { w.actors[i].body.pos.y = 5000; }
    for n in 18..26 {
        var t = turn(n);
        player(t, 0, true);
        player(t, 1, true);
        assert(sim::step(w, trail, t));
    }
    assert(w.shots == 8 && w.hits == 6);
}

fn lifecycle() {
    var w = sim::World {};
    var buffer: history::Sample<lag::Frame>[16] = default<history::Sample<lag::Frame>[16]>();
    var trail = history::track(buffer[..]);
    var t = turn(1);
    player(t, 0, false);
    player(t, 1, false);
    var empty = history::History<lag::Frame> {};
    assert(!sim::step(w, empty, t) && w.turn == 0 && w.actors[0].life == 0);
    assert(sim::step(w, trail, t));
    let prior = w.actors[1].life;
    // An empty slot followed by a fresh occupant must not recycle a life
    // still visible in the rewind window, even after a save/load cycle.
    t = turn(2);
    player(t, 0, false);
    assert(sim::step(w, trail, t));
    assert(w.actors[1].health == 0 && !w.actors[1].online);
    var data: u8[sim::SIZE] = [0; sim::SIZE];
    sim::save(w, data[..]);
    assert(sim::load(w, data[..]));
    t = turn(3);
    player(t, 0, true, 2);
    sim::command(t, 1, 1, sim::Step { online: true, fresh: true, .. });
    assert(sim::step(w, trail, t));
    assert(w.shots == 1 && w.hits == 0 && w.actors[1].life != prior);
    let fresh = w.actors[1].life;
    t = turn(4);
    player(t, 0, false);
    sim::command(t, 1, 2, sim::Step {});
    assert(sim::step(w, trail, t) && !w.actors[1].online && w.actors[1].health == 100);
    t = turn(5);
    player(t, 0, false);
    sim::command(t, 1, 3, sim::Step { online: true, resume: true, .. });
    assert(sim::step(w, trail, t) && w.actors[1].life != fresh && w.actors[1].health == 100);
    t = turn(6);
    player(t, 0, false);
    player(t, 1, true);
    t.commands[1].data[1] = (sim::REWIND + 1) as u8;
    assert(!sim::step(w, trail, t) && w.turn == 5 && w.shots == 1);
    t.commands[1].data[1] = 0;
    t.commands[1].data[0] = 1; // fire before input confirmation
    assert(!sim::step(w, trail, t) && w.turn == 5);
}

// The original 16-seat recording format and digest must still work.
const SLOTS: i64 = 16;
const SIZE: i64 = sim::HEADER + SLOTS * sim::STRIDE;

fn recording() {
    var w = sim::World {};
    var storage: u8[16384] = [0; 16384];
    var state: u8[SIZE] = [0; SIZE];
    var frames: history::Sample<lag::Frame>[16] = default<history::Sample<lag::Frame>[16]>();
    var trail = history::track(frames[..]);
    sim::save(w, state[..], SLOTS);
    var log, ok = replay::begin(storage[..], sim::GAME, SLOTS, 0, state[..]);
    assert(ok);
    for n in 1..91 {
        var t = turn(n);
        t.players = SLOTS;
        t.before = lockstep::checksum(state[..]);
        player(t, 0, n % 4 == 0, 2);
        let movement = inputs::Move { dy: if n % 24 < 12 { 1 } else { -1 }, jump: n == 18, .. };
        sim::command(
            t,
            1,
            n as u32,
            sim::Step { online: true, fresh: n == 1, ready: true, move: movement, .. }
        );
        assert(sim::step(w, trail, t));
        sim::save(w, state[..], SLOTS);
        t.after = lockstep::checksum(state[..]);
        assert(replay::append(log, t));
    }
    assert(w.shots > 0 && w.hits > 0);
    var r, valid = replay::open(replay::bytes(log), sim::GAME);
    assert(valid && sim::load(w, r.checkpoint, SLOTS));
    history::reset(trail);
    var cursor = r.start;
    var t = lockstep::Turn {};
    var local: u8[SIZE] = [0; SIZE];
    while replay::next(r, t) {
        assert(sim::step(w, trail, t));
        sim::save(w, local[..], SLOTS);
        assert(lockstep::verify(cursor, t, lockstep::checksum(local[..])));
    }
    // A replay of this schema must produce the same bytes across targets.
    // Review compatibility and the game version before changing this value.
    assert(cursor.checksum == 1292762827);
    assert(cursor.turn == 90 && state[..] == local[..]);
}

fn delayed_actions() {
    var w = sim::World {};
    w.actors[0].online = true;
    sim::spawn(w.actors[0], 0);
    var views: visibility::View[1] = [visibility::View {}];
    var state: u8[fpsview::SIZE] = [0; fpsview::SIZE];
    var storage: u8[2 * fpsview::SIZE] = [0; 2 * fpsview::SIZE];
    var entries: delta::Entry[2] = [delta::Entry {}; 2];
    var cache = delta::cache(entries[..], storage[..]);
    fpsview::prepare(w, state[..], sim::PLAYERS, views[..0]);
    assert(delta::remember(cache, 7, state[..]));
    sim::spawn(w.actors[0], 0);
    fpsview::prepare(w, state[..], sim::PLAYERS, views[..0]);
    assert(delta::remember(cache, 8, state[..]));
    var ticks: history::Sample<i64>[16] = [history::Sample<i64> {}; 16];
    var turns = history::track(ticks[..]);
    for i in 8 {
        assert(history::record(turns, 93 + i, i + 1));
    }
    assert(history::record(turns, 103, 9));
    var packet: u8[inputs::MAX_PACKET] = [0; inputs::MAX_PACKET];
    var tx = inputs::Sender {};
    let m = inputs::Move { dy: 1, jump: true, fire: true, .. };
    for _i in 3 { let _ = inputs::push(tx, m); }
    // Old and absent baselines cannot trigger a jump on a new life.
    for ack in [7, 8, 90, -1] {
        let n = inputs::encode(tx, packet[..], ack);
        var peer = sim::Peer {};
        assert(fpsview::receive(peer, packet[..n], 102, cache, 0));
        var t = lockstep::Turn { players: sim::PLAYERS, number: 9, .. };
        let age = sim::advance(t, 0, peer, true, 103, turns, 2);
        let move, valid = inputs::decode_move(t.commands[0].data[2..]);
        assert(valid && move.dy == 1);
        assert(move.fire == (ack == 8) && move.jump == (ack == 8));
        if ack == 8 {
            // Tick 100 is three clock ticks back, one actual turn ago.
            assert(age == 3 && t.commands[0].data[1] == 1);
            // The very next command asks for skipped tick 101.
            assert(history::record(turns, 104, 10));
            t = lockstep::Turn { players: sim::PLAYERS, number: 10, .. };
            assert(sim::advance(t, 0, peer, true, 104, turns, 2) == -1);
            let next, ok = inputs::decode_move(t.commands[0].data[2..]);
            assert(ok && !next.fire && next.jump && next.dy == 1);
        } else { assert(age == 0); }
    }

    // The first trigger uses an obsolete life. The next valid trigger
    // cannot be retired as redundant, even though both raw moves match.
    var pending = sim::Peer {};
    tx = inputs::Sender {};
    for ack, i in [7, 8, 8] {
        let _ = inputs::push(tx, if i < 2 { m } else { inputs::Move {} });
        let n = inputs::encode(tx, packet[..], ack);
        assert(fpsview::receive(pending, packet[..n], 103, cache, 0));
    }
    for i in 2 {
        var t = turn(9 + i);
        assert(sim::trim(pending, 2, 0) == 0);
        assert(sim::advance(t, 0, pending, true, 103 + i, turns, 2) == i);
        let move, valid = inputs::decode_move(t.commands[0].data[2..]);
        assert(valid && move.fire == (i == 1) && move.jump == (i == 1));
    }
    assert(pending.queue.last.fire && pending.held_life == 2);
    assert(sim::trim(pending, 3, 0) == 0);
    assert(!pending.queue.last.fire && !pending.queue.last.jump);
}

fn main() {
    delayed_actions();
    canonical();
    simultaneous();
    lifecycle();
    recording();
    print("shooter simulation tests passed");
}
