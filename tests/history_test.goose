import server.history;
import server.timing;

struct Position {
    x: i64,
    y: i64
}

fn check_players() {
    var storage: history::Sample<Position>[8][2] = default<history::Sample<Position>[8][2]>();
    var players: history::History<Position>[2] = [history::History<Position> {}; 2];
    for i in players.len {
        players[i] = history::track(storage[i][..]);
    }
    var position = Position { 0, 10 };
    for tick in 9 {
        position.x = tick * 3;
        assert(history::record(players[0], tick, position));
        assert(history::record(players[1], tick, Position { 100, tick }));
    }
    // At 60 Hz a 100 ms round trip puts the shooter three ticks back.
    var latency = timing::Latency {};
    timing::observe(latency, 100000);
    let target = 8 - timing::rewind_ticks(latency, 60, 0, 7);
    let old = history::lookup(players[0], target);
    guard old else {
        abort("missing position");
    }
    assert(old.tick == 5 && old.state.x == 15 && old.state.y == 10);
    history::reset(players[0]);
    assert(!history::lookup(players[0], target));
    assert(history::record(players[0], 0, Position { 99, 99 }));
    assert(!history::lookup(players[0], target, 8));
    let other = history::lookup(players[1], target);
    guard other else {
        abort("missing second player");
    }
    assert(other.state.x == 100 && other.state.y == 5);
}

fn check_gaps() {
    var storage: history::Sample<i64>[3] = default<history::Sample<i64>[3]>();
    var h = history::track(storage[..]);
    assert(!history::record(h, -1, 0));
    assert(!history::lookup(h, 0));
    assert(history::record(h, 1, 10));
    assert(history::record(h, 4, 40));
    assert(!history::record(h, 3, 30));
    assert(history::record(h, 5, 50));
    assert(history::record(h, 5, 51));
    assert(h.len == 3 && history::lookup(h, 1) != null);
    assert(!history::lookup(h, 2));
    assert(!history::lookup(h, 3, 1));
    let earlier = history::lookup(h, 3, 2);
    guard earlier else {
        abort("missing earlier sample");
    }
    assert(earlier.tick == 1 && earlier.state == 10);
    let a, b = history::bracket(h, 2, 2);
    assert(!a && !b);
    let left, right = history::bracket(h, 2, 3);
    guard left && right else {
        abort("missing bracket");
    }
    assert(left.tick == 1 && right.tick == 4 && left.state == 10 && right.state == 40);
    let first, last = history::bracket(h, 4);
    guard first && last else {
        abort("missing adjacent pair");
    }
    assert(first.state == 40 && last.state == 51);
    let x, y = history::bracket(h, 5);
    assert(!x && !y);
    assert(!history::lookup(h, 0, 100) && !history::lookup(h, 6, 100));
}

fn check_wrap() {
    var storage: history::Sample<i64>[7] = default<history::Sample<i64>[7]>();
    var h = history::track(storage[..]);
    for tick in 1000 {
        assert(history::record(h, tick, tick * tick));
        assert(!history::lookup(h, tick - 7));
        for offset in h.len {
            let t = tick - offset;
            let sample = history::lookup(h, t);
            guard sample else {
                abort("missing retained sample");
            }
            assert(sample.state == t * t && sample.tick == t);
            if offset > 0 {
                let a, b = history::bracket(h, t);
                guard a && b else {
                    abort("missing wrapped bracket");
                }
                assert(a.tick == t && b.tick == t + 1);
            }
        }
    }
    history::reset(h);
    assert(history::record(h, 0, 0));
    assert(!history::lookup(h, 999));
}

fn check_small() {
    var empty = history::History<i64> {};
    assert(!history::record(empty, 0, 1));
    assert(!history::lookup(empty, 0));
    var storage: history::Sample<i64>[1] = default<history::Sample<i64>[1]>();
    var h = history::track(storage[..]);
    assert(history::record(h, 0, 1));
    assert(history::record(h, 0x7fffffffffffffff, 2));
    assert(!history::lookup(h, 0));
    let sample = history::lookup(h, 0x7fffffffffffffff);
    guard sample else {
        abort("missing singleton");
    }
    assert(sample.state == 2);
}

fn main() {
    check_players();
    check_gaps();
    check_wrap();
    check_small();
    print("history tests passed");
}
