import server.inputs;

fn movement() {
    let move = inputs::Move {
        dx: -1,
        dy: 1,
        jump: true,
        fire: true,
        aim_x: -32767,
        aim_y: -3,
        aim_z: 32767,
    };
    let expected: u8[8] = [
        8, 3, 1, 128, 253, 255, 255, 127
    ];
    var data: u8[9] = [0; 9];
    assert(inputs::encode_move(data[..], move));
    assert(data[..8] == expected[..] && data[8] == 0);
    let restored, valid = inputs::decode_move(data[..8]);
    assert(valid && restored == move);
    assert(!inputs::encode_move(data[..7], move));
    assert(!inputs::encode_move(data[..], inputs::Move { dy: 2, .. }));
    assert(!inputs::encode_move(data[..], inputs::Move { dx: -2, .. }));
    assert(!inputs::encode_move(data[..], inputs::Move { aim_x: 0, .. }));
    assert(!inputs::encode_move(data[..], inputs::Move { aim_y: -32768, .. }));
    assert(!inputs::encode_move(data[..], inputs::Move { aim_z: 32768, .. }));
    assert(data[..8] == expected[..]);

    for n in 10 {
        let _decoded, ok = inputs::decode_move(data[..n]);
        assert(ok == (n == 8));
    }
    for value in 256 {
        var changed = expected;
        changed[0] = value as u8;
        let _m, axes = inputs::decode_move(changed[..]);
        assert(axes == (value < 12 && (value & 3) < 3));
        changed[0] = 5;
        changed[1] = value as u8;
        let _n, buttons = inputs::decode_move(changed[..]);
        assert(buttons == (value < 4));
    }
    for axis in 3 {
        var changed = expected;
        changed[2 + 2 * axis] = 0;
        changed[3 + 2 * axis] = 128;
        let _m, allowed = inputs::decode_move(changed[..]);
        assert(!allowed);
    }
    let blank: u8[8] = [0; 8];
    let _m, allowed = inputs::decode_move(blank[..]);
    assert(!allowed);
}

fn command(i: i64) -> inputs::Move {
    return inputs::Move {
        dx: i % 3 - 1,
        dy: i % 5 / 2 - 1,
        jump: i % 5 == 0,
        fire: i % 7 == 0,
        aim_x: i,
        aim_y: -i,
        ..
    };
}

fn packets() {
    var tx = inputs::Sender {};
    var q = inputs::Queue {};
    var buf: u8[inputs::MAX_PACKET + 1] = [0; inputs::MAX_PACKET + 1];
    assert(inputs::encode(tx, buf[..]) == 0);
    assert(inputs::push(tx, command(1)) == 1);
    let n = inputs::encode(tx, buf[..]);
    assert(n == 24);
    let header: u8[16] = [
        'G', 'I', 1, 1, 1, 0, 0, 0,
        255, 255, 255, 255, 255, 255, 255, 255,
    ];
    assert(buf[..16] == header[..]);
    assert(inputs::receive(q, buf[..n]) && q.snapshot_ack == -1);
    let old = tx;
    assert(inputs::push(tx, inputs::Move { aim_x: 0, .. }) == 1 && tx == old);
    assert(inputs::push(tx, command(2)) == 2);
    assert(inputs::push(tx, command(3)) == 3);
    assert(inputs::encode(tx, buf[..], -2) == 0);
    assert(inputs::encode(tx, buf[..39]) == 0 && buf[..16] == header[..]);
    assert(inputs::encode(tx, buf[..], 0x7fffffffffffffff) == 40);

    // Every rejection must preserve the earlier commands and snapshot ACK.
    let before = q;
    for size in buf.len + 1 {
        if size == 40 { continue; }
        assert(!inputs::receive(q, buf[..size]) && q == before);
    }
    let at: i64[8] = [
        0, 1, 2, 3, 15, 16, 25, 32
    ];
    let invalid: u8[8] = [
        '?', '?', 2, 4, 128, 255, 4, 12
    ];
    for start, i in at {
        var bad = buf;
        bad[start] = invalid[i];
        assert(!inputs::receive(q, bad[..40]) && q == before);
    }
    var ambiguous = buf;
    wire::put32(ambiguous[..], 4, 0x80000001);
    assert(!inputs::receive(q, ambiguous[..40]) && q == before);

    // A conflicting copy of move 1 cannot rewrite the already buffered move.
    buf[17] = 3;
    assert(inputs::receive(q, buf[..40]) && q.snapshot_ack == 0x7fffffffffffffff);
    assert(!inputs::receive(q, buf[..40]));
    assert(inputs::encode(old, buf[..], 123) == 24);
    assert(!inputs::receive(q, buf[..24]) && q.snapshot_ack == 0x7fffffffffffffff);
    assert(inputs::consume(q) == command(1));
    assert(inputs::consume(q) == command(2));
    assert(inputs::consume(q) == command(3));
}

