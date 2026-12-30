// Fixed 60 Hz simulation shared by the live authority and the replay viewer.
// Distances are millimetres. A seat is stable, a life changes on spawn or
// rebind and an input sequence is local to a single connection.
namespace shooter;

import std;
import binary;
import server.inputs;
import server.delta;
import server.lag;
import server.visibility;
import server.lockstep;

const GAME: u32 = 0x31535046;
const PLAYERS: i64 = 16;
const HZ: i64 = 60;
const SNAPSHOTS: i64 = 20;
const BUFFER_TICKS: i64 = 2;
const REWIND: i64 = 12;
const INTERVAL: i64 = 8;
const HEADER: i64 = 24;
const STRIDE: i64 = 40;
const SIZE: i64 = HEADER + PLAYERS * STRIDE;

// Boundary, cover and low steps. The eye can see over the low boxes.
let WALLS: fps::Box[8] = [
    fps::Box { fps::Vec { -11000, -11000, 0 }, fps::Vec { -10000, 11000, 6000 } },
    fps::Box { fps::Vec { 10000, -11000, 0 }, fps::Vec { 11000, 11000, 6000 } },
    fps::Box { fps::Vec { -10000, -11000, 0 }, fps::Vec { 10000, -10000, 6000 } },
    fps::Box { fps::Vec { -10000, 10000, 0 }, fps::Vec { 10000, 11000, 6000 } },
    fps::Box { fps::Vec { -1000, -6000, 0 }, fps::Vec { 1000, -4500, 2800 } },
    fps::Box { fps::Vec { -1000, 4500, 0 }, fps::Vec { 1000, 6000, 2800 } },
    fps::Box { fps::Vec { -3200, -1500, 0 }, fps::Vec { -2300, 1500, 800 } },
    fps::Box { fps::Vec { 2300, -1500, 0 }, fps::Vec { 3200, 1500, 800 } },
];

struct Actor {
    life: u32 = 0,
    score: u32 = 0,
    processed: u32 = 0,
    online: bool = false,
    ready: bool = false,
    health: i64 = 0,
    cooldown: i64 = 0,
    body: fps::Body = fps::Body {},
}

struct World {
    turn: i64 = 0,
    shots: u32 = 0,
    hits: u32 = 0,
    kills: u32 = 0,
    actors: Actor[PLAYERS] = [Actor {}; PLAYERS],
}

fn renew(a: Actor&) {
    a.life++;
    if a.life == 0 { a.life = 1; }
}

fn spawn(a: Actor&, slot: i64) {
    renew(a);
    a.health = 100;
    let x: i64 = if slot % 2 == 0 { -7000 } else { 7000 };
    let lane = slot / 2;
    let y: i64 = if lane % 2 == 0 { lane * 1150 } else { -(lane + 1) * 1150 };
    a.body = fps::Body { pos: fps::Vec { x, y, 0 }, .. };
}

fn frame(w: const World&) -> lag::Frame {
    var f = lag::Frame {};
    for &a, i in w.actors {
        if a.online {
            f.targets[i] = lag::Target { a.life, a.body.pos };
        }
    }
    return f;
}

fn write_vec(out: u8[:], at: i64, v: fps::Vec) {
    wire::put32(out, at, v.x as! u32);
    wire::put32(out, at + 4, v.y as! u32);
    wire::put32(out, at + 8, v.z as! u32);
}

fn read_vec(data: const u8[:], at: i64) -> fps::Vec {
    return fps::Vec {
        binary::u32le(data, at) as! i32,
        binary::u32le(data, at + 4) as! i32,
        binary::u32le(data, at + 8) as! i32
    };
}

// Stable layout, no aliases or native struct padding. An identical image
// feeds replication and the per-tick replay digest.
fn save(w: const World&, out: u8[:]) {
    assert(out.len >= SIZE);
    wire::put32(out, 0, GAME);
    lockstep::put_turn(out, 4, w.turn);
    wire::put32(out, 12, w.shots);
    wire::put32(out, 16, w.hits);
    wire::put32(out, 20, w.kills);
    for &a, i in w.actors {
        let p = HEADER + i * STRIDE;
        wire::put32(out, p, a.life);
        wire::put32(out, p + 4, a.score);
        wire::put32(out, p + 8, a.processed);
        var flags: u8 = 0;
        if a.online { flags |= 1; }
        if a.ready { flags |= 2; }
        if a.body.grounded { flags |= 4; }
        out[p + 12] = flags;
        out[p + 13] = a.health as u8;
        out[p + 14] = a.cooldown as u8;
        out[p + 15] = 0;
        write_vec(out, p + 16, a.body.pos);
        write_vec(out, p + 28, a.body.velocity);
    }
}

