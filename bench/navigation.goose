// Standalone movement benchmark. Alternate orders for two 2,048-unit
// armies crossing a gated map. Measure path rebuilding separately.
import os;
import std;
import server.navigation;

namespace nav = navigation;
const WIDTH: i64 = 128;
const N: i64 = WIDTH * WIDTH;
const COUNT: i64 = 4096;
const PERIOD: i64 = 160;
const TURNS: i64 = 4 * PERIOD;

fn main() {
    var walls: u8[N] = [0; N];
    var fields: i32[2 * N] = [0; 2 * N];
    var queue: i32[N] = [0; N];
    var cells: nav::Cell[N] = [nav::Cell {}; N];
    var units: nav::Unit[COUNT] = [nav::Unit {}; COUNT];
    var goals: i64[WIDTH] = [0; WIDTH];
    var timings: i64[TURNS] = [0; TURNS];
    for y in WIDTH {
        if y % 16 < 8 {
            walls[y * WIDTH + 42] = 1;
            walls[y * WIDTH + 85] = 1;
        }
    }
    for i in COUNT {
        let left = i / 2;
        let cell = left % WIDTH * WIDTH + left / WIDTH;
        units[i] = nav::Unit { if i % 2 == 0 { cell } else { N - 1 - cell }, i % 2 };
    }

    var total: i64 = 0;
    var moved: i64 = 0;
    var building: i64 = 0;
    var crossed: i64 = 0;
    for turn in TURNS {
        if turn % PERIOD == 0 {
            let start = clock_ns();
            for team in 2 {
                let col = if (turn / PERIOD + team) % 2 == 0 { WIDTH - 1 } else { 0 };
                for y in WIDTH { goals[y] = y * WIDTH + col; }
                let f = fields[team * N..team * N + N];
                assert(nav::field_many(WIDTH, WIDTH, walls[..], goals[..], f, queue[..]));
            }
            building += clock_ns() - start;
        }
        let start = clock_ns();
        let changed = nav::step(WIDTH, WIDTH, walls[..], fields[..], units[..], cells[..], turn);
        timings[turn] = clock_ns() - start;
        assert(changed >= 0);
        total += timings[turn];
        moved += changed;
        if turn == PERIOD - 1 {
            for u in units {
                if u.cell % WIDTH / (WIDTH / 2) != u.group { crossed++; }
            }
        }
    }
    assert(total > 0 && building > 0);
    sort(timings[..]);
    print(
        "map=128x128 units=",
        COUNT,
        " turns=",
        TURNS,
        " moves=",
        moved,
        " crossed_first=",
        crossed
    );
    print(
        "step_ns mean=",
        total / TURNS,
        " median=",
        timings[TURNS / 2],
        " p95=",
        timings[(95 * TURNS - 1) / 100],
        " max=",
        timings[TURNS - 1]
    );
    print("field_ns mean=", building / (2 * TURNS / PERIOD));
}
