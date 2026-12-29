// Deterministic two-squad strategy simulation. Every peer and the replay
// viewer use this exact integer step. Only canonical state goes on the wire.
namespace strategy;

import std;
import binary;
import server.navigation;
import server.lockstep;

const GAME: u32 = 0x31535452;
const HZ: i64 = 20;
const PLAYERS: i64 = 8;
const GROUPS: i64 = 2 * PLAYERS;
const CAPACITY: i64 = 8192;
const CELLS: i64 = 128 * 128;
const HEADER: i64 = 16 + 2 * GROUPS + 4 * PLAYERS;
const MAX_STATE: i64 = HEADER + 3 * CAPACITY;

struct World {
    count: i64 = 0,
    turn: i64 = 0,
    goals: i64[GROUPS] = [0; GROUPS],
    score: u32[PLAYERS] = [0; PLAYERS],
    units: navigation::Unit[CAPACITY] = [navigation::Unit {}; CAPACITY],
    hp: u8[CAPACITY] = [0; CAPACITY],
}

// Derived fields and temporary work space are never part of a save file.
root struct Map {
    width: i64 = 0,
    blocked: u8[CELLS] = [0; CELLS],
    goals: i64[GROUPS] = [-1; GROUPS],
    fields: i32[GROUPS * CELLS] = [0; GROUPS * CELLS],
    queue: i32[CELLS] = [0; CELLS],
    work: navigation::Cell[CELLS] = [navigation::Cell {}; CELLS],
    occupants: i32[CELLS] = [-1; CELLS],
    damage: u8[CAPACITY] = [0; CAPACITY],
    credit: u8[CAPACITY] = [0; CAPACITY],
}

fn terrain(map: Map&, count: i64) -> bool {
    if count < GROUPS || count > CAPACITY { return false; }
    let width: i64 = if count <= 2048 { 64 } else { 128 };
    if map.width == width { return true; }
    map.width = width;
    map.goals = [-1; GROUPS];
    for cell in width * width {
        let x = cell % width;
        let y = cell / width;
        let barrier = x % 16 == 8 && (y + (x / 16) * 8) % 16 >= 4;
        map.blocked[cell] = if barrier { 1 } else { 0 };
    }
    return true;
}

fn goal(map: const Map&, seed: i64) -> i64 {
    let area = map.width * map.width;
    var at = seed % area;
    if map.blocked[at] != 0 { at = (at + 1) % area; }
    return at;
}

fn init(w: World&, map: Map&, count: i64) -> bool {
    if !terrain(map, count) { return false; }
    w.count = count;
    w.turn = 0;
    w.score = [0; PLAYERS];
    for &g, i in w.goals { g = goal(map, 137 * i + 11); }
    let area = map.width * map.width;
    var n: i64 = 0;
    // An odd stride visits every cell of a power-of-two grid exactly once.
    for i in area {
        let cell = (i * 977 + 53) % area;
        if map.blocked[cell] != 0 { continue; }
        w.units[n] = navigation::Unit { cell, n % GROUPS };
        w.hp[n] = 30;
        n++;
        if n == count { return true; }
    }
    return false;
}

fn put16(out: u8[:], at: i64, value: i64) {
    out[at] = value as! u8;
    out[at + 1] = (value >> 8) as u8;
}

// [schema, turn, count, goals, scores, cell/HP pairs], little endian.
fn save(w: const World&, out: u8[:]) -> i64 {
    let size = HEADER + w.count * 3;
    if w.count < GROUPS || w.count > CAPACITY || out.len < size { return 0; }
    wire::put32(out, 0, GAME);
    lockstep::put_turn(out, 4, w.turn);
    wire::put32(out, 12, w.count as u32);
    for value, i in w.goals { put16(out, 16 + 2 * i, value); }
    for value, i in w.score {
        wire::put32(out, 16 + 2 * GROUPS + 4 * i, value);
    }
    for i in w.count {
        let at = HEADER + i * 3;
        put16(out, at, w.units[i].cell);
        out[at + 2] = w.hp[i];
    }
    return size;
}