fn load(w: World&, data: const u8[:]) -> bool {
    if data.len != SIZE || binary::u32le(data, 0) != GAME { return false; }
    var next = World {};
    next.turn = binary::u64le(data, 4) as! i64;
    if next.turn < 0 { return false; }
    next.shots = binary::u32le(data, 12);
    next.hits = binary::u32le(data, 16);
    next.kills = binary::u32le(data, 20);
    for &a, i in next.actors {
        let p = HEADER + i * STRIDE;
        a.life = binary::u32le(data, p);
        a.score = binary::u32le(data, p + 4);
        a.processed = binary::u32le(data, p + 8);
        let flags = data[p + 12];
        a.online = flags & 1 != 0;
        a.ready = flags & 2 != 0;
        a.body.grounded = flags & 4 != 0;
        a.health = data[p + 13];
        a.cooldown = data[p + 14];
        a.body.pos = read_vec(data, p + 16);
        a.body.velocity = read_vec(data, p + 28);
        let pos = a.body.pos;
        let v = a.body.velocity;
        if flags > 7 ||
            data[p + 15] != 0 ||
            a.health > 100 ||
            a.cooldown > INTERVAL ||
            (a.life == 0 && a.health != 0) ||
            (a.online && a.health == 0) ||
            (a.ready && !a.online) ||
            abs(pos.x) > 10000 ||
            abs(pos.y) > 10000 ||
            pos.z < 0 ||
            pos.z > 6000 ||
            abs(v.x) > fps::RUN_SPEED ||
            abs(v.y) > fps::RUN_SPEED ||
            v.z < -fps::TERMINAL_SPEED ||
            v.z > fps::JUMP_SPEED ||
            !fps::can_stand(pos, WALLS[..]) { return false; }
    }
    w = next;
    return true;
}

// The server records its own slot lifecycle, firing view age and actual
// input after jitter buffering. These fields are never accepted from a client.
struct Step {
    online: bool = false,
    ready: bool = false,
    fresh: bool = false,
    resume: bool = false,
    age: i64 = 0,
    move: inputs::Move = inputs::Move {},
}

fn command(t: lockstep::Turn&, i: i64, seq: u32, s: Step) {
    var data: u8[10] = [0; 10];
    if s.online { data[0] |= 1; }
    if s.ready { data[0] |= 2; }
    if s.fresh { data[0] |= 4; }
    if s.resume { data[0] |= 8; }
    data[1] = s.age as u8;
    assert(inputs::encode_move(data[2..], s.move));
    let cmd .= t.commands[i];
    cmd.number = t.number;
    cmd.sequence = seq;
    cmd.data.append(data[..]);
}

fn step(w: World&, trail: history::History<lag::Frame>&, t: const lockstep::Turn&) -> bool {
    if t.players != PLAYERS || w.turn == lockstep::MAX_TURN || t.number != w.turn + 1 {
        return false;
    }
    if trail.slots.len == 0 ||
        (trail.len > 0 && trail.slots[history::slot(trail, trail.len - 1)].tick > t.number) {
        return false;
    }
    var actions: Step[PLAYERS] = [Step {}; PLAYERS];
    for &a, i in w.actors {
        let data = t.commands[i].data[..];
        if data.len == 0 { continue; }
        if data.len != 10 || data[0] > 15 || data[1] > REWIND { return false; }
        let m, ok = inputs::decode_move(data[2..]);
        let s = Step {
            data[0] & 1 != 0,
            data[0] & 2 != 0,
            data[0] & 4 != 0,
            data[0] & 8 != 0,
            data[1],
            m
        };
        if !ok ||
            (s.fresh && s.resume) ||
            (!s.fresh && a.health == 0) ||
            (s.ready && !s.online) ||
            (m.fire && !s.ready) { return false; }
        actions[i] = s;
    }
    w.turn = t.number;
    for &a, i in w.actors {
        let cmd .= t.commands[i];
        // Preserve the generation across vacancy to isolate earlier lives.
        if cmd.data.len == 0 {
            a = Actor { life: a.life, .. };
            continue;
        }
        let s = actions[i];
        if s.fresh {
            a = Actor { life: a.life, .. };
            spawn(a, i);
        } else if s.resume {
            renew(a);
        }
        a.online = s.online;
        a.ready = s.ready;
        a.processed = cmd.sequence;
        if a.cooldown > 0 { a.cooldown--; }
        if a.online {
            fps::step(a.body, s.move.dx, s.move.dy, s.move.jump, WALLS[..]);
        }
    }
    // All players move before tracing. Accumulate damage before changing
    // anyone's life so two players can eliminate one another in a tick.
    let now = frame(w);
    if !history::record(trail, t.number, now) { return false; }
    var damage: i64[PLAYERS] = [0; PLAYERS];
    var credit: i64[PLAYERS] = [0; PLAYERS];
    for &a, i in w.actors {
        let s = actions[i];
        let m = s.move;
        if !a.online || !m.fire || a.cooldown > 0 { continue; }
        a.cooldown = INTERVAL;
        w.shots++;
        let aim = fps::Vec { m.aim_x, m.aim_y, m.aim_z };
        let hit = lag::trace(
            trail,
            t.number - s.age,
            now,
            i,
            fps::eye(a.body.pos),
            aim,
            WALLS[..],
            30000.0
        );
        if hit < 0 { continue; }
        w.hits++;
        if damage[hit] < w.actors[hit].health { credit[hit] = i; }
        damage[hit] += 34;
    }
    var respawned = false;
    for &a, i in w.actors {
        if damage[i] == 0 { continue; }
        a.health -= damage[i];
        if a.health <= 0 {
            w.kills++;
            w.actors[credit[i]].score++;
            spawn(a, i);
            respawned = true;
        }
    }
    if respawned {
        return history::record(trail, t.number, frame(w));
    }
    return true;
}

