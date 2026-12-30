import server.lockstep;

fn scheduling() {
    var c = lockstep::Coordinator {};
    var t = lockstep::Turn { number: 123, .. };
    assert(!lockstep::advance(c, t, 0));
    assert(!lockstep::start(c, 0));
    assert(!lockstep::start(c, 17));
    assert(!lockstep::start(c, 8, -1));
    assert(lockstep::start(c, 2, 10));
    assert(lockstep::missing(c) == 2);
    assert(!lockstep::submit(c, -1, 11, 0, "x"));
    assert(!lockstep::submit(c, 2, 11, 0, "x"));
    assert(!lockstep::submit(c, 0, 10, 0, "late"));
    assert(!lockstep::submit(c, 0, 43, 0, "too early"));
    assert(!lockstep::submit(c, 0, 11, 0, ""));
    assert(!lockstep::submit(c, 0, 11, 0, "0123456789abcdef!"));

    // One slot can submit future turns out of order. An unsuccessful wait
    // leaves both the open turn and the caller's previous result untouched.
    assert(lockstep::submit(c, 0, 42, 4, "hold"));
    var order: u8[1] = ['a'];
    assert(lockstep::submit(c, 0, 11, 0, order[..]));
    order[0] = 'b';
    assert(lockstep::missing(c) == 1);
    assert(!lockstep::advance(c, t, 99, true));
    assert(c.turn == 10 && t.number == 123);
    assert(lockstep::submit(c, 1, 11, 7, "rally"));
    assert(lockstep::missing(c) == 0);
    assert(lockstep::advance(c, t, 99, true));
    assert(t.number == 11 && t.before == 99 && t.players == 2);
    assert(t.commands[0].data[..] == "a" && t.commands[1].data[..] == "rally");
    assert(!lockstep::submit(c, 1, 11, 8, "move"));
    assert(lockstep::submit(c, 1, 43, 1, "new"));
    for i in 12..42 {
        assert(lockstep::advance(c, t, 0));
        assert(t.number == i && t.commands[0].data.len == 0 && t.commands[1].data.len == 0);
    }
    assert(lockstep::advance(c, t, 0) && t.commands[0].data[..] == "hold");
    assert(lockstep::advance(c, t, 0) && t.commands[1].data[..] == "new");
    assert(t.commands[0].data.len == 0);

    // Replacing a player can cancel only that slot's scheduled work.
    assert(lockstep::submit(c, 0, 44, 1, "old"));
    assert(lockstep::submit(c, 0, 45, 2, "old"));
    assert(lockstep::submit(c, 1, 44, 1, "keep"));
    assert(lockstep::discard(c, 2) == 0);
    assert(lockstep::discard(c, 0) == 2 && lockstep::discard(c, 0) == 0);
    assert(lockstep::advance(c, t, 0));
    assert(t.commands[0].data.len == 0 && t.commands[1].data[..] == "keep");
    assert(lockstep::missing(c) == 2);

    assert(lockstep::submit(c, 0, 45, 0, "leftover"));
    assert(lockstep::start(c, 1, 44) && lockstep::missing(c) == 1);
    assert(lockstep::start(c, 1, lockstep::MAX_TURN - 1));
    assert(lockstep::submit(c, 0, lockstep::MAX_TURN, 0xffffffff, "last"));
    assert(lockstep::advance(c, t, 0, true));
    assert(t.number == lockstep::MAX_TURN && lockstep::missing(c) == -1);
    assert(!lockstep::advance(c, t, 0));
    var cursor = lockstep::Cursor { 1, lockstep::MAX_TURN - 1, 0 };
    assert(lockstep::verify(cursor, t, 0));
    assert(!lockstep::verify(cursor, t, 0));
}

