// Isolate 64-player line of sight from simulation and packet processing.
// Alternate which path goes first. Include view preparation in the timings
// and compare every observer's 64-bit visibility result on every frame.
import os;
import std;
import server.metrics;
import server.visibility;

const COUNT: i64 = 64;
const FRAMES: i64 = 180;

// Four boundary walls, two solid obstructions and two low obstacles.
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

fn direct(feet: const fps::Vec[:], result: u64[:]) {
    for pos, i in feet {
        let eye = fps::eye(pos);
        var bits: u64 = 0;
        for target, j in feet {
            if i != j && visibility::body(eye, target, WALLS[..], 30000.0) {
                bits |= (1 as u64) << j;
            }
        }
        result[i] = bits;
    }
}

fn prepared(feet: const fps::Vec[:], result: u64[:]) {
    var views: visibility::View[COUNT] = [visibility::View {}; COUNT];
    for &view, i in views {
        view = visibility::prepare(feet[i], WALLS[..]);
    }
    for &viewer, i in views {
        var bits: u64 = 0;
        for &target, j in views {
            if i != j && visibility::sees(viewer, target, WALLS[..], 30000.0) {
                bits |= (1 as u64) << j;
            }
        }
        result[i] = bits;
    }
}

fn report(name: const u8[:], timings: const metrics::Series&) {
    var scratch: i64[FRAMES] = [0; FRAMES];
    let stats = metrics::summary(timings, scratch[..]);
    print(
        name,
        " ns p50=",
        stats.p50,
        " p95=",
        stats.p95,
        " p99=",
        stats.p99,
        " max=",
        timings.maximum
    );
}

fn main() {
    var feet: fps::Vec[COUNT] = [fps::Vec {}; COUNT];
    var reference: u64[COUNT] = [0; COUNT];
    var actual: u64[COUNT] = [0; COUNT];
    var a: i64[FRAMES] = [0; FRAMES];
    var b: i64[FRAMES] = [0; FRAMES];
    var baseline = metrics::track(a[..]);
    var optimized = metrics::track(b[..]);
    var visible: i64 = 0;
    assert(clock_ns() > 0);
    for frame in FRAMES {
        for &p, i in feet {
            let sign: i64 = if i % 2 == 0 { 1 } else { -1 };
            p.x = (4200 + i % 7 * 800) * sign;
            p.y = (i / 2 * 800 + frame * 73 * sign + 18000) % 18000 - 9000;
            p.z = if (frame + i) % 4 == 0 { i * 73 % 1200 } else { 0 };
        }
        for pass in 2 {
            if frame % 2 == pass {
                let start = clock_ns();
                direct(feet[..], reference[..]);
                assert(metrics::record(baseline, clock_ns() - start));
            } else {
                let start = clock_ns();
                prepared(feet[..], actual[..]);
                assert(metrics::record(optimized, clock_ns() - start));
            }
        }
        assert(reference[..] == actual[..]);
        for bits in actual { visible += popcount(bits); }
    }
    print("frames=", FRAMES, " pairs=", COUNT * (COUNT - 1) * FRAMES, " visible=", visible);
    report("direct", baseline);
    report("prepared", optimized);
}
