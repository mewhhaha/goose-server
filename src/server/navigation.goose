// Integer navigation for a lockstep simulation. Build a reverse distance
// field per distinct order, then move every unit in one simultaneous turn.
namespace navigation;

const EMPTY: i32 = -2;
const HOLD: i32 = -1;
const LIMIT: i64 = 0x7fffffff;

// Cell indices are y * width + x. Group -1 holds its cell, and
// cell -1 removes a unit from the board without changing its array index.
struct Unit {
    cell: i64 = -1,
    group: i64 = 0,
}

// Temporary storage, one entry per map cell. No state persists across turns.
struct Cell {
    group: i32 = EMPTY,
    dest: i32 = -1,
    queue: i32 = 0,
    claimed: bool = false,
}

fn area(width: i64, height: i64) -> i64 {
    if width <= 0 || height <= 0 || width > LIMIT / height { return 0; }
    return width * height;
}

inline fn visit(
    blocked: const u8[:],
    distance: i32[:],
    queue: i32[:],
    tail: i64&,
    at: i64,
    cost: i32
) {
    if blocked[at] != 0 || distance[at] >= 0 { return; }
    distance[at] = cost;
    queue[tail] = at as i32;
    tail++;
}

// Multi-source BFS gives the distance to the nearest goal. All goals must
// be walkable. Duplicate goals are harmless. A failed call writes nothing.
fn field_many(
    width: i64,
    height: i64,
    blocked: const u8[:],
    goals: const i64[:],
    distance: i32[:],
    queue: i32[:]
) -> bool {
    let n = area(width, height);
    if n == 0 ||
        blocked.len != n ||
        distance.len != n ||
        queue.len < n ||
        goals.len == 0 {
        return false;
    }
    for goal in goals {
        if goal < 0 || goal >= n || blocked[goal] != 0 { return false; }
    }
    for &d in distance { d = -1; }
    var tail: i64 = 0;
    for goal in goals {
        visit(blocked, distance, queue, tail, goal, 0);
    }
    var head: i64 = 0;
    while head < tail {
        let at: i64 = queue[head];
        head++;
        let cost: i32 = distance[at] + 1;
        let x = at % width;
        if x > 0 {
            visit(blocked, distance, queue, tail, at - 1, cost);
        }
        if x + 1 < width {
            visit(blocked, distance, queue, tail, at + 1, cost);
        }
        if at >= width {
            visit(blocked, distance, queue, tail, at - width, cost);
        }
        if at + width < n {
            visit(blocked, distance, queue, tail, at + width, cost);
        }
    }
    return true;
}

fn field(
    width: i64,
    height: i64,
    blocked: const u8[:],
    goal: i64,
    distance: i32[:],
    queue: i32[:]
) -> bool {
    let goals: i64[1] = [goal];
    return field_many(width, height, blocked, goals[..], distance, queue);
}

struct Board {
    width: i64,
    n: i64,
    blocked: const u8[:],
    distance: const i32[:],
    cells: Cell[:],
    start: i64,
    phase: i64,
}

// Rotate both the first cell visited and the first direction considered.
// Neither the order of the unit array nor a host clock decides a contest.
inline fn order(b: const Board&, i: i64) -> i64 {
    let sum = b.start + i;
    let cell = if sum < b.n { sum } else { sum - b.n };
    return if (b.phase & 1) == 0 { cell } else { b.n - 1 - cell };
}

// East, south, west, north. Edges never wrap into the next row.
inline fn adjacent(b: const Board&, at: i64, direction: i64) -> i64 {
    match direction {
        0 => if at % b.width + 1 < b.width { at + 1 } else { -1 },
        1 => if at + b.width < b.n { at + b.width } else { -1 },
        2 => if at % b.width > 0 { at - 1 } else { -1 },
        _ => if at >= b.width { at - b.width } else { -1 },
    }
}

inline fn vacant(b: const Board&, at: i64) -> bool {
    return at >= 0 &&
        b.blocked[at] == 0 &&
        !b.cells[at].claimed &&
        (b.cells[at].group == EMPTY || b.cells[at].dest >= 0);
}

inline fn waiting(b: const Board&, at: i64) -> bool {
    return at >= 0 && b.cells[at].group >= 0 && b.cells[at].dest < 0;
}

inline fn downhill(b: const Board&, from: i64, to: i64) -> bool {
    let base = b.cells[from].group * b.n;
    return b.distance[base + to] == b.distance[base + from] - 1;
}

inline fn plan(b: Board&, from: i64, to: i64) {
    b.cells[from].dest = to as i32;
    b.cells[to].claimed = true;
}

// Prefer a route with somewhere to go next. This keeps a unit passing a
// stationary obstacle from immediately returning to the blocked approach.
fn onward(b: const Board&, base: i64, at: i64) -> bool {
    let cost = b.distance[base + at];
    if cost <= 1 { return true; }
    for d in 4 {
        let next = adjacent(b, at, d);
        if next >= 0 && b.cells[next].group != HOLD && b.distance[base + next] == cost - 1 {
            return true;
        }
    }
    return false;
}