// All 24 arrival orders of these revisions must select the same bytes.
fn tie_breaks() {
    let payload: const u8[:][4] = ["aardvark", "beta", "alpha", "alp"];
    let revisions: u32[4] = [41, 42, 42, 42];
    var c = lockstep::Coordinator {};
    var t = lockstep::Turn {};
    for code in 24 {
        assert(lockstep::start(c, 1));
        var left: i64[..4] = [0, 1, 2, 3];
        var key = code;
        while left.len > 0 {
            let at = key % left.len;
            key /= left.len;
            let i = left[at];
            left[at] = left[left.len - 1];
            let _ = left.pop();
            let _accepted = lockstep::submit(c, 0, 1, revisions[i], payload[i]);
        }
        assert(!lockstep::submit(c, 0, 1, 42, "alp"));
        assert(lockstep::advance(c, t, 99));
        assert(t.commands[0].sequence == 42 && t.commands[0].data[..] == "alp");
    }
}

// These byte strings were encoded independently of the Goose implementation.
fn golden() {
    assert(lockstep::checksum("") == 0x811c9dc5 && lockstep::checksum("hello") == 0x4f9f2cab);
    let command: u8[19] = [
        0x47, 0x43, 0x01, 0x03, 0x02, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11,
        0x61, 0x62, 0x63,
    ];
    let batch: u8[34] = [
        0x47, 0x54, 0x01, 0x03, 0x02, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0xdd, 0xcc, 0xbb, 0xaa,
        0xbb, 0xaa, 0x99, 0x88, 0x00, 0x03, 0x44, 0x33,
        0x22, 0x11, 0x61, 0x62, 0x63, 0x00, 0xb8, 0xe1,
        0x4b, 0xec,
    ];
    var b: u8[64] = [0; 64];
    assert(lockstep::encode_command(b[..], 0x100000002, 0x11223344, "abc") == command.len);
    assert(b[..command.len] == command[..]);
    var order = lockstep::Command {};
    assert(lockstep::decode_command(command[..], order));
    assert(order.number == 0x100000002 && order.sequence == 0x11223344 && order.data[..] == "abc");
    for i in command.len {
        assert(!lockstep::decode_command(command[..i], order));
    }
    assert(!lockstep::decode_command(b[..20], order));
    b[2]++;
    assert(!lockstep::decode_command(b[..19], order));
    b[2]--;
    b[11] = 128;
    assert(!lockstep::decode_command(b[..19], order));
    assert(order.number == 0x100000002);
    assert(lockstep::encode_command(b[..], 0, 1, "a") == 0);
    assert(lockstep::encode_command(b[..], 1, 1, "") == 0);
    assert(lockstep::encode_command(b[..], 1, 1, "0123456789abcdef!") == 0);
    assert(lockstep::encode_command(b[..18], 1, 1, "abc") == 0);

    var t = lockstep::Turn {};
    assert(lockstep::decode(batch[..], t));
    assert(t.number == order.number && t.players == 3 && t.commands[1] == order);
    assert(t.before == 0xaabbccdd && t.after == 0x8899aabb);
    assert(lockstep::encode(b[..], t) == batch.len && b[..batch.len] == batch[..]);

    // Recompute the trailer to exercise structural validation independently.
    let fields: i64[6] = [2, 3, 11, 21, 21, 29];
    let invalid: u8[6] = [2, 17, 128, 17, 4, 1];
    for at, i in fields {
        var changed = batch;
        changed[at] = invalid[i];
        wire::put32(changed[..], 30, lockstep::checksum(changed[..30]));
        assert(!lockstep::decode(changed[..], t));
        assert(t.commands[1] == order);
    }
}