struct Receipt {
    valid: bool = false,
    sequence: u32 = 0,
    view: i64 = 0,
    life: u32 = 0,
}

struct Peer {
    queue: inputs::Queue = inputs::Queue {},
    arrivals: Receipt[inputs::CAPACITY] = [Receipt {}; inputs::CAPACITY],
    held_life: u32 = 0,
    fresh: bool = false,
    resume: bool = false,
}

// Stamp the first copy of each input with a server-selected view. Include
// time spent in the jitter buffer and up to two redundant copies. A late
// copy of a command cannot shift its rewind point.
fn receive(peer: Peer&, data: const u8[:], view: i64, cache: const delta::Cache&, slot: i64) -> bool {
    if slot < 0 || slot >= PLAYERS || !inputs::receive(peer.queue, data) { return false; }
    // A snapshot acknowledgment can select only a retained server image.
    // The generation in that image gates jump and fire across respawns.
    let ack = peer.queue.snapshot_ack;
    var life: u32 = 0;
    if ack >= 0 && ack <= 0xffffffff {
        let baseline = delta::lookup(cache, ack as u32);
        let at = HEADER + slot * STRIDE;
        if baseline.len == SIZE && baseline[at + 12] & 1 != 0 {
            life = binary::u32le(baseline, at);
        }
    }
    for &entry, i in peer.queue.slots {
        if !entry.used { continue; }
        let stamp .= peer.arrivals[i];
        if stamp.valid && stamp.sequence == entry.sequence { continue; }
        let older: i64 = peer.queue.newest - entry.sequence;
        stamp = Receipt { true, entry.sequence, view - min(older, inputs::COPIES - 1), life };
    }
    return true;
}

// A button held by the previous actor cannot turn a new press into
// redundant movement. Trim only before the normal once-per-tick advance.
fn trim(peer: Peer&, life: u32, target: i64) -> i64 {
    if peer.held_life != life {
        peer.queue.last.fire = false;
        peer.queue.last.jump = false;
    }
    return inputs::trim(peer.queue, target);
}

fn advance(
    t: lockstep::Turn&,
    i: i64,
    peer: Peer&,
    online: bool,
    tick: i64,
    turns: const history::History<i64>&,
    life: u32
) -> i64 {
    let q .= peer.queue;
    var m = if online { inputs::consume(q) } else { inputs::Move {} };
    var age: i64 = 0;
    var rewind: i64 = 0;
    let stamp .= peer.arrivals[q.processed % inputs::CAPACITY];
    if m.fire || m.jump {
        if !stamp.valid ||
            stamp.sequence != q.processed ||
            life == 0 ||
            stamp.life != life ||
            peer.fresh ||
            peer.resume {
            m.fire = false;
            m.jump = false;
        }
    }
    if m.fire {
        rewind = clamp(tick - stamp.view, 0, REWIND);
        age = lag::turn_age(turns, tick, stamp.view, REWIND);
        if age < 0 {
            // A skipped clock tick has no hitboxes. Keep movement and
            // suppress just this shot, also in the recorded command.
            age = 0;
            m.fire = false;
            rewind = -1;
        }
    }
    // Compare future edges against the action we actually admitted.
    // A suppressed press must not hide the next valid one.
    peer.held_life = life;
    q.last.fire = m.fire;
    q.last.jump = m.jump;
    command(
        t,
        i,
        q.processed,
        Step { online, online && q.ready, peer.fresh, peer.resume, age, m }
    );
    peer.fresh = false;
    peer.resume = false;
    return rewind;
}

// Re-evaluate the audience on the authority. Never derive a packet for one
// player from another player's private baseline, even if the viewer changes.
fn project(w: const World&, viewer: i64, state: const u8[:], out: u8[:]) -> i64 {
    if viewer < 0 || viewer >= PLAYERS || !w.actors[viewer].online || state.len != SIZE { return -1; }
    let eye = fps::eye(w.actors[viewer].body.pos);
    var visible: bool[PLAYERS] = [false; PLAYERS];
    var hidden: i64 = 0;
    for &a, i in w.actors {
        if !a.online { continue; }
        visible[i] = i == viewer || visibility::body(eye, a.body.pos, WALLS[..], 30000.0);
        if !visible[i] { hidden++; }
    }
    if !visibility::project(out, state, HEADER, visible[..]) { return -1; }
    return hidden;
}
