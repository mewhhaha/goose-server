import std;
import server;

fn address(v6: bool, port: u16) -> udp::Address {
    if !v6 { return udp::loopback(port); }
    var a = udp::Address { port: port };
    a.ip[15] = 1;
    return a;
}

fn expect(receiver: udp::Socket, peer: const channel::Peer&, seq: u32, payload: const u8[:]) {
    var bytes: u8[wire::MTU] = [0; wire::MTU];
    var from = udp::Address {};
    var h = wire::Header {};
    assert(udp::wait_us(receiver, 1000000) == 1);
    let n = udp::receive(receiver, bytes[..], from);
    assert(n == wire::HEADER + payload.len && wire::decode(bytes[..n], h));
    assert(h.kind == wire::UPDATE && h.player == peer.player && h.token == peer.token);
    assert(h.tick == 42 && h.sequence == seq && bytes[wire::HEADER..n] == payload);
}

fn exchange(v6: bool) {
    var game = server::Server {};
    let here = address(v6, 0);
    assert(game.listen(here, server::Config { max_players: 3, .. }) == 0);
    defer {
        game.close();
    }
    var a = udp::Socket {};
    var b = udp::Socket {};
    assert(udp::open(a, here) == 0 && udp::open(b, here) == 0);
    defer {
        udp::close(a);
        udp::close(b);
    }
    game.timer.tick = 42;
    game.count = 3;
    for &p, i in game.peers {
        p.player = 256 + i as u32;
        p.token[0] = (1 + i) as u8;
        p.address = address(v6, if i == 0 { a.port } else { b.port });
    }
    var large: u8[wire::MAX_UPDATE + 1] = [77; wire::MAX_UPDATE + 1];
    let maximum = large[..wire::MAX_UPDATE];
    let one = server::Snapshot { player: 256, data: "one", .. };
    let two = server::Snapshot { player: 257, data: maximum, .. };
    // A generation mismatch, empty payload and oversize frame are skipped
    // without consuming sequence numbers or applying a partial payload.
    var frames: server::Snapshot[5] = [
        one,
        server::Snapshot { player: 512, data: "stale", sent: true },
        server::Snapshot { player: 257, data: "", sent: true },
        server::Snapshot { player: 257, data: large[..], sent: true },
        two,
    ];
    assert(game.snapshots(frames[..0]) == 0);
    assert(game.snapshots(frames[..]) == 2);
    assert(frames[0].sent && frames[4].sent);
    for &f in frames[1..4] { assert(!f.sent); }
    expect(a, game.peers[0], 0, "one");
    expect(b, game.peers[1], 0, maximum);
    assert(game.stats().bytes_out == 2 * wire::HEADER + 3 + wire::MAX_UPDATE);
    assert(game.stats().packets_out == 2);

    // The failed middle destination must not lose the suffix or send the
    // prefix twice. Port zero makes sendmmsg stop after the first packet.
    game.peers[2].address.port = 0;
    var partial: server::Snapshot[3] = [one, server::Snapshot { player: 258, data: "bad", .. }, two];
    assert(game.snapshots(partial[..]) == 2);
    assert(partial[0].sent && !partial[1].sent && partial[2].sent);
    expect(a, game.peers[0], 1, "one");
    expect(b, game.peers[1], 1, maximum);
    assert(game.stats().send_errors == 1 && game.stats().packets_out == 4);
    assert(udp::wait_us(a, 0) == 0 && udp::wait_us(b, 0) == 0);

    // Credit, ordered-message priority and the sequence stream are shared
    // with regular updates. Exhaust credit until after the test.
    game.peers[0].blocked = true;
    game.peers[1].egress = channel::Budget { credit: 0, last_us: server::now_us() + 10000000 };
    assert(game.snapshots(frames[..]) == 0 && game.stats().dropped_updates == 2);
    for &f in frames { assert(!f.sent); }
    game.peers[0].blocked = false;
    assert(game.update(256, "regular"));
    expect(a, game.peers[0], 2, "regular");

    // Cross both the host's batch size and the u32 sequence wrap.
    game.peers[0].next_update = 0xfffffffe;
    var many: server::Snapshot[65] = [one; 65];
    assert(game.snapshots(many[..]) == 65);
    for &f, i in many {
        assert(f.sent);
        expect(a, game.peers[0], (0xfffffffe + i) as! u32, "one");
    }
    assert(game.peers[0].next_update == 63 && game.stats().packets_out == 70);
}

// Exercise the syscall itself. Otherwise even a completely broken native
// layout could pass exchange() through the per-datagram fallback.
fn native_prefix() {
    var sender = udp::Socket {};
    var receiver = udp::Socket {};
    let here = udp::loopback(0);
    assert(udp::open(sender, here) == 0 && udp::open(receiver, here) == 0);
    defer {
        udp::close(sender);
        udp::close(receiver);
    }
    let target = udp::loopback(receiver.port);
    var address: u8[28] = [0; 28];
    assert(udp::encode(target, true, address) == 16);
    var rows: u8[2 * server::SEND_ROW] = [0; 2 * server::SEND_ROW];
    let first = rows[..server::SEND_ROW];
    let second = rows[server::SEND_ROW..];
    first[..28].copy_from(address[..]);
    wire::put32(first, 28, 4);
    first[32..36].copy_from("test");
    second.copy_from(first);
    second[2] = 0;
    second[3] = 0;
    assert(udp::server_send_batch(rows[..], sender.fd) == 1);
    var bytes: u8[4] = [0; 4];
    var from = udp::Address {};
    assert(udp::receive(receiver, bytes[..], from) == 4 && bytes[..] == "test");
    assert(udp::wait_us(receiver, 0) == 0);
}

fn layout() {
    // The host rejects malformed row sizes, families and lengths before
    // passing any native header to the kernel, even with an invalid fd.
    var raw: u8[server::SEND_ROW * 65] = [0; server::SEND_ROW * 65];
    assert(udp::server_send_batch(raw[..], -1) == -22);
    assert(udp::server_send_batch(raw[..0], -1) == -22);
    assert(udp::server_send_batch(raw[..server::SEND_ROW - 1], -1) == -22);
    let row = raw[..server::SEND_ROW];
    wire::put32(row, 28, 1);
    assert(udp::server_send_batch(row, -1) == -22);
    row[0] = 2;
    for n in [0, 1201, 0xffffffff] {
        wire::put32(row, 28, n as u32);
        assert(udp::server_send_batch(row, -1) == -22);
    }
}

fn main() {
    layout();
    native_prefix();
    exchange(false);
    exchange(true);
    print("snapshot batch tests passed");
}
