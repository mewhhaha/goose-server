import server.lag;
import math;

fn rewind() {
    var samples: history::Sample<lag::Frame>[2] = default<history::Sample<lag::Frame>[2]>();
    var frames = history::track(samples[..]);
    var now = lag::Frame {};
    let origin = fps::eye(fps::Vec {});
    let aim = fps::Vec { 1, 0, 0 };
    now.targets[0] = lag::Target { 1, fps::Vec {} };
    now.targets[31] = lag::Target { 2, fps::Vec { 2000, 0, 0 } };
    now.targets[2] = lag::Target { 3, fps::Vec { 4000, 0, 0 } };
    assert(history::record(frames, 10, now));
    now.targets[31].feet.y = 2000;
    assert(history::record(frames, 13, now));
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 5000.0) == 31);
    assert(lag::trace(frames, 11, now, 0, origin, aim, [], 5000.0) == -1);
    assert(lag::trace(frames, 13, now, 0, origin, aim, [], 5000.0) == 2);
    assert(lag::trace(frames, 14, now, 0, origin, aim, [], 5000.0) == -1);
    assert(lag::trace(frames, 10, now, -1, origin, aim, [], 5000.0) == -1);
    assert(lag::trace(frames, 10, now, 64, origin, aim, [], 5000.0) == -1);
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 1699.0) == -1);
    let cover = fps::Box { fps::Vec { 1700, -50, 0 }, fps::Vec { 1701, 50, 3000 } };
    let walls: fps::Box[1] = [cover];
    assert(lag::trace(frames, 10, now, 0, origin, aim, walls[..], 5000.0) == -1);
    // Both a respawn and a disconnect invalidate a past target.
    now.targets[31].life = 4;
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 5000.0) == 2);
    now.targets[2].life = 0;
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 5000.0) == -1);
    now.targets[2].life = 3;
    now.targets[0].life = 5;
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 5000.0) == -1);
    now.targets[0].life = 1;
    assert(history::record(frames, 14, now));
    assert(lag::trace(frames, 10, now, 0, origin, aim, [], 5000.0) == -1);
}

fn playback() {
    var samples: history::Sample<lag::Frame>[3] = default<history::Sample<lag::Frame>[3]>();
    var frames = history::track(samples[..]);
    var now = lag::Frame {};
    now.targets[7] = lag::Target { 42, fps::Vec { -1, 0, 10 } };
    assert(history::record(frames, 100, now));
    now.targets[7].feet = fps::Vec { 0, 1, 15 };
    now.targets[8] = lag::Target { 1, fps::Vec { 1, 2, 3 } };
    assert(history::record(frames, 103, now));
    let mid = lag::sample(frames, 101.5, 7, 3);
    assert(mid.life == 42 && mid.feet.x == -1 && mid.feet.y == 1 && mid.feet.z == 13);
    assert(lag::sample(frames, 101.0, 7, 3).feet.z == 12);
    assert(lag::sample(frames, 101.0, 7, 2).life == 0);
    assert(lag::sample(frames, 102.5, 8, 3).life == 0);
    assert(lag::sample(frames, 103.0, 8, 0).life == 1);
    assert(lag::sample(frames, 103.1, 7, 3).life == 0);
    assert(lag::sample(frames, 99.9, 7, 3).life == 0);
    assert(lag::sample(frames, 100.0, 7, 0).life == 42);
    assert(lag::sample(frames, 100.0, 7, -1).life == 0);
    assert(lag::sample(frames, 100.0, -1, 3).life == 0);
    assert(lag::sample(frames, 100.0, 64, 3).life == 0);
    assert(lag::sample(frames, NAN, 7, 3).life == 0);
    assert(lag::sample(frames, INF, 7, 3).life == 0);
    assert(lag::sample(frames, -1.0, 7, 3).life == 0);
    now.targets[7].life = 43;
    now.targets[8].life = 0;
    assert(history::record(frames, 104, now));
    assert(lag::sample(frames, 103.5, 7, 3).life == 0);
    assert(lag::sample(frames, 103.5, 8, 3).life == 0);
    assert(lag::sample(frames, 104.0, 8, 3).feet.x == 0);
    assert(lag::sample(frames, 104.0, 7, 3).life == 43);
}

fn upper_slots() {
    var samples: history::Sample<lag::Frame>[2] = default<history::Sample<lag::Frame>[2]>();
    var frames = history::track(samples[..]);
    var now = lag::Frame {};
    for &actor, i in now.targets {
        actor = lag::Target { 1, fps::Vec { 4000, i * 1000, 0 } };
    }
    now.targets[32].feet = fps::Vec {};
    now.targets[63].feet = fps::Vec { 2000, 0, 0 };
    assert(history::record(frames, 1, now));
    let eye = fps::eye(now.targets[32].feet);
    let other = fps::eye(now.targets[63].feet);
    let forward = fps::Vec { 1, 0, 0 };
    let back = fps::Vec { -1, 0, 0 };
    assert(lag::trace(frames, 1, now, 32, eye, forward, [], 5000.0) == 63);
    assert(lag::trace(frames, 1, now, 63, other, back, [], 5000.0) == 32);
    now.targets[63].feet.y = 1000;
    assert(history::record(frames, 3, now));
    let mid = lag::sample(frames, 2.0, 63, 2);
    assert(mid.life == 1 && mid.feet.y == 500);
    assert(lag::trace(frames, 3, now, 32, eye, forward, [], 5000.0) == 0);
    assert(lag::trace(frames, 1, now, 32, eye, forward, [], 5000.0) == 63);
    now.targets[63].life++;
    assert(lag::trace(frames, 1, now, 32, eye, forward, [], 5000.0) == 0);
    assert(lag::trace(frames, 1, now, 63, other, back, [], 5000.0) == -1);
}

fn skipped() {
    var storage: history::Sample<i64>[16] = [history::Sample<i64> {}; 16];
    var turns = history::track(storage[..]);
    for i in 12 {
        assert(history::record(turns, 89 + i, i + 1));
    }
    assert(lag::turn_age(turns, 100, 92, 12) == 8);
    assert(lag::turn_age(turns, 100, 101, 12) == -1);
    // No poses exist in ticks 101..120. In particular a view eight ticks
    // old must not map to turn five (which is now 28 ticks old).
    assert(history::record(turns, 121, 13));
    assert(lag::turn_age(turns, 121, 113, 12) == -1);
    assert(lag::turn_age(turns, 121, 99, 12) == -1);
    assert(lag::turn_age(turns, 121, 121, 12) == 0);
    assert(history::record(turns, 124, 14));
    assert(lag::turn_age(turns, 124, 121, 12) == 1);
    assert(lag::turn_age(turns, 124, 122, 12) == -1);
    for i in 12 {
        assert(history::record(turns, 125 + i, 15 + i));
    }
    assert(lag::turn_age(turns, 136, 99, 12) == 12);
    assert(lag::turn_age(turns, 136, 99, 0) == 0);
}

fn main() {
    skipped();
    rewind();
    playback();
    upper_slots();
    print("lag tests passed");
}
