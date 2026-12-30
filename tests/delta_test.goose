import server.delta;
import server.transfer;

// Build the expected v1 bytes independently, including raw fallback on an
// exact size tie. Test every change count on a full 64-seat FPS image.
fn densities(n: i64) {
    var base: u8[984] = [0; 984];
    for &b, i in base { b = (i * 13 + 19) as! u8; }
    var state = base;
    var entries: delta::Entry[1] = [delta::Entry {}; 1];
    var storage: u8[984] = [0; 984];
    var c = delta::cache(entries[..], storage[..]);
    assert(delta::remember(c, 9, base[..n]));
    let mask = (n + 7) / 8;
    for changed in n + 1 {
        let compressed = mask + changed < n;
        var expected: u8[1008] = [99; 1008];
        expected[0] = 'G';
        expected[1] = 'D';
        expected[2] = 1;
        expected[3] = if compressed { 1 } else { 0 };
        wire::put32(expected[..], 4, 10);
        wire::put32(expected[..], 8, if compressed { 9 } else { 0 });
        wire::put32(expected[..], 12, n as u32);
        wire::put32(expected[..], 16, if compressed { lockstep::checksum(base[..n]) } else { 0 });
        wire::put32(expected[..], 20, lockstep::checksum(state[..n]));
        var size = 24 + n;
        if compressed {
            size = 24 + mask;
            for &b in expected[24..size] { b = 0; }
            for i in n {
                if state[i] == base[i] { continue; }
                expected[24 + i / 8] |= (1 << (i % 8)) as u8;
                expected[size] = state[i];
                size++;
            }
            assert(size == 24 + mask + changed);
        } else {
            expected[24..size].copy_from(state[..n]);
        }
        var packet: u8[1008] = [99; 1008];
        assert(delta::pack(c, packet[..], 10, state[..n], 9) == size && packet == expected);
        packet = [99; 1008];
        let untouched = packet;
        assert(delta::pack(c, packet[..size - 1], 10, state[..n], 9) == 0 && packet == untouched);
        assert(delta::pack(c, packet[..size], 10, state[..n], 9) == size && packet == expected);
        var scratch: u8[984] = [0; 984];
        assert(delta::decode(scratch[..], packet[..size], 9, base[..n]) == n);
        assert(scratch[..n] == state[..n]);
        // A step of 101 visits each position exactly once at these sizes.
        state[(changed * 101) % n] ^= 0x80;
    }
}

fn snapshots() {
    var states: u8[200] = [0; 200];
    var entries: delta::Entry[2] = [delta::Entry {}; 2];
    var c = delta::cache(entries[..], states[..]);
    var buf: u8[124] = [0; 124];
    var temp: u8[100] = [0; 100];
    var state: u8[100] = [5; 100];
    assert(delta::pack(c, buf[..123], 0, state[..]) == 0);
    let first = delta::pack(c, buf[..], 0xffffffff, state[..]);
    assert(first == 124 && buf[3] == 0);
    assert(delta::receive(c, buf[..], temp[..]));
    state[0] = 9;
    state[99] = 3;
    let n = delta::pack(c, buf[..], 0, state[..], 0xffffffff);
    assert(n == 24 + 13 + 2 && buf[3] == 1);
    for len in n {
        assert(!delta::receive(c, buf[..len], temp[..]));
    }
    buf[n - 1] ^= 1;
    assert(!delta::receive(c, buf[..n], temp[..]) && c.latest == 0xffffffff);
    buf[n - 1] ^= 1;
    assert(delta::receive(c, buf[..n], temp[..]) && c.latest == 0);
    assert(delta::lookup(c, 0) == state[..]);
    assert(!delta::receive(c, buf[..n], temp[..]));
    state = [1; 100];
    assert(delta::pack(c, buf[..], 2, state[..], 0) == 124 && buf[3] == 0);
    assert(delta::receive(c, buf[..], temp[..]));
    assert(delta::lookup(c, 0xffffffff).len == 0);
    state[25] = 9;
    assert(delta::pack(c, buf[..], 3, state[..], 0xffffffff) == 124 && buf[3] == 0);
    let k = delta::pack(c, buf[..], 3, state[..], 2);
    assert(k == 38);
    delta::reset(c);
    assert(!delta::receive(c, buf[..k], temp[..]) && !c.ready);
    var empty = delta::cache(entries[..0], states[..0]);
    assert(!delta::remember(empty, 3, state[..]));
}

