import strategy;
import server.replay;

namespace sim = strategy;

fn turn(number: i64) -> lockstep::Turn {
    return lockstep::Turn { players: sim::PLAYERS, number: number, .. };
}

fn order(t: lockstep::Turn&, seat: i64, squad: u8, goal: i64) {
    var command: u8[3] = [squad, 0, 0];
    sim::put16(command[..], 1, goal);
    t.commands[seat].number = t.number;
    t.commands[seat].sequence = t.number as u32;
    t.commands[seat].data.append(command[..]);
}

fn canonical() {
    var w = sim::World {};
    var map = sim::Map {};
    var bytes: u8[sim::MAX_STATE] = [0; sim::MAX_STATE];
    var copy: u8[sim::MAX_STATE] = [0; sim::MAX_STATE];
    assert(!sim::init(w, map, sim::GROUPS - 1));
    assert(!sim::init(w, map, sim::CAPACITY + 1));
    // Alternate dimensions to force terrain and cached fields to rebuild.
    let counts: i64[4] = [2048, 2049, sim::CAPACITY, sim::GROUPS];
    for count in counts {
        assert(sim::init(w, map, count));
        assert(map.width == (if count <= 2048 { 64 } else { 128 }));
        w.turn = 0x123456789;
        w.score[7] = 0xffffffff;
        let n = sim::save(w, bytes[..]);
        assert(n == sim::HEADER + count * 3 && bytes[..4] == "RTS1");
        assert(sim::save(w, copy[..n - 1]) == 0);
        assert(sim::load(w, map, bytes[..n]));
        assert(w.count == count && w.score[7] == 0xffffffff && w.turn == 0x123456789);
        assert(sim::save(w, copy[..]) == n && copy[..n] == bytes[..n]);
        assert(!sim::load(w, map, bytes[..n - 1]));
        let bad: i64[6] = [0, 11, 12, 17, sim::HEADER + 1, sim::HEADER + 2];
        for at in bad {
            let value = copy[at];
            copy[at] = 255;
            assert(!sim::load(w, map, copy[..n]));
            copy[at] = value;
        }
        // Two units on one cell, then a squad order on a wall.
        sim::put16(copy[..], sim::HEADER + 3, w.units[0].cell);
        assert(!sim::load(w, map, copy[..n]));
        sim::put16(copy[..], sim::HEADER + 3, w.units[1].cell);
        sim::put16(copy[..], 16, map.width * 5 + 8);
        assert(!sim::load(w, map, copy[..n]));
        assert(sim::save(w, copy[..]) == n && copy[..n] == bytes[..n]);
        let t = turn(w.turn + 1);
        assert(sim::step(w, map, t) > 0);
        let after = sim::save(w, copy[..]);
        assert(after == n && sim::load(w, map, copy[..after]));
    }
}

// One unit per group. Park the uninvolved units three rows apart.
fn parked(w: sim::World&, map: sim::Map&) {
    assert(sim::init(w, map, sim::GROUPS));
    for i in sim::GROUPS {
        w.units[i].cell = (i + 1) * 3 * map.width + 15;
        w.goals[i] = w.units[i].cell;
    }
}

fn route() {
    var w = sim::World {};
    var map = sim::Map {};
    parked(w, map);
    let group = sim::PLAYERS;
    let start = 5 * map.width + 7;
    w.units[group].cell = start;
    w.goals[group] = start;
    let old = w.goals[0];
    var bad = turn(1);
    order(bad, 0, 0, 20);
    order(bad, 1, 0, start + 1);
    assert(sim::step(w, map, bad) == -1 && w.turn == 0 && w.goals[0] == old);
    bad = turn(1);
    order(bad, 0, 2, 20);
    assert(sim::step(w, map, bad) == -1);
    bad = turn(1);
    order(bad, 0, 1, 4096);
    assert(sim::step(w, map, bad) == -1);
    bad = turn(2);
    assert(sim::step(w, map, bad) == -1 && w.turn == 0);
    // The second squad of player 0 must detour two rows up to a gate.
    for n in 1..7 {
        var t = turn(n);
        if n == 1 { order(t, 0, 1, start + 2); }
        let last = w.units[group].cell;
        assert(sim::step(w, map, t) == 1);
        let next = w.units[group].cell;
        assert(map.blocked[next] == 0 && (abs(last - next) == 1 || abs(last - next) == map.width));
        assert(w.goals[0] == old && w.units[0].cell == old);
    }
    assert(w.units[group].cell == start + 2);
}

fn combat() {
    var w = sim::World {};
    var map = sim::Map {};
    parked(w, map);
    w.units[0].cell = 2;
    w.units[1].cell = 3;
    w.hp[0] = 1;
    w.hp[1] = 1;
    // Adjacent friendly squads and neighbors across a row boundary must
    // not trade damage. The duel at the top is mutually lethal.
    w.units[2].cell = 63;
    w.units[3].cell = 64;
    w.units[4].cell = 70;
    w.units[4 + sim::PLAYERS].cell = 71;
    for i in w.count { w.goals[i] = w.units[i].cell; }
    let t = turn(1);
    assert(sim::step(w, map, t) == 0);
    for i in w.count {
        assert(w.hp[i] == 30 && map.blocked[w.units[i].cell] == 0);
        for j in i {
            assert(w.units[j].cell != w.units[i].cell);
        }
    }
    assert(w.score[0] == 1 && w.score[1] == 1);
    assert(w.units[0].cell != 2 && w.units[1].cell != 3);
    for i in 2..sim::PLAYERS { assert(w.score[i] == 0); }
}

fn recording() {
    var w = sim::World {};
    var map = sim::Map {};
    assert(sim::init(w, map, 512));
    var state: u8[sim::MAX_STATE] = [0; sim::MAX_STATE];
    let size = sim::save(w, state[..]);
    var storage: u8[16384] = [0; 16384];
    var log, ok = replay::begin(storage[..], sim::GAME, sim::PLAYERS, w.turn, state[..size]);
    assert(ok);
    for n in 1..65 {
        var t = turn(n);
        t.before = lockstep::checksum(state[..size]);
        let dest = sim::goal(map, n * 211);
        order(t, n % sim::PLAYERS, (n / sim::PLAYERS % 2) as u8, dest);
        assert(sim::step(w, map, t) >= 0);
        assert(sim::save(w, state[..]) == size);
        t.after = lockstep::checksum(state[..size]);
        assert(replay::append(log, t));
    }
    var r, valid = replay::open(replay::bytes(log), sim::GAME);
    // Force the replay to start with a completely different map cache.
    assert(sim::init(w, map, 4096));
    assert(valid && sim::load(w, map, r.checkpoint));
    var cursor = r.start;
    var local: u8[sim::MAX_STATE] = [0; sim::MAX_STATE];
    var t = lockstep::Turn {};
    while replay::next(r, t) {
        assert(sim::step(w, map, t) >= 0);
        assert(sim::save(w, local[..]) == size);
        assert(lockstep::verify(cursor, t, lockstep::checksum(local[..size])));
    }
    // A replay of this schema must produce the same bytes across targets.
    // Review compatibility and the game version before changing this value.
    assert(cursor.checksum == 3845059952);
    assert(cursor.turn == 64 && state[..size] == local[..size]);
}

fn main() {
    canonical();
    route();
    combat();
    recording();
    print("strategy simulation tests passed");
}