fn load(w: World&, map: Map&, data: const u8[:]) -> bool {
    if data.len < HEADER || binary::u32le(data, 0) != GAME { return false; }
    let n: i64 = binary::u32le(data, 12);
    let turn = binary::u64le(data, 4) as! i64;
    if turn < 0 || data.len != HEADER + 3 * n || !terrain(map, n) { return false; }
    let area = map.width * map.width;
    // Validate the entire checkpoint before replacing the current world.
    for i in GROUPS {
        let cell = binary::u16le(data, 16 + 2 * i);
        if cell >= area || map.blocked[cell] != 0 { return false; }
    }
    for &cell in map.occupants[..area] { cell = -1; }
    for i in n {
        let at = HEADER + 3 * i;
        let cell = binary::u16le(data, at);
        if cell >= area ||
            map.blocked[cell] != 0 ||
            map.occupants[cell] >= 0 ||
            data[at + 2] == 0 ||
            data[at + 2] > 30 { return false; }
        map.occupants[cell] = i as i32;
    }
    w.count = n;
    w.turn = turn;
    for &value, i in w.goals {
        value = binary::u16le(data, 16 + 2 * i);
    }
    for &value, i in w.score {
        value = binary::u32le(data, 16 + 2 * GROUPS + 4 * i);
    }
    for i in n {
        w.units[i] = navigation::Unit { binary::u16le(data, HEADER + 3 * i), i % GROUPS };
        w.hp[i] = data[HEADER + 3 * i + 2];
    }
    return true;
}

fn valid(map: const Map&, data: const u8[:]) -> bool {
    if data.len != 3 || data[0] > 1 { return false; }
    let dest = binary::u16le(data, 1);
    return dest < map.width * map.width && map.blocked[dest] == 0;
}

// Adjacent enemies exchange damage simultaneously. Fixed scan order and
// delayed respawn keep target selection independent of collection order.
fn battle(w: World&, map: Map&) {
    let width = map.width;
    let area = width * width;
    for &cell in map.occupants[..area] { cell = -1; }
    for i in w.count {
        map.occupants[w.units[i].cell] = i as i32;
        map.damage[i] = 0;
    }
    let directions: i64[4] = [-1, 1, -width, width];
    for i in w.count {
        let cell = w.units[i].cell;
        for offset in 4 {
            let dir = directions[(i + offset + (w.turn & 3)) & 3];
            if (dir == -1 && cell % width == 0) || (dir == 1 && cell % width == width - 1) { continue; }
            let at = cell + dir;
            if at < 0 || at >= area { continue; }
            let target: i64 = map.occupants[at];
            if target < 0 || target % PLAYERS == i % PLAYERS { continue; }
            map.damage[target]++;
            map.credit[target] = (i % PLAYERS) as u8;
            break;
        }
    }
    for i in w.count {
        if map.damage[i] < w.hp[i] {
            w.hp[i] -= map.damage[i];
            continue;
        }
        w.score[map.credit[i]]++;
        map.occupants[w.units[i].cell] = -1;
        var cell = (i * 449 + 31 * (w.turn % area)) % area;
        while map.blocked[cell] != 0 || map.occupants[cell] >= 0 { cell = (cell + 1) % area; }
        w.units[i].cell = cell;
        map.occupants[cell] = i as i32;
        w.hp[i] = 30;
    }
}

fn step(w: World&, map: Map&, t: const lockstep::Turn&) -> i64 {
    if t.players != PLAYERS ||
        w.turn == lockstep::MAX_TURN ||
        t.number != w.turn + 1 ||
        !terrain(map, w.count) { return -1; }
    for i in PLAYERS {
        let data = t.commands[i].data[..];
        if data.len != 0 && !valid(map, data) { return -1; }
    }
    for i in PLAYERS {
        let data = t.commands[i].data[..];
        if data.len > 0 {
            w.goals[i + data[0] * PLAYERS] = binary::u16le(data, 1);
        }
    }
    let width = map.width;
    let area = width * width;
    for target, g in w.goals {
        if map.goals[g] == target { continue; }
        if !navigation::field(
            width,
            width,
            map.blocked[..area],
            target,
            map.fields[g * area..(g + 1) * area],
            map.queue[..]
        ) { return -1; }
        map.goals[g] = target;
    }
    let moved = navigation::step(
        width,
        width,
        map.blocked[..area],
        map.fields[..GROUPS * area],
        w.units[..w.count],
        map.work[..],
        t.number
    );
    if moved < 0 { return -1; }
    w.turn = t.number;
    battle(w, map);
    return moved;
}