fn deliver(tx: const inputs::Sender&, q: inputs::Queue&) {
    var buf: u8[inputs::MAX_PACKET] = [0; inputs::MAX_PACKET];
    let size = inputs::encode(tx, buf[..], tx.newest);
    assert(inputs::receive(q, buf[..size]));
}

// With two ticks of initial delay, every pair of consecutive losses is
// recovered before playout. A repeated action belongs to one tick only.
fn redundancy() {
    var tx = inputs::Sender {};
    var q = inputs::Queue {};
    assert(inputs::consume(q) == inputs::Move {} && !q.ready);
    for tick in 1..4097 {
        assert(inputs::push(tx, command(tick)) == tick);
        if tick % 11 != 2 && tick % 11 != 3 { deliver(tx, q); }
        let m = inputs::consume(q);
        if tick < 3 {
            assert(!q.ready && m == inputs::Move {});
        } else {
            assert(q.ready && q.processed == tick - 2 && m == command(tick - 2));
        }
    }
    assert(inputs::consume(q) == command(4095));
    assert(inputs::consume(q) == command(4096));
}

fn gaps() {
    var tx = inputs::Sender {};
    var q = inputs::Queue {};
    let shot = inputs::Move { dx: -1, dy: 1, jump: true, fire: true, aim_z: -123, .. };
    let held = inputs::Move { dx: -1, dy: 1, aim_z: -123, .. };
    let still = inputs::Move { aim_z: -123, .. };
    for _i in 3 { let _ = inputs::push(tx, shot); }
    deliver(tx, q);
    for _i in 3 {
        assert(inputs::consume(q) == shot);
    }

    // Three packet losses leave one known hole. Retire it without firing.
    for i in 4..8 {
        let _ = inputs::push(tx, command(i));
    }
    deliver(tx, q);
    assert(inputs::consume(q) == held && q.processed == 4);
    for i in 5..8 {
        assert(inputs::consume(q) == command(i) && q.processed == i);
    }

    // A long gap discards old actions, including the two redundant copies.
    for _i in 20 { let _ = inputs::push(tx, shot); }
    assert(inputs::push(tx, command(28)) == 28);
    deliver(tx, q);
    assert(inputs::consume(q) == command(28) && q.processed == 28);
    assert(inputs::push(tx, shot) == 29);
    deliver(tx, q);
    assert(inputs::consume(q) == shot);
    assert(inputs::consume(q) == held);
    assert(inputs::consume(q) == held);
    for _i in 10 {
        assert(inputs::consume(q) == still && q.processed == 29);
    }
    let _ = inputs::push(tx, shot);
    let _ = inputs::push(tx, shot);
    let _ = inputs::push(tx, command(32));
    deliver(tx, q);
    assert(inputs::consume(q) == command(32) && q.processed == 32);

    // Packets may arrive faster than simulation. Only consume() can move
    // the confirmation. Overflow sheds the older backlog in one step.
    for i in 33..42 {
        assert(inputs::push(tx, command(i)) == i);
        deliver(tx, q);
        assert(q.processed == 32);
    }
    assert(inputs::consume(q) == command(41) && q.processed == 41);
}

fn rollover() {
    var tx = inputs::Sender { newest: 0xfffffffd, .. };
    var q = inputs::Queue {};
    for tick in 1..5 {
        let _ = inputs::push(tx, command(tick));
        deliver(tx, q);
        let move = inputs::consume(q);
        if tick > 2 {
            assert(move == command(tick - 2));
        }
    }
    assert(q.processed == 0xffffffff && q.newest == 1);
    assert(inputs::consume(q) == command(3) && q.processed == 0 && q.ready);
    assert(inputs::consume(q) == command(4) && q.processed == 1);
}

