import std;
import server.navigation;

namespace nav = navigation;

fn touches(a: i64, b: i64, width: i64) -> bool {
    return abs(a % width - b % width) + abs(a / width - b / width) == 1;
}

// Independent shortest-path oracle. Repeatedly relax every pair instead
// of using a queue, the production neighbor function, or a distance field.
fn reference(blocked: const u8[:], goal: i64, distances: i64[:]) {
    for &d in distances { d = -1; }
    distances[goal] = 0;
    for _pass in blocked.len {
        var changed = false;
        for i in blocked.len {
            if blocked[i] != 0 { continue; }
            for j in blocked.len {
                if distances[j] < 0 || !touches(i, j, 3) { continue; }
                if distances[i] < 0 || distances[i] > distances[j] + 1 {
                    distances[i] = distances[j] + 1;
                    changed = true;
                }
            }
        }
        if !changed { break; }
    }
}

fn exhaustive() {
    var blocked: u8[9] = [0; 9];
    var distance: i32[9] = [0; 9];
    var queue: i32[9] = [0; 9];
    var expected: i64[9] = [0; 9];
    var scratch: nav::Cell[9] = [nav::Cell {}; 9];
    var unit: nav::Unit[1] = [nav::Unit {}];
    for mask in 512 {
        for i in 9 {
            blocked[i] = ((mask >> i) & 1) as u8;
        }
        for goal in 9 {
            let ok = nav::field(3, 3, blocked[..], goal, distance[..], queue[..]);
            assert(ok == (blocked[goal] == 0));
            if !ok { continue; }
            reference(blocked[..], goal, expected[..]);
            for i in 9 {
                assert(distance[i] == expected[i]);
                if blocked[i] != 0 { continue; }
                unit[0].cell = i;
                let moved = nav::step(3, 3, blocked[..], distance[..], unit[..], scratch[..], mask);
                let to = unit[0].cell;
                if expected[i] <= 0 {
                    assert(moved == 0 && to == i);
                } else {
                    assert(moved == 1 && touches(to, i, 3) && expected[to] == expected[i] - 1);
                }
            }
        }
    }
}

fn invalid_inputs() {
    let blocked: u8[6] = [0, 0, 255, 0, 0, 0];
    var f: i32[6] = [8; 6];
    var q: i32[6] = [7; 6];
    let bad: i64[2] = [0, 2];
    assert(!nav::field_many(3, 2, blocked[..], bad[..], f[..], q[..]));
    assert(!nav::field_many(3, 2, blocked[..], bad[..0], f[..], q[..]));
    assert(!nav::field(3, 2, blocked[..], -1, f[..], q[..]));
    assert(!nav::field(3, 2, blocked[..], 6, f[..], q[..]));
    assert(!nav::field(0x7fffffffffffffff, 2, blocked[..], 0, f[..], q[..]));
    assert(!nav::field(3, 0, blocked[..], 0, f[..], q[..]));
    assert(!nav::field(3, 2, blocked[..], 0, f[..5], q[..]));
    assert(!nav::field(3, 2, blocked[..], 0, f[..], q[..5]));
    for i in 6 { assert(f[i] == 8 && q[i] == 7); }
    let goals: i64[3] = [0, 0, 5];
    assert(nav::field_many(3, 2, blocked[..], goals[..], f[..], q[..]));
    let expected: i32[6] = [0, 1, -1, 1, 1, 0];
    assert(f[..] == expected[..]);
    var units: nav::Unit[2] = [nav::Unit { 1, 0 }, nav::Unit { 1, 0 }];
    var s: nav::Cell[6] = [nav::Cell {}; 6];
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == -1);
    units[1].cell = 2;
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == -1);
    units[1].cell = 6;
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == -1);
    units[1] = nav::Unit { 4, 1 };
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == -1);
    units[1].group = -2;
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == -1);
    units[1] = nav::Unit {};
    assert(nav::step(3, 0, blocked[..], f[..], units[..], s[..], 1) == -1);
    assert(nav::step(3, 2, blocked[..], f[..5], units[..], s[..], 1) == -1);
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..5], 1) == -1);
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], -1) == -1);
    assert(units[0].cell == 1);
    assert(nav::step(3, 2, blocked[..], f[..], units[..], s[..], 1) == 1);
    assert(units[0].cell == 0 && units[1].cell == -1);
}

fn contested() {
    let map: u8[9] = [0; 9];
    var f: i32[9] = [0; 9];
    var q: i32[9] = [0; 9];
    var s: nav::Cell[9] = [nav::Cell {}; 9];
    assert(nav::field(3, 3, map[..], 4, f[..], q[..]));
    let start: i64[4] = [5, 7, 3, 1];
    var units: nav::Unit[4] = [nav::Unit {}; 4];
    var wins: i64[4] = [0; 4];
    for turn in 4 {
        for i in 4 { units[i].cell = start[i]; }
        assert(nav::step(3, 3, map[..], f[..], units[..], s[..], turn) == 1);
        for i in 4 {
            if units[i].cell == 4 { wins[i]++; }
            else {
                assert(units[i].cell == start[i]);
            }
        }
        assert(nav::step(3, 3, map[..], f[..], units[..], s[..], turn + 1) == 0);
    }
    for n in wins { assert(n == 1); }
}

