import binary;
import server.ordered;

fn bounds_and_ownership() {
    var tx = ordered::Sender {};
    var rx = ordered::Receiver {};
    var src: u8[ordered::MAX_SIZE + 1] = [19; ordered::MAX_SIZE + 1];
    let size = ordered::MAX_SIZE;
    assert(!ordered::enqueue(tx, []));
    assert(!ordered::enqueue(tx, src[..]));
    assert(!ordered::receive(rx, 0, []));
    assert(!ordered::receive(rx, 0, src[..]));
    assert(ordered::pending(tx) == 0 && ordered::due(tx, 0) == -1);
    assert(!ordered::ready(rx));

    assert(ordered::enqueue(tx, src[..size]));
    src[0] = 77;
    let slot = ordered::due(tx, 0);
    assert(ordered::sequence(tx, slot) == 0);
    assert(ordered::payload(tx, slot)[0] == 19);
    assert(!ordered::acknowledge(tx, 0)); // queued but never sent
    ordered::sent(tx, slot, 0, 100000);
    assert(ordered::receive(rx, 0, ordered::payload(tx, slot)));
    assert(ordered::acknowledge(tx, 0));
    assert(!ordered::acknowledge(tx, 0));
    assert(ordered::receive(rx, 0, "duplicate"));
    assert(ordered::pop(rx, src[..size - 1]) == 0 && ordered::ready(rx));
    assert(ordered::pop(rx, src[..]) == size);
    for b in src { assert(b == 19); }
    assert(ordered::pop(rx, src[..]) == 0);
}

// Lose the first message, ACK everything after it, then lose the first ACK
// that could free up the sender's window. Repeat across the u32 wrap point.
fn gap(start: u32) {
    var tx = ordered::Sender { next: start, .. };
    var rx = ordered::Receiver { next: start, .. };
    var out: u8[1] = [0];
    for i in ordered::WINDOW {
        let data: u8[1] = [i as u8];
        assert(ordered::enqueue(tx, data[..]));
    }
    assert(ordered::pending(tx) == ordered::WINDOW);
    assert(!ordered::enqueue(tx, "x"));
    for i in ordered::WINDOW {
        let slot = ordered::due(tx, 0);
        let seq = ordered::sequence(tx, slot);
        assert(seq == start + (i as u32));
        assert(ordered::attempts(tx, slot) == 0);
        ordered::sent(tx, slot, 0, 100000);
        if i == 0 { continue; }
        assert(!ordered::seen(rx, seq));
        assert(ordered::receive(rx, seq, ordered::payload(tx, slot)));
        assert(ordered::seen(rx, seq));
        assert(ordered::acknowledge(tx, seq));
    }
    assert(!ordered::ready(rx));
    assert(ordered::pop(rx, out[..]) == 0);
    assert(ordered::pending(tx) == 1 && !ordered::enqueue(tx, "x"));
    let future = start + (ordered::WINDOW as u32);
    assert(!ordered::seen(rx, future));
    assert(!ordered::receive(rx, future, "x"));
    assert(!ordered::receive(rx, start + 0x80000000, "x"));
    assert(!ordered::acknowledge(tx, future));

    assert(ordered::due(tx, 99999) == -1);
    let slot = ordered::due(tx, 100000);
    assert(ordered::sequence(tx, slot) == start && ordered::attempts(tx, slot) == 1);
    ordered::sent(tx, slot, 100000, 100000);
    assert(ordered::receive(rx, start, ordered::payload(tx, slot)));
    for i in ordered::WINDOW {
        assert(ordered::ready(rx));
        assert(ordered::pop(rx, out[..]) == 1 && out[0] == i);
    }
    assert(!ordered::ready(rx));
    assert(ordered::due(tx, 299999) == -1 && ordered::due(tx, 300000) == slot);
    ordered::sent(tx, slot, 300000, 100000);
    assert(ordered::seen(rx, start));
    assert(ordered::receive(rx, start, ordered::payload(tx, slot)));
    assert(ordered::pop(rx, out[..]) == 0);
    assert(ordered::acknowledge(tx, start));
    assert(ordered::pending(tx) == 0);

    // Reusing the slot must reject a stale ACK and preserve new bytes.
    assert(ordered::enqueue(tx, "x"));
    assert(ordered::due(tx, 300001) == slot);
    assert(ordered::sequence(tx, slot) == future);
    ordered::sent(tx, slot, 300001, 100000);
    assert(!ordered::acknowledge(tx, start));
    assert(ordered::receive(rx, future, ordered::payload(tx, slot)));
    assert(ordered::pop(rx, out[..]) == 1 && out[0] == 'x');
    assert(ordered::acknowledge(tx, future));
}

