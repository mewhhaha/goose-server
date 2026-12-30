import std;
import math;
import server.visibility;

fn check(viewer: fps::Vec, target: fps::Vec, walls: const fps::Box[:], range: f64) -> bool {
    let a = visibility::prepare(viewer, walls);
    let b = visibility::prepare(target, walls);
    let seen = visibility::sees(a, b, walls, range);
    // The direct test traces up to seven rays against the entire wall list.
    assert(seen == visibility::body(fps::eye(viewer), target, walls, range));
    return seen;
}

fn edge_cases() {
    let a = fps::Vec {};
    let b = fps::Vec { 2000, 0, 700 };
    assert(check(a, b, [], 2000.0));
    assert(!check(a, b, [], 1999.0));
    assert(!check(a, b, [], 0.0));
    assert(!check(a, b, [], INF));
    assert(!check(a, b, [], NAN));
    let eye = visibility::prepare(a, []);
    let high = visibility::prepare(fps::Vec { 0, 0, 0x7fffffffffffffff }, []);
    assert(!visibility::sees(high, eye, [], 1.0));
    let missing = visibility::View {};
    assert(!visibility::sees(missing, eye, [], 1.0));

    // Only the last wall obstructs the target. Cover the high bit of the
    // mask, an empty candidate set and the fallback for larger maps.
    let far = fps::Box { fps::Vec { -20, -20, -20 }, fps::Vec { -10, -10, -10 } };
    var walls: fps::Box[65] = [far; 65];
    let blocker = fps::Box { fps::Vec { 1000, -150, 0 }, fps::Vec { 1010, 150, 4000 } };
    walls[64] = blocker;
    assert(check(a, b, walls[..64], 3000.0));
    assert(!check(a, b, walls[..], 3000.0));
    walls[63] = blocker;
    assert(!check(a, b, walls[..64], 3000.0));
    walls[63].hi.y = 149;
    assert(check(a, b, walls[..64], 3000.0));
    assert(!visibility::sees(eye, eye, walls[..], 3000.0));

    // The eye lies exactly on a corner. An inclusive plane must block
    // every ray even when the target is strictly outside on all axes.
    walls[0] = fps::Box { fps::Vec { -1, -1, 1500 }, fps::Vec { 0, 0, 1600 } };
    assert(!check(a, b, walls[..1], 3000.0));
    walls[0].hi.z--;
    assert(check(a, b, walls[..1], 3000.0));
    let edge = visibility::EDGE;
    let near = fps::Vec { edge - 5, edge - 5, edge - 1700 };
    assert(check(near, near, walls[..1], 3000.0));
    assert(!check(near, fps::Vec { edge, edge, edge }, walls[..1], 3000.0));
}

fn position(r: rng&) -> fps::Vec {
    return fps::Vec { rand_range(r, -9000, 18001), rand_range(r, -9000, 18001), rand_int(r, 2001) };
}

fn differential() {
    var r = rng { 291407 };
    var walls: fps::Box[65] = default<fps::Box[65]>();
    let counts: i64[8] = [
        0, 1, 2, 8, 24, 63, 64, 65
    ];
    for pass in 128 {
        let scene = walls[..counts[pass % counts.len]];
        for &wall in scene {
            wall.lo = position(r);
            wall.hi = fps::Vec {
                wall.lo.x + rand_int(r, 3001),
                wall.lo.y + rand_int(r, 3001),
                wall.lo.z + rand_int(r, 3001)
            };
        }
        for _i in 64 {
            let a = position(r);
            let b = position(r);
            let _ = check(a, b, scene, 30000.0);
            let _ = check(b, a, scene, 30000.0);
        }
    }
}

fn main() {
    edge_cases();
    differential();
    var before: u8[8] = [
        8, 9, 10, 11, 12, 13, 14, 15
    ];
    var after: u8[8] = [7; 8];
    let show: bool[3] = [true, false, true];
    assert(!visibility::project(after[..], before[..], -1, show[..]));
    assert(!visibility::project(after[..], before[..], 1, show[..]));
    assert(!visibility::project(after[..7], before[..], 2, show[..]));
    assert(!visibility::project(after[..], before[..], 2, []));
    assert(!visibility::project(after[..], before[..], 8, show[..]));
    assert(after[0] == 7 && after[7] == 7);
    assert(visibility::project(after[..], before[..], 2, show[..]));
    assert(after[..] == "\x08\x09\x0a\x0b\x00\x00\x0e\x0f");
    assert(before[4] == 12 && visibility::project(before[..], before[..], 2, show[..]));
    assert(before[..] == after[..]);

    let eye = fps::Vec { 0, 0, 1600 };
    let target = fps::Vec { 2000, 0, 0 };
    var walls: fps::Box[1] = [
        fps::Box { fps::Vec { 1000, -1000, 0 }, fps::Vec { 1020, 1000, 2000 } }
    ];
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    assert(!visibility::body(eye, target, walls[..], 3000.0));
    assert(visibility::body(eye, target, [], 3000.0));
    assert(!visibility::body(eye, target, [], 2000.0));
    walls[0].hi.z = 1400;
    assert(visibility::body(eye, target, walls[..], 3000.0));
    walls[0].hi.z = 2000;
    walls[0].hi.y = 35;
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    assert(visibility::body(eye, target, walls[..], 3000.0));
    walls[0].lo.x = 2000;
    walls[0].hi.x = 3000;
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    walls[0].lo.x = 2001;
    assert(visibility::clear_segment(eye, fps::eye(target), walls[..]));
    print("visibility tests passed");
}
