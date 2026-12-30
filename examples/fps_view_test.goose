import std;
import fps_view;

namespace sim = shooter;
namespace view = fpsview;

fn projection_limits() {
    var w = sim::World {};
    for i in [0, 63] {
        let a .= w.actors[i];
        sim::spawn(a, i);
        a.online = true;
        a.life = 0xffffffff;
        a.score = 0xffffffff;
    }
    // Both eyes see over the low cover, even at full arena height.
    w.actors[0].body.pos = fps::Vec { -9700, -9700, 0 };
    w.actors[63].body.pos = fps::Vec { 9700, 9700, 6000 };
    var views: visibility::View[sim::PLAYERS] = [visibility::View {}; sim::PLAYERS];
    var raw: u8[view::SIZE] = [0; view::SIZE];
    var out: u8[view::SIZE] = [213; view::SIZE];
    view::prepare(w, raw[..], sim::PLAYERS, views[..]);
    for id in [-1, 1, 64, 0x7fffffffffffffff] {
        assert(view::project(w, views[..], id, raw[..], out[..]) == -1);
    }
    assert(view::project(w, views[..63], 63, raw[..], out[..]) == -1);
    assert(view::project(w, views[..], 63, raw[..view::SIZE - 1], out[..]) == -1);
    assert(view::project(w, views[..], 63, raw[..], out[..view::SIZE - 1]) == -1);
    for byte in out { assert(byte == 213); }
    assert(view::project(w, views[..], 0, raw[..], out[..]) == 0);
    assert(out[..] == raw[..]);
    // A disconnected player's stale bytes and cached pose cannot leak.
    w.actors[63].online = false;
    assert(view::project(w, views[..], 0, raw[..], out[..]) == 0);
    let end = view::SIZE - view::STRIDE;
    assert(out[..end] == raw[..end]);
    assert(raw[end] == 255);
    for byte in out[end..] { assert(byte == 0); }
}

// Check each recipient's bytes against the original full ray tests and
// per-record copies, including changes in occupancy between snapshots.
fn reference_frames() {
    var r = rng { 291407 };
    var w = sim::World {};
    var views: visibility::View[sim::PLAYERS] = [visibility::View {}; sim::PLAYERS];
    var raw: u8[view::SIZE] = [0; view::SIZE];
    var actual: u8[view::SIZE] = [0; view::SIZE];
    var expected: u8[view::SIZE] = [0; view::SIZE];
    for slots in [1, 8, 16, 63, 64] {
        let n = view::size(slots);
        for frame in 8 {
            w.turn++;
            for &a, i in w.actors[..slots] {
                sim::spawn(a, i);
                a.score = rand_u64(r) as! u32;
                a.online = i == 0 || i == slots - 1 || rand_int(r, 5) != 0;
                if frame % 2 == 0 {
                    a.body.pos.y = rand_range(r, -9700, 19401);
                } else {
                    a.body.pos = fps::Vec {
                        rand_range(r, -9700, 19401),
                        rand_range(r, -9700, 19401),
                        rand_range(r, 0, 6001)
                    };
                }
            }
            view::prepare(w, raw[..n], slots, views[..slots]);
            for &source, viewer in w.actors[..slots] {
                if !source.online { continue; }
                let eye = fps::eye(source.body.pos);
                var show: bool[sim::PLAYERS] = [false; sim::PLAYERS];
                var hidden: i64 = 0;
                for &target, i in w.actors[..slots] {
                    if !target.online { continue; }
                    show[i] = i == viewer ||
                        visibility::body(eye, target.body.pos, sim::WALLS[..], 30000.0);
                    if !show[i] { hidden++; }
                }
                assert(visibility::project(expected[..n], raw[..n], view::HEADER, show[..slots]));
                assert(view::project(w, views[..slots], viewer, raw[..n], actual[..n]) == hidden);
                assert(actual[..n] == expected[..n]);
            }
        }
    }
}