fn passing() {
    let map: u8[15] = [0; 15];
    var f: i32[16] = [0; 16];
    var q: i32[15] = [0; 15];
    var s: nav::Cell[15] = [nav::Cell {}; 15];
    var pair: nav::Unit[2] = [nav::Unit { 0, 0 }, nav::Unit { 1, 1 }];
    // Neither unit can pass in this narrow corridor.
    assert(nav::field(2, 1, map[..2], 1, f[..2], q[..]));
    assert(nav::field(2, 1, map[..2], 0, f[2..4], q[..]));
    assert(nav::step(2, 1, map[..2], f[..4], pair[..], s[..], 0) == 0);
    assert(pair[0].cell == 0 && pair[1].cell == 1);
    // A passing bay lets them trade places without an edge crossing.
    assert(nav::field(2, 2, map[..4], 1, f[..4], q[..]));
    assert(nav::field(2, 2, map[..4], 0, f[4..8], q[..]));
    for turn in 3 {
        assert(nav::step(2, 2, map[..4], f[..8], pair[..], s[..], turn) > 0);
        assert(pair[0].cell != pair[1].cell);
        if turn == 0 {
            assert(pair[0].cell >= 2 || pair[1].cell >= 2);
        }
    }
    assert(pair[0].cell == 1 && pair[1].cell == 0);
    // A held unit is stationary, even if a field passes through its cell.
    pair = [nav::Unit { 5, 0 }, nav::Unit { 7, -1 }];
    assert(nav::field(5, 3, map[..], 9, f[..15], q[..]));
    for turn in 6 {
        let last = pair[0].cell;
        assert(nav::step(5, 3, map[..], f[..15], pair[..], s[..], turn) == 1);
        assert(touches(last, pair[0].cell, 5) && pair[0].cell != 7 && pair[1].cell == 7);
    }
    assert(pair[0].cell == 9);
    // A full board still allows a safe rotation in either direction.
    var units: nav::Unit[4] = [nav::Unit {}; 4];
    let goals: i64[8] = [
        1, 3, 0, 2, 2, 0, 3, 1
    ];
    for direction in 2 {
        for i in 4 {
            units[i] = nav::Unit { i, i };
            let goal = goals[direction * 4 + i];
            assert(nav::field(2, 2, map[..4], goal, f[i * 4..i * 4 + 4], q[..]));
        }
        assert(nav::step(2, 2, map[..4], f[..], units[..], s[..], 0) == 4);
        for i in 4 {
            assert(units[i].cell == goals[direction * 4 + i]);
        }
    }
}

fn convoy() {
    let map: u8[4096] = [0; 4096];
    var f: i32[4096] = [0; 4096];
    var q: i32[4096] = [0; 4096];
    var s: nav::Cell[4096] = [nav::Cell {}; 4096];
    var units: nav::Unit[4095] = [nav::Unit {}; 4095];
    for i in units.len { units[i].cell = i; }
    assert(nav::field(1, 4096, map[..], 4095, f[..], q[..]));
    assert(nav::step(1, 4096, map[..], f[..], units[..], s[..], 0x7fffffffffffffff) == 4095);
    for u, i in units { assert(u.cell == i + 1); }
}

// Two armies attempt to cross a completely full 64-by-64 board. Rebuild
// the same turn from the previous positions, reversing storage order and
// reusing dirty scratch. No unit may overlap, jump or trade an edge.
fn battle() {
    let map: u8[4096] = [0; 4096];
    var f: i32[8192] = [0; 8192];
    var q: i32[4096] = [0; 4096];
    var s: nav::Cell[4096] = [nav::Cell {}; 4096];
    var units: nav::Unit[4096] = [nav::Unit {}; 4096];
    var replay: nav::Unit[4096] = [nav::Unit {}; 4096];
    var old: i64[4096] = [0; 4096];
    var edges: i64[4096] = [0; 4096];
    var used: bool[4096] = [false; 4096];
    var goals: i64[64] = [0; 64];
    for team in 2 {
        for y in 64 {
            goals[y] = y * 64 + (1 - team) * 63;
        }
        let out = f[team * 4096..team * 4096 + 4096];
        assert(nav::field_many(64, 64, map[..], goals[..], out, q[..]));
    }
    for i in units.len {
        units[i] = nav::Unit { i, i % 64 / 32 };
    }
    for turn in 160 {
        for i in units.len {
            old[i] = units[i].cell;
            replay[4095 - i] = units[i];
            used[i] = false;
        }
        let moved = nav::step(64, 64, map[..], f[..], units[..], s[..], turn);
        assert(nav::step(64, 64, map[..], f[..], replay[..], s[..], turn) == moved);
        var changes: i64 = 0;
        for u, i in units {
            assert(replay[4095 - i].cell == u.cell && u.group == i % 64 / 32);
            assert(u.cell >= 0 && u.cell < 4096 && !used[u.cell]);
            used[u.cell] = true;
            edges[old[i]] = u.cell;
            if old[i] != u.cell {
                assert(touches(old[i], u.cell, 64));
                changes++;
            }
        }
        assert(changes == moved);
        for dest, from in edges {
            assert(dest == from || edges[dest] != from);
        }
    }
    var crossed: i64 = 0;
    for u in units {
        if u.cell % 64 / 32 != u.group { crossed++; }
    }
    assert(crossed > 3800);
}

fn main() {
    exhaustive();
    invalid_inputs();
    contested();
    passing();
    convoy();
    battle();
    print("navigation tests passed");
}