fn full_batch() {
    var c = lockstep::Coordinator {};
    assert(lockstep::start(c, lockstep::MAX_PLAYERS));
    for i in c.players {
        let bytes: u8[lockstep::MAX_COMMAND] = [i as u8; lockstep::MAX_COMMAND];
        assert(lockstep::submit(c, i, 1, 0xffffffff, bytes[..]));
    }
    var t = lockstep::Turn {};
    // Reusing a local turn must clear all commands outside the coordinator.
    t.commands[63].number = 123;
    t.commands[63].data.append("old");
    assert(lockstep::advance(c, t, 0xffffffff, true));
    assert(t.commands[63] == lockstep::Command {});
    var data: u8[512] = [99; 512];
    assert(lockstep::encode(data[..lockstep::MAX_BATCH - 1], t) == 0 && data[0] == 99);
    let n = lockstep::encode(data[..], t);
    assert(n == lockstep::MAX_BATCH && n < 512);
    var out = lockstep::Turn {};
    for i in n {
        assert(!lockstep::decode(data[..i], out));
        data[i] ^= 0x80;
        assert(!lockstep::decode(data[..n], out));
        data[i] ^= 0x80;
    }
    assert(out.number == 0 && lockstep::decode(data[..n], out) && out == t);
    t.players--;
    assert(lockstep::encode(data[..], t) == 0);
    t.players++;
    t.commands[5].number++;
    assert(lockstep::encode(data[..], t) == 0);
}

fn full_record() {
    var t = lockstep::Turn { players: 64, number: 12, before: 99, after: 100, .. };
    for &order, i in t.commands {
        order.number = t.number;
        order.sequence = (i + 1) as u32;
        let payload: u8[16] = [i as u8; 16];
        order.data.append(payload[..]);
    }
    let c = lockstep::Cursor { 64, 11, 99 };
    assert(lockstep::expected(c, t));
    var buf: u8[lockstep::MAX_TURN_BYTES + 1] = [0; lockstep::MAX_TURN_BYTES + 1];
    assert(lockstep::encoded_size(t) == 1368);
    assert(lockstep::encode(buf[..lockstep::MAX_BATCH], t) == 0 && buf[0] == 0);
    assert(lockstep::encode(buf[..1367], t) == 0 && buf[0] == 0);
    let n = lockstep::encode(buf[..], t);
    assert(n == lockstep::MAX_TURN_BYTES && buf[n] == 0);
    var out = lockstep::Turn {};
    assert(lockstep::decode(buf[..n], out) && out == t);
    assert(!lockstep::decode(buf[..], out));
    buf[3] = 65;
    wire::put32(buf[..], n - 4, lockstep::checksum(buf[..n - 4]));
    assert(!lockstep::decode(buf[..n], out) && out == t);
    t.players = 65;
    assert(lockstep::encoded_size(t) == 0);
    t.players = 63;
    assert(lockstep::encoded_size(t) == 0);
    t.players = 64;
    t.commands[63].number = 11;
    assert(!lockstep::expected(c, t));
}

fn simulate(world: u32&, t: const lockstep::Turn&) -> u32, bool {
    for slot in t.players {
        let order .= t.commands[slot];
        if order.data.len == 0 { continue; }
        if order.data.len != 1 { return 0, false; }
        world *= 31;
        world += order.data[0];
    }
    var state: u8[4] = [0; 4];
    wire::put32(state[..], 0, world);
    return lockstep::checksum(state[..]), true;
}

