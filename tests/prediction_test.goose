import server.prediction;

struct Move {
    dx: i64,
    dy: i64,
}

fn main() {
    var slots: prediction::Input<Move>[3] = default<prediction::Input<Move>[3]>();
    var q = prediction::track(slots[..]);
    var empty = prediction::track(slots[..0]);
    assert(!prediction::save(empty, 0, Move { 0, 0 }));
    assert(prediction::confirm(empty, 0) == 0 && !prediction::pending(empty, 0));

    assert(prediction::save(q, 0xfffffffe, Move { 1, 0 }));
    assert(!prediction::save(q, 0xfffffffe, Move { 2, 0 }));
    assert(!prediction::save(q, 0xfffffffd, Move { 3, 0 }));
    assert(!prediction::save(q, 0x7ffffffe, Move { 4, 0 }));
    assert(prediction::save(q, 0xffffffff, Move { 0, 1 }));
    assert(!prediction::save(q, 0x7ffffffe, Move { 5, 0 }));
    assert(prediction::save(q, 0, Move { 0, 2 }));
    assert(!prediction::save(q, 1, Move { 0, 3 }));
    assert(!prediction::pending(q, -1) && !prediction::pending(q, 3));
    assert(prediction::confirm(q, 1) == 0);
    assert(prediction::confirm(q, 0xffffffff) == 2);
    assert(prediction::confirm(q, 0xffffffff) == 0);
    assert(q.len == 1);
    // Refill across the end of storage and skip a failed send.
    assert(prediction::save(q, 2, Move { 0, 3 }));
    assert(prediction::save(q, 3, Move { 0, 4 }));
    assert(prediction::confirm(q, 1) == 0);
    var y: i64 = 100;
    for i in q.len {
        let item = prediction::pending(q, i);
        assert(item && item.command.dy == i + 2);
        y += item.command.dy;
    }
    assert(y == 109);
    assert(prediction::confirm(q, 3) == 3 && q.len == 0);
    assert(prediction::save(q, 4, Move { 2, 0 }));
    prediction::reset(q);
    assert(q.len == 0 && !prediction::pending(q, 0));
    print("prediction tests passed");
}