// Pull moves from vacancies back through the waiting lines. Each assignment
// creates one new vacancy at a previously occupied cell and moves one unit.
// Thus the queue never exceeds n, even for a convoy crossing the entire map.
fn fill(b: Board&, prefer_clear: bool) -> bool {
    var tail: i64 = 0;
    for i in b.n {
        let at = order(b, i);
        if vacant(b, at) {
            b.cells[tail].queue = at as i32;
            tail++;
        }
    }
    var deferred = false;
    var head: i64 = 0;
    while head < tail {
        let to: i64 = b.cells[head].queue;
        head++;
        for i in 4 {
            let from = adjacent(b, to, (b.phase + to + i) & 3);
            if !waiting(b, from) || !downhill(b, from, to) { continue; }
            if prefer_clear && !onward(b, b.cells[from].group * b.n, to) {
                deferred = true;
                continue;
            }
            plan(b, from, to);
            b.cells[tail].queue = from as i32;
            tail++;
            break;
        }
    }
    return deferred;
}

inline fn gain(b: const Board&, from: i64, to: i64) -> i64 {
    let base = b.cells[from].group * b.n;
    let old: i64 = b.distance[base + from];
    let next: i64 = b.distance[base + to];
    return if next >= 0 { old - next } else { -4 };
}

// A four-way rotation is safe, even on a full map. Allow sideways moves
// to pass oncoming traffic if the total remaining route gets shorter.
// A two-way swap would cross an occupied edge.
fn rotate(b: Board&, a: i64) -> bool {
    if a % b.width + 1 >= b.width || a + b.width >= b.n { return false; }
    let east = a + 1;
    let south = a + b.width;
    let corner = south + 1;
    if !waiting(b, east) || !waiting(b, south) || !waiting(b, corner) { return false; }
    for pass in 2 {
        let first = if pass == 0 { east } else { south };
        let last = if pass == 0 { south } else { east };
        let progress = gain(b, a, first) + gain(b, first, corner) +
            gain(b, corner, last) + gain(b, last, a);
        if progress > 0 {
            plan(b, a, first);
            plan(b, first, corner);
            plan(b, corner, last);
            plan(b, last, a);
            return true;
        }
    }
    return false;
}

// A unit can yield its place to oncoming traffic. Around a stationary
// blocker, require a clear three-cell bypass and a clear exit past it.
// Do not take a step away from a goal solely because it is occupied.
fn sidestep(b: Board&, a: i64) -> bool {
    let base = b.cells[a].group * b.n;
    let cost = b.distance[base + a];
    for i in 4 {
        let dir = (b.phase + a + i) & 3;
        let other = adjacent(b, a, dir);
        if other < 0 || !downhill(b, a, other) { continue; }
        let head_on = waiting(b, other) && downhill(b, other, a);
        for choice in 2 {
            let side = (dir + 1 + choice * 2) & 3;
            let bay = adjacent(b, a, side);
            if !vacant(b, bay) { continue; }
            if head_on {
                plan(b, a, bay);
                plan(b, other, a);
                return true;
            }
            // A broad order can have many adjacent equal-cost lanes.
            // Spread into the next lane when it has room to advance.
            let mid = adjacent(b, other, side);
            if b.distance[base + bay] == cost &&
                vacant(b, mid) &&
                b.distance[base + mid] == cost - 1 {
                plan(b, a, bay);
                return true;
            }
            if b.cells[other].group != HOLD || cost < 2 { continue; }
            let beyond = adjacent(b, other, dir);
            if !vacant(b, beyond) || b.distance[base + beyond] != cost - 2 { continue; }
            let end = adjacent(b, beyond, side);
            if !vacant(b, mid) || !vacant(b, end) { continue; }
            if b.distance[base + mid] >= b.distance[base + bay] ||
                b.distance[base + end] >= b.distance[base + mid] { continue; }
            plan(b, a, bay);
            return true;
        }
    }
    return false;
}

// Read the initial occupancy before deciding any moves. Rebuild all
// disposable scratch state each turn, including after a replay or restore.
// The return value is the number moved, or -1 on invalid input. In the
// latter case every unit remains unchanged.
fn step(
    width: i64,
    height: i64,
    blocked: const u8[:],
    distances: const i32[:],
    units: Unit[:],
    scratch: Cell[:],
    turn: i64
) -> i64 {
    let n = area(width, height);
    if n == 0 ||
        blocked.len != n ||
        scratch.len < n ||
        distances.len % n != 0 ||
        turn < 0 {
        return -1;
    }
    let groups = distances.len / n;
    if groups > LIMIT { return -1; }
    for i in n { scratch[i] = Cell {}; }
    var fixed = false;
    var active: i64 = 0;
    for u in units {
        let at = u.cell;
        if at == -1 { continue; }
        if at < 0 || at >= n || blocked[at] != 0 || scratch[at].group != EMPTY { return -1; }
        if u.group < -1 || u.group >= groups { return -1; }
        if u.group == -1 || distances[u.group * n + at] <= 0 {
            scratch[at].group = HOLD;
            fixed = true;
        } else {
            scratch[at].group = u.group as i32;
            active++;
        }
    }
    if active == 0 { return 0; }
    var b = Board { width, n, blocked, distances, scratch[..n], turn % n, turn & 3 };
    if fill(b, fixed) { let _ = fill(b, false); }
    var opened = false;
    for i in n {
        let at = order(b, i);
        if !waiting(b, at) || rotate(b, at) { continue; }
        if sidestep(b, at) { opened = true; }
    }
    if opened { let _ = fill(b, false); }
    var moved: i64 = 0;
    for &u in units {
        if u.cell >= 0 && scratch[u.cell].dest >= 0 {
            u.cell = scratch[u.cell].dest;
            moved++;
        }
    }
    return moved;
}
