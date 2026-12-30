import server.replay;

const SCHEMA: u32 = 0x11223344;

fn empty_segment() {
    // Independent encoding of a checkpoint at a turn past 32-bit rollover.
    let golden: u8[38] = [
        0x47, 0x52, 0x01, 0x03, 0x44, 0x33, 0x22, 0x11,
        0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, 0xba, 0x44, 0xeb, 0x67,
        0x00, 0x00, 0x00, 0x00, 0x26, 0x00, 0x00, 0x00,
        0x4f, 0xe4, 0x32, 0x5c, 0x48, 0x69,
    ];
    var buf: u8[38] = [11; 38];
    let _a, small = replay::begin(buf[..37], SCHEMA, 3, 0, "Hi");
    let _b, zero = replay::begin(buf[..], SCHEMA, 3, 0, "");
    let _c, bad = replay::begin(buf[..], SCHEMA, 65, 0, "Hi");
    let _d, negative = replay::begin(buf[..], SCHEMA, 3, -1, "Hi");
    assert(
        !small &&
            !zero &&
            !bad &&
            !negative &&
            buf[0] == 11
    );
    var j, ok = replay::begin(buf[..], SCHEMA, 3, 0x100000002, "Hi");
    assert(ok && buf == golden);
    var t = lockstep::Turn { players: 3, number: j.cursor.turn + 1, before: j.cursor.checksum, .. };
    assert(!replay::append(j, t) && buf == golden);
    var r, loaded = replay::open(buf[..], SCHEMA);
    assert(loaded && r.checkpoint == "Hi" && r.start == r.end && r.cursor == j.start);
    assert(replay::seek(r, r.end) && !replay::next(r, t));
    assert(t.number == 0x100000003);
}

fn step(state: u8[8]&, t: const lockstep::Turn&) -> u32, bool {
    for slot in t.players {
        let data = t.commands[slot].data[..];
        if data.len == 0 { continue; }
        if data.len != 1 { return 0, false; }
        state[slot] += data[0];
    }
    return lockstep::checksum(state[..]), true;
}

fn play(r: replay::Reader&, local: lockstep::Cursor&, world: u8[8]&) {
    var t = lockstep::Turn {};
    while replay::next(r, t) {
        let accepted = lockstep::apply(local, t, world) { copy, batch =>
            step(copy, batch)
        };
        assert(accepted && local == r.cursor);
    }
    assert(local == r.end);
}

fn roundtrip() {
    var buf: u8[8192] = [0; 8192];
    var world: u8[8] = [7; 8];
    let base: i64 = 0x100000002;
    var j, ok = replay::begin(buf[..], SCHEMA, 8, base, world[..]);
    assert(ok);
    var coordinator = lockstep::Coordinator {};
    assert(lockstep::start(coordinator, 8, base));
    var midway = lockstep::Cursor {};
    var midstate = world;
    var t = lockstep::Turn {};
    for i in 64 {
        for slot in 8 {
            if (i + slot) % 4 == 0 { continue; }
            let order: u8[1] = [(i + slot) as u8];
            assert(lockstep::submit(coordinator, slot, base + i + 1, 0, order[..]));
        }
        assert(lockstep::advance(coordinator, t, j.cursor.checksum));
        let hash, valid = step(world, t);
        assert(valid);
        t.after = hash;
        assert(replay::append(j, t));
        if i == 31 {
            midway = j.cursor;
            midstate = world;
        }
    }
    let used = j.len;
    assert(!replay::append(j, t) && j.len == used);
    var r, valid = replay::open(replay::bytes(j), SCHEMA);
    assert(valid && r.start == j.start && r.end == j.cursor);
    var state: u8[8] = [0; 8];
    state[..].copy_from(r.checkpoint);
    var local = r.start;
    play(r, local, state);
    assert(state == world);

    // Reconnect at a known turn. Verify a seek before trusting the suffix.
    var wrong = midway;
    wrong.checksum ^= 1;
    assert(!replay::seek(r, wrong) && r.cursor == r.end);
    wrong = r.end;
    wrong.turn++;
    assert(!replay::seek(r, wrong));
    assert(replay::seek(r, r.start) && replay::seek(r, midway));
    assert(r.cursor == midway);
    play(r, midway, midstate);
    assert(midstate == world);

    // Continue an existing segment. The next live turn must start exactly
    // where the restored simulation stopped.
    let _short, short = replay::reopen(buf[..], used - 1, SCHEMA);
    let _long, long = replay::reopen(buf[..], buf.len + 1, SCHEMA);
    assert(!short && !long);
    var resumed, reopened = replay::reopen(buf[..], used, SCHEMA);
    assert(reopened && resumed.cursor == local);
    assert(lockstep::start(coordinator, 8, local.turn));
    assert(lockstep::advance(coordinator, t, local.checksum));
    t.after = local.checksum;
    assert(replay::append(resumed, t));
    let after, loaded = replay::open(replay::bytes(resumed), SCHEMA);
    assert(loaded && after.end.turn == base + 65);
}