fn private_snapshots() {
    var w = sim::World {};
    for i in [0, 63] {
        let a .= w.actors[i];
        a.online = true;
        sim::spawn(a, i);
        a.body.pos.y = 5000;
        a.score = 123456;
    }
    var views: visibility::View[sim::PLAYERS] = [visibility::View {}; sim::PLAYERS];
    var raw: u8[view::SIZE] = [0; view::SIZE];
    var left: u8[view::SIZE] = [0; view::SIZE];
    var right: u8[view::SIZE] = [0; view::SIZE];
    view::prepare(w, raw[..], sim::PLAYERS, views[..]);
    assert(view::project(w, views[..], 0, raw[..], left[..]) == 1);
    assert(view::project(w, views[..], 63, raw[..], right[..]) == 1);
    assert(view::project(w, views[..], 1, raw[..], right[..]) == -1);
    for byte in left[view::HEADER + view::STRIDE..] { assert(byte == 0); }
    for byte in right[view::HEADER..view::SIZE - view::STRIDE] { assert(byte == 0); }
    var seen = sim::World {};
    var packet: u8[view::MAX_PACKET] = [0; view::MAX_PACKET];
    var decoded: u8[view::SIZE] = [0; view::SIZE];
    var storage: u8[2 * view::SIZE] = [0; 2 * view::SIZE];
    var entries: delta::Entry[2] = [delta::Entry {}; 2];
    var cache = delta::cache(entries[..], storage[..]);
    let first = delta::encode(packet[..], 10, left[..]);
    let length = view::finish(packet[..], first, w.actors[0], 0);
    assert(view::install(seen, cache, packet[..length], decoded[..], 0, sim::PLAYERS));
    assert(seen.actors[0].score == 123456);
    assert(!seen.actors[63].online && seen.actors[63].score == 0 && seen.actors[63].life == 0);

    // Reveal, then hide again. A different audience's cached image cannot
    // reconstruct a delta even when the frame number happens to match.
    var visible: u8[view::SIZE] = [0; view::SIZE];
    w.actors[0].body.pos.y = 0;
    view::prepare(w, raw[..], sim::PLAYERS, views[..]);
    assert(view::project(w, views[..], 0, raw[..], visible[..]) == 0);
    let n = delta::encode(packet[..], 11, visible[..], 10, left[..]);
    assert(packet[3] == 1 && delta::decode(decoded[..], packet[..n], 10, right[..]) == 0);
    let reveal = view::finish(packet[..], n, w.actors[0], 0);
    assert(view::install(seen, cache, packet[..reveal], decoded[..], 0, sim::PLAYERS));
    assert(decoded[..] == visible[..] && seen.actors[63].online);
    let k = delta::encode(packet[..], 12, left[..], 11, visible[..]);
    let hide = view::finish(packet[..], k, w.actors[0], 0);
    assert(view::install(seen, cache, packet[..hide], decoded[..], 0, sim::PLAYERS));
    assert(decoded[..] == left[..] && !seen.actors[63].online);
}

fn full_room() {
    var w = sim::World { turn: 12345, shots: 42, hits: 17, kills: 4, .. };
    for &a, i in w.actors {
        sim::spawn(a, i);
        assert(fps::can_stand(a.body.pos, sim::WALLS[..]));
        for j in i {
            assert(w.actors[j].body.pos != a.body.pos);
        }
        a.online = true;
        a.life = 0xffff0000 + (i as u32);
        a.score = 4000000000 + (i as u32);
        a.processed = 0xffffffff - (i as u32);
        a.body.velocity = fps::Vec { -100, 100, -520 };
        a.body.grounded = false;
        a.cooldown = sim::INTERVAL;
        a.ready = true;
    }
    var views: visibility::View[sim::PLAYERS] = [visibility::View {}; sim::PLAYERS];
    var raw: u8[view::SIZE] = [0; view::SIZE];
    view::prepare(w, raw[..], sim::PLAYERS, views[..]);
    var packet: u8[view::MAX_PACKET] = [0; view::MAX_PACKET];
    let n = delta::encode(packet[..], 0xffffffff, raw[..]);
    let length = view::finish(packet[..], n, w.actors[63], 63);
    assert(length == view::MAX_PACKET && length + wire::HEADER <= wire::MTU);
    assert((length + wire::HEADER) * sim::HZ <= 65536);
    var seen = sim::World {};
    var scratch: u8[view::SIZE] = [0; view::SIZE];
    var storage: u8[2 * view::SIZE] = [0; 2 * view::SIZE];
    var entries: delta::Entry[2] = [delta::Entry {}; 2];
    var cache = delta::cache(entries[..], storage[..]);
    assert(!view::install(seen, cache, packet[..], scratch[..], 62, sim::PLAYERS));
    assert(!view::install(seen, cache, packet[..], scratch[..], 63, 63));
    for size in length {
        assert(!view::install(seen, cache, packet[..size], scratch[..], 63, sim::PLAYERS));
    }
    for j in n..length {
        packet[j] ^= 1;
        assert(!view::install(seen, cache, packet[..], scratch[..], 63, sim::PLAYERS));
        packet[j] ^= 1;
    }
    assert(!cache.ready && seen.turn == 0);
    assert(view::install(seen, cache, packet[..], scratch[..], 63, sim::PLAYERS));
    assert(
        seen.turn == w.turn &&
            seen.shots == w.shots &&
            seen.hits == w.hits &&
            seen.kills == w.kills
    );
    assert(seen.actors[63] == w.actors[63]);
    for &a, i in seen.actors {
        let original .= w.actors[i];
        assert(a.online && a.life == original.life && a.body.pos == original.body.pos);
        assert(a.health == original.health && a.score == original.score);
        if i != 63 {
            assert(!a.ready && a.processed == 0 && a.cooldown == 0);
        }
    }
    // A correctly checksummed but invalid image cannot advance the cache.
    raw[view::HEADER + 14] = 101;
    let bad = delta::encode(packet[..], 0, raw[..]);
    let _ = view::finish(packet[..], bad, w.actors[63], 63);
    assert(!view::install(seen, cache, packet[..], scratch[..], 63, sim::PLAYERS));
    assert(cache.latest == 0xffffffff && seen.actors[0].health == 100);
    raw[view::HEADER + 14] = 100;
    let next = delta::encode(packet[..], 0, raw[..], 0xffffffff, delta::lookup(cache, 0xffffffff));
    let bytes = view::finish(packet[..], next, w.actors[63], 63);
    assert(
        packet[3] == 1 &&
            view::install(seen, cache, packet[..bytes], scratch[..], 63, sim::PLAYERS)
    );
    assert(cache.latest == 0);
}

fn main() {
    projection_limits();
    reference_frames();
    private_snapshots();
    full_room();
    print("FPS view tests passed");
}