fn chunks() {
    var data: u8[10001] = [7; 10001];
    var out: u8[10001] = [0; 10001];
    var buf: u8[512] = [0; 512];
    for &x, i in data { x = (7 * i) as! u8; }
    var tx = transfer::begin(42, data[..]);
    var rx = transfer::Stream {};
    while !transfer::done(tx) {
        let n = transfer::encode(tx, data[..], buf[..]);
        assert(n > 0);
        assert(transfer::receive(rx, buf[..n - 1], out[..]) == transfer::Result.Invalid);
        assert(transfer::receive(rx, buf[..n], out[..10000]) == transfer::Result.Invalid);
        if tx.offset > 0 {
            buf[4] ^= 1;
            assert(transfer::receive(rx, buf[..n], out[..]) == transfer::Result.Invalid);
            buf[4] ^= 1;
        }
        let rc = transfer::receive(rx, buf[..n], out[..]);
        transfer::advance(tx);
        let expected = if transfer::done(tx) { transfer::Result.Complete } else {
            transfer::Result.Partial
        };
        assert(rc == expected);
        assert(transfer::receive(rx, buf[..n], out[..]) == transfer::Result.Invalid);
    }
    assert(transfer::done(rx) && out[..] == data[..]);
    tx = transfer::begin(1, "state");
    rx = transfer::Stream {};
    let n = transfer::encode(tx, "state", buf[..]);
    buf[n - 1] ^= 1;
    assert(
        transfer::receive(rx, buf[..n], out[..]) == transfer::Result.Invalid &&
            !transfer::done(rx)
    );
    assert(transfer::begin(0, "x").id == 0 && transfer::begin(1, "").id == 0);
}

fn fanout() {
    var states: u8[160] = [0; 160];
    var entries: delta::Entry[4] = [delta::Entry {}; 4];
    var c = delta::cache(entries[..], states[..]);
    var state: u8[40] = [7; 40];
    assert(delta::remember(c, 8, state[..]));
    state[1] = 0;
    assert(delta::remember(c, 9, state[..]));
    state[3] = 0;
    var variants: delta::Variant[2] = [delta::Variant {}; 2];
    var storage: u8[128] = [0; 128];
    var b = delta::batch(variants[..], storage[..], 10, state[..]);
    var scratch: u8[64] = [0; 64];
    for key in [8, 9, 8, 9, 9, 9, 8] {
        let n = delta::pack(c, scratch[..], 10, state[..], key);
        let pkt = delta::packet(b, c, key);
        assert(pkt[..] == scratch[..n] && pkt[3] == 1);
    }
    assert(b.encoded == 2);
    // Expired, absent and invalid baselines share a keyframe.
    for key in [6, -1, 0x100000000] {
        let pkt = delta::packet(b, c, key);
        assert(pkt.len == 64 && pkt[3] == 0);
    }
    assert(b.encoded == 3);
    assert(delta::packet(b, c, 8)[3] == 1 && b.encoded == 4);
    b = delta::batch(variants[..], storage[..127], 10, state[..]);
    assert(delta::packet(b, c, 8).len == 0);
    b = delta::batch(variants[..0], storage[..], 10, state[..]);
    assert(delta::packet(b, c, 8).len == 0);
}

fn main() {
    for n in 1..18 { densities(n); }
    densities(984);
    fanout();
    snapshots();
    chunks();
    print("delta and transfer tests passed");
}