fn refuses(data: const u8[:]) {
    let bad, ok = replay::open(data, SCHEMA);
    assert(!ok && bad.checkpoint.len == 0 && bad.records.len == 0);
}

fn corruption() {
    var buf: u8[512] = [0; 512];
    var j, valid = replay::begin(buf[..], SCHEMA, 2, 0, "x");
    assert(valid);
    var t = lockstep::Turn { players: 2, number: 1, before: j.cursor.checksum, after: 17, .. };
    assert(replay::append(j, t));
    let second = j.len;
    t.number++;
    assert(!replay::append(j, t));
    t.before = 17;
    assert(replay::append(j, t));
    let _wrong, wrong = replay::open(buf[..j.len], SCHEMA + 1);
    assert(!wrong);
    for i in j.len {
        refuses(buf[..i]);
        buf[i] ^= 1;
        refuses(buf[..j.len]);
        buf[i] ^= 1;
    }
    refuses(buf[..j.len + 1]);

    // Re-seal structurally impossible headers and broken turn chains.
    let fields: i64[6] = [2, 3, 15, 16, 24, 24];
    let invalid: u8[6] = [2, 0, 128, 0, 1, 255];
    for at, i in fields {
        var changed = buf;
        changed[at] = invalid[i];
        wire::put32(changed[..], 32, lockstep::checksum(changed[..32]));
        refuses(changed[..j.len]);
    }
    let offsets: i64[2] = [4, 12];
    for offset in offsets {
        var changed = buf;
        let batch = changed[second + 2..j.len];
        batch[offset] ^= 1;
        wire::put32(batch, batch.len - 4, lockstep::checksum(batch[..batch.len - 4]));
        refuses(changed[..j.len]);
    }
    buf[second + 1] = 255;
    refuses(buf[..j.len]);
}

fn large_checkpoint() {
    let n: i64 = 256 * 1024 + 1;
    var state: u8[>..] = [];
    var storage: u8[>..] = [];
    state.resize(n, 9);
    storage.resize(n + replay::HEADER + 2 + lockstep::MAX_BATCH, 0);
    state[n - 1] = 99;
    var j, ok = replay::begin(storage[..], SCHEMA, 16, 123, state[..]);
    assert(ok);
    var c = lockstep::Coordinator {};
    assert(lockstep::start(c, 16, 123));
    for i in 16 {
        assert(lockstep::submit(c, i, 124, 9, "0123456789abcdef"));
    }
    var t = lockstep::Turn {};
    assert(lockstep::advance(c, t, j.cursor.checksum));
    t.after = 55;
    assert(replay::append(j, t) && j.len == storage.len);
    var r, loaded = replay::open(replay::bytes(j), SCHEMA);
    assert(loaded && r.checkpoint == state[..]);
    assert(replay::next(r, t) && t.commands[15].data[..] == "0123456789abcdef");
    assert(r.cursor == r.end && r.end.turn == 124);
}

fn wide_journal() {
    // A shooter command has ten bytes. 64 occupied slots plus both
    // checksums, headers and the one-byte checkpoint need 1023 bytes.
    var buf: u8[1023] = [11; 1023];
    var j, ok = replay::begin(buf[..], SCHEMA, 64, 0, "x");
    assert(ok);
    var t = lockstep::Turn { players: 64, number: 1, before: j.cursor.checksum, after: 7, .. };
    for &order, i in t.commands {
        order.number = 1;
        order.sequence = i as u32;
        order.data.append("0123456789");
    }
    var small, fits = replay::begin(buf[..1022], SCHEMA, 64, 0, "x");
    assert(fits);
    let empty = buf;
    assert(!replay::append(small, t) && buf == empty && small.len == j.len);
    t.commands[63].number++;
    assert(!replay::append(j, t) && buf == empty && j.cursor == j.start);
    t.commands[63].number--;
    assert(replay::append(j, t) && j.len == buf.len);
    var r, loaded = replay::open(buf[..], SCHEMA);
    assert(loaded && r.start == j.start && r.end == j.cursor);
    var decoded = lockstep::Turn {};
    assert(replay::next(r, decoded) && decoded == t && r.end == r.cursor);
    assert(replay::seek(r, r.start) && replay::next(r, decoded));
    buf[3] = 65;
    wire::put32(buf[..], 32, lockstep::checksum(buf[..32]));
    refuses(buf[..]);
}

fn main() {
    empty_segment();
    roundtrip();
    corruption();
    large_checkpoint();
    wide_journal();
    print("replay tests passed");
}