fn synchronization() {
    var server = lockstep::Coordinator {};
    assert(lockstep::start(server, 8));
    var client: u32 = 0;
    var authority: u32 = 0;
    let initial: u8[4] = [0; 4];
    var cursor = lockstep::Cursor { 8, 0, lockstep::checksum(initial[..]) };
    var bytes: u8[lockstep::MAX_BATCH] = [0; lockstep::MAX_BATCH];
    for step in 1024 {
        for i in server.players {
            if (i + step) % 3 == 0 { continue; }
            let command: u8[1] = [(step + i) as! u8];
            assert(lockstep::submit(server, i, step + 1, 7, command[..]));
        }
        var t = lockstep::Turn {};
        assert(lockstep::advance(server, t, cursor.checksum));
        let hash, ok = simulate(authority, t);
        assert(ok);
        t.after = hash;
        let size = lockstep::encode(bytes[..], t);
        var received = lockstep::Turn {};
        assert(lockstep::decode(bytes[..size], received));
        let saved = cursor;
        let previous = client;
        received.after ^= 1;
        let mismatch = lockstep::apply(cursor, received, client) { world, turn =>
            simulate(world, turn)
        };
        assert(!mismatch && cursor == saved && client == previous);
        received.after ^= 1;
        let accepted = lockstep::apply(cursor, received, client) { world, turn =>
            simulate(world, turn)
        };
        assert(accepted && cursor.turn == step + 1 && client == authority);
        assert(!lockstep::expected(cursor, t));
    }
    // A gap, mismatched start or an invalid order must not advance a replica.
    var t = lockstep::Turn { players: 8, number: server.turn + 2, before: cursor.checksum, .. };
    assert(!lockstep::expected(cursor, t));
    t.number--;
    t.before ^= 1;
    assert(!lockstep::expected(cursor, t));
    assert(lockstep::submit(server, 0, server.turn + 1, 0, "x"));
    assert(lockstep::submit(server, 1, server.turn + 1, 0, "bad"));
    assert(lockstep::advance(server, t, cursor.checksum));
    let ok = lockstep::apply(cursor, t, client) { world, turn =>
        simulate(world, turn)
    };
    assert(!ok && client == authority && cursor.turn == 1024);
}

fn flexible() {
    var c = lockstep::Coordinator {};
    assert(lockstep::start(c, 2, 100));
    assert(lockstep::schedule(c, 0, 100, 1, "a", 0) == 0);
    assert(lockstep::schedule(c, 0, 100, 1, "a", 1) == 101);
    assert(lockstep::schedule(c, 1, 101, 2, "b", 0) == 101);
    assert(lockstep::schedule(c, 0, 101, 3, "c", 1) == 102);
    assert(lockstep::schedule(c, 0, 101, 4, "d", 1) == 0);
    assert(lockstep::schedule(c, 0, 99, 5, "e", 4) == 103);
    assert(lockstep::schedule(c, 0, 105, 6, "f", 1) == 105);
    assert(lockstep::schedule(c, 0, 104, 7, "g", 2) == 106);
    assert(lockstep::schedule(c, 0, 133, 8, "h", 1) == 0);
    assert(lockstep::schedule(c, 0, 107, 8, "", 1) == 0);
    assert(lockstep::schedule(c, 0, 107, 8, "h", 33) == 0);
    assert(lockstep::schedule(c, -1, 107, 8, "h", 1) == 0);
    assert(lockstep::schedule(c, 0, 0, 8, "h", 1) == 0);
    var t = lockstep::Turn {};
    assert(
        lockstep::advance(c, t, 0) &&
            t.commands[0].data[..] == "a" &&
            t.commands[1].data[..] == "b"
    );
    assert(lockstep::advance(c, t, 0) && t.commands[0].data[..] == "c");
    assert(lockstep::advance(c, t, 0) && t.commands[0].data[..] == "e");
    assert(lockstep::advance(c, t, 0) && t.commands[0].data.len == 0);
    assert(lockstep::advance(c, t, 0) && t.commands[0].data[..] == "f");
    assert(lockstep::advance(c, t, 0) && t.commands[0].data[..] == "g");
    assert(lockstep::start(c, 1, lockstep::MAX_TURN - 1));
    assert(lockstep::schedule(c, 0, lockstep::MAX_TURN - 1, 1, "a", 1) == lockstep::MAX_TURN);
    assert(lockstep::schedule(c, 0, lockstep::MAX_TURN, 2, "b", 1) == 0);
    assert(lockstep::advance(c, t, 0));
    assert(lockstep::schedule(c, 0, lockstep::MAX_TURN, 2, "b", 1) == 0);
}

fn main() {
    flexible();
    scheduling();
    tie_breaks();
    golden();
    full_batch();
    full_record();
    synchronization();
    print("lockstep tests passed");
}