fn backlog() {
    var tx = inputs::Sender {};
    var q = inputs::Queue {};
    assert(inputs::trim(q, 0) == 0 && q == inputs::Queue {});
    let walk = inputs::Move { dx: -1, .. };
    let strafe = inputs::Move { dy: 1, .. };
    let shot = inputs::Move { fire: true, aim_y: 21, .. };
    let held = inputs::Move { fire: true, aim_y: 43, .. };
    let jump = inputs::Move { jump: true, .. };
    let _ = inputs::push(tx, walk);
    deliver(tx, q);
    let unchanged = q;
    assert(inputs::trim(q, -1) == 0 && q == unchanged);
    assert(inputs::trim(q, inputs::CAPACITY) == 0 && q == unchanged);
    assert(inputs::trim(q, 1) == 0 && q.delay == 1);
    assert(inputs::consume(q) == inputs::Move {} && !q.ready);
    for _i in 3 {
        let _ = inputs::push(tx, strafe);
        deliver(tx, q);
    }
    assert(inputs::trim(q, 1) == 2 && !q.ready);
    assert(inputs::consume(q) == strafe && q.processed == 3 && q.snapshot_ack == 4);
    assert(inputs::trim(q, 1) == 0 && inputs::consume(q) == strafe && q.processed == 4);
    assert(inputs::trim(q, 0) == 0 && q.processed == 4);

    // A stop immediately preceding a hole survives a burst. Without
    // the stop the fallback would keep walking through a missing move.
    tx = inputs::Sender {};
    q = inputs::Queue {};
    let _ = inputs::push(tx, walk);
    deliver(tx, q);
    assert(inputs::trim(q, 0) == 0 && inputs::consume(q) == walk);
    let _ = inputs::push(tx, inputs::Move {});
    deliver(tx, q);
    for _i in 4 {
        let _ = inputs::push(tx, strafe);
    }
    deliver(tx, q);
    assert(inputs::trim(q, 2) == 0 && inputs::consume(q) == inputs::Move {} && q.processed == 2);
    assert(inputs::trim(q, 2) == 0 && inputs::consume(q) == inputs::Move {} && q.processed == 3);

    // Keep press and release transitions, even across wrap. A held button
    // can lose an intermediate aim, but the first press keeps its own aim.
    tx = inputs::Sender { newest: 0xfffffffd, .. };
    q = inputs::Queue {};
    let actions: inputs::Move[8] = [walk, shot, held, strafe, jump, walk, walk, strafe];
    for action in actions {
        let _ = inputs::push(tx, action);
        deliver(tx, q);
    }
    assert(inputs::trim(q, 0) == 1 && inputs::consume(q) == shot && q.processed == 0xffffffff);
    assert(inputs::trim(q, 0) == 1 && inputs::consume(q) == strafe && q.processed == 1);
    assert(inputs::trim(q, 0) == 0 && inputs::consume(q) == jump);
    assert(inputs::trim(q, 0) == 0 && inputs::consume(q) == walk);
    assert(inputs::trim(q, 0) == 1 && inputs::consume(q) == strafe && q.processed == 5);

    // Known holes still release buttons and do not invent confirmations.
    for _i in 4 { let _ = inputs::push(tx, shot); }
    deliver(tx, q);
    assert(inputs::trim(q, 0) == 0 && !inputs::consume(q).fire && q.processed == 6);
    assert(inputs::trim(q, 0) == 0 && inputs::consume(q) == shot && q.processed == 7);
}

// A burst has five input ticks, each with four button combinations.
// Check every pattern, comparing the original edge sequence to playout.
fn button_patterns() {
    for pattern in 1024 {
        var tx = inputs::Sender {};
        var original = inputs::Queue {};
        for i in 5 {
            let bits = (pattern >> (i * 2)) & 3;
            let m = inputs::Move {
                fire: bits & 1 != 0,
                jump: bits & 2 != 0,
                aim_y: i + 1,
                ..
            };
            let _ = inputs::push(tx, m);
            deliver(tx, original);
        }
        for target in [0, 1, 2, 7] {
            var q = original;
            var previous: i64 = 0;
            var played: i64 = 0;
            for _step in 5 {
                let skipped = inputs::trim(q, target);
                assert(inputs::trim(q, target) == 0 && q.processed == played);
                for i in skipped {
                    let bits = (pattern >> ((played + i) * 2)) & 3;
                    assert(bits == previous);
                }
                let m = inputs::consume(q);
                played += skipped + 1;
                previous = (pattern >> ((played - 1) * 2)) & 3;
                assert(m.aim_y == played && q.processed == played);
                assert(m.fire == (previous & 1 != 0) && m.jump == (previous & 2 != 0));
                if played == 5 { break; }
            }
            assert(played == 5 && q.newest == q.processed);
        }
    }
}

fn main() {
    button_patterns();
    backlog();
    movement();
    packets();
    redundancy();
    gaps();
    rollover();
    print("input tests passed");
}