fn retry_limit() {
    var tx = ordered::Sender {};
    assert(ordered::enqueue(tx, "move"));
    var now: i64 = 123;
    let intervals: i64[8] = [
        100000, 200000, 400000, 800000, 1600000, 2000000, 2000000, 2000000
    ];
    for delay, i in intervals {
        let slot = ordered::due(tx, now);
        assert(slot >= 0);
        assert(ordered::attempts(tx, slot) == i);
        ordered::sent(tx, slot, now, 100000);
        now += delay;
        assert(ordered::due(tx, now - 1) == -1);
    }
    assert(ordered::due(tx, now) == -2);

    var edge = ordered::Sender {};
    assert(ordered::enqueue(edge, "one"));
    let limit: i64 = 0x7fffffffffffffff;
    ordered::sent(edge, 0, limit - 10, limit);
    assert(ordered::due(edge, limit - 1) == -1 && ordered::due(edge, limit) == 0);
}

// Run many windows against a deterministic link. Deliver batches in reverse,
// drop some first transmissions and ACKs, duplicate others, and occasionally
// pause the consumer. Every distinct two-byte payload must arrive once.
fn lossy_link() {
    var tx = ordered::Sender { next: 0xffffff00, .. };
    var rx = ordered::Receiver { next: 0xffffff00, .. };
    var written = 0;
    var delivered = 0;
    let total = 1024;
    for step in 4096 {
        let now = step * 20000;
        while written < total {
            let bytes: u8[2] = [written as! u8, (written >> 8) as u8];
            if !ordered::enqueue(tx, bytes[..]) { break; }
            written++;
        }

        // Slots stay valid until acknowledged. No new enqueue during a batch.
        var batch: i64[..ordered::WINDOW] = [];
        for i in ordered::WINDOW {
            let slot = ordered::due(tx, now);
            if slot == -1 { break; }
            assert(slot >= 0);
            ordered::sent(tx, slot, now, 50000);
            batch.push(slot);
        }
        while batch.len > 0 {
            let slot = batch.pop();
            let seq = ordered::sequence(tx, slot);
            let first = ordered::attempts(tx, slot) == 1;
            if first && seq % 7 == 0 { continue; }
            let bytes = ordered::payload(tx, slot);
            if !ordered::receive(rx, seq, bytes) { continue; }
            if seq % 5 == 0 {
                assert(ordered::receive(rx, seq, bytes));
            }
            if first && seq % 11 == 0 { continue; }
            assert(ordered::acknowledge(tx, seq));
        }

        if step % 4 == 0 { continue; }
        var out: u8[2] = [0; 2];
        while ordered::ready(rx) {
            assert(ordered::pop(rx, out[..]) == 2);
            assert(binary::u16le(out[..], 0) == delivered);
            delivered++;
        }
        if delivered == total && ordered::pending(tx) == 0 { return; }
    }
    abort("ordered channel did not converge");
}

fn main() {
    bounds_and_ownership();
    gap(0);
    gap(0xfffffff8);
    retry_limit();
    lossy_link();
    print("ordered tests passed");
}
