import server;
import server.client;
import binary;

// Freeze the scheduler while the tests deliberately lose packets and
// advance retry deadlines. The datagrams themselves go through Linux UDP.
fn start(game: server::Server&) {
    assert(game.listen(0, server::Config { max_players: 2, .. }) == 0);
    game.timer.origin_us += 60000000;
    game.service_us += 60000000;
}

fn discard(socket: udp::Socket, expected: u8) {
    var from = udp::Address {};
    var packet: u8[1200] = [0; 1200];
    let size = udp::receive(socket, packet[..], from);
    var h = wire::Header {};
    assert(size >= 32 && wire::decode(packet[..size], h) && h.kind == expected);
}

fn join(game: server::Server&, c: client::Client&, lose: bool) -> u32 {
    let target = udp::loopback(game.port());
    assert(c.connect(target, "ticket") == 0);
    assert(c.connect(target) == -16);
    assert(!c.connected() && !c.update("x") && !c.reliable("x"));
    if lose {
        discard(game.io.socket, wire::HELLO);
        c.service_us = 0;
        assert(c.poll() == client::Event.Idle);
    }
    assert(game.poll() == server::Event.Idle);
    assert(c.poll() == client::Event.Idle);
    if lose {
        discard(game.io.socket, wire::JOIN);
        c.service_us = 0;
        assert(c.poll() == client::Event.Idle);
    }
    var id: u32 = 0;
    match game.poll() {
        Request r => {
            assert(r.ticket == "ticket" && r.from.port == c.io.socket.port);
            id = game.accept();
            assert(id != 0 && game.accept() == 0);
        },
        _ => {
            abort("missing request");
        },
    }
    if lose {
        discard(c.io.socket, wire::WELCOME);
        c.service_us = 0;
        assert(c.poll() == client::Event.Idle);
        assert(game.poll() == server::Event.Idle);
    }
    match c.wait(100000) {
        Connected hello => {
            assert(hello.hz == 60 && hello.player == id);
        },
        _ => {
            abort("missing welcome");
        },
    }
    assert(game.active(id) && c.connected());
    assert(c.playback.latest_tick == 0 && c.render_tick(20) == 0.0);
    assert(game.player_at(server::slot(id)) == id);
    return id;
}

fn check_delivery() {
    var game = server::Server {};
    start(game);
    defer {
        game.close();
    }
    var a = client::Client {};
    var b = client::Client {};
    defer {
        a.close();
        b.close();
    }
    let first = join(game, a, true);
    let second = join(game, b, false);
    assert(game.count == 2 && game.stats().accepted == 2 && first != second);
    assert(a.update("input", 321));
    match game.poll() {
        Update u => {
            assert(u.player == first && u.tick == 321 && u.data == "input");
            assert(game.broadcast(u.data) == 2);
            assert(u.data == "input");
        },
        _ => {
            abort("missing input");
        },
    }
    match a.wait(100000) {
        Update u => {
            assert(u.data == "input" && u.tick == 0);
        },
        _ => {
            abort("missing first broadcast");
        },
    }
    match b.wait(100000) {
        Update u => {
            assert(u.data == "input" && u.sequence == 0);
        },
        _ => {
            abort("missing second broadcast");
        },
    }
    assert(game.poll() == server::Event.Idle);
    assert(a.poll() == client::Event.Idle && a.quality().latency.samples == 1);

    // Empty and oversized writes consume neither a sequence nor a slot.
    let large: u8[1169] = [9; 1169];
    assert(!a.reliable("") && !a.reliable(large[..513]));
    assert(!game.update(first, large[..]));
    for i in ordered::WINDOW {
        let data: u8[1] = [i as u8];
        assert(a.reliable(data[..]));
    }
    assert(!a.reliable("full"));
    assert(a.quality().pending == ordered::WINDOW);
    for i in ordered::WINDOW {
        match game.poll() {
            Message m => {
                assert(m.player == first && m.data.len == 1 && m.data[0] == i);
                assert(game.reliable(first, m.data));
            },
            _ => {
                abort("missing client message");
            },
        }
    }
    for i in ordered::WINDOW {
        match a.wait(100000) {
            Message m => {
                assert(m.data.len == 1 && m.data[0] == i);
            },
            _ => {
                abort("missing server message");
            },
        }
    }
    assert(a.quality().pending == 0 && game.poll() == server::Event.Idle);
    let net, ok = game.quality(first);
    assert(ok && net.pending == 0 && net.updates == 1);
    assert(game.kick(first) && !game.kick(first));
    match a.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::KICKED);
        },
        _ => {
            abort("missing kick");
        },
    }
    let third = join(game, a, false);
    assert(third != first && server::slot(third) == server::slot(first));
    assert(!game.update(first, "old") && !game.reliable(first, "old"));
    assert(game.update(third, "new"));
    match a.wait(100000) {
        Update u => {
            assert(u.data == "new" && u.sequence == 0);
        },
        _ => {
            abort("missing new player's first update");
        },
    }
    b.close();
    match game.poll() {
        Left l => {
            assert(l.player == second && l.reason == wire::QUIT);
        },
        _ => {
            abort("missing departure");
        },
    }
    assert(game.count == 1 && !game.active(second));
    game.close();
    match a.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::SHUTDOWN);
        },
        _ => {
            abort("missing shutdown");
        },
    }
    assert(!a.connected() && game.count == 0);
}

fn unanswered() {
    var game = server::Server {};
    start(game);
    defer {
        game.close();
    }
    var c = client::Client {};
    defer {
        c.close();
    }
    let target = udp::loopback(game.port());
    let large: u8[257] = [9; 257];
    assert(c.connect(target, large[..]) == -22);
    assert(c.connect(udp::loopback(0)) == -22);
    assert(c.connect(target, "ignored") == 0);
    assert(game.poll() == server::Event.Idle);
    assert(c.poll() == client::Event.Idle);
    match game.poll() {
        Request _r => {},
        _ => {
            abort("missing request");
        },
    }
    assert(game.poll() == server::Event.Idle);
    match c.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::DENIED);
        },
        _ => {
            abort("unanswered requests must be refused");
        },
    }
    assert(game.count == 0 && game.accept() == 0 && game.stats().refused == 1);
    assert(c.connect(target) == 0);
    c.deadline_us = 0;
    match c.poll() {
        Disconnected d => {
            assert(d.reason == wire::TIMEOUT);
        },
        _ => {
            abort("missing handshake deadline");
        },
    }
    assert(!c.connected() && c.wait(0) == client::Event.Idle);
}

fn draining() {
    var game = server::Server {};
    start(game);
    defer {
        game.close();
    }
    var a = client::Client {};
    var b = client::Client {};
    defer {
        a.close();
        b.close();
    }
    let id = join(game, a, false);
    game.timer.tick = 100;
    game.timer.previous_tick = 99;
    assert(game.rewind_tick(0, 8) == -1);
    assert(game.rewind_tick(id, 8) == 100);
    timing::observe(game.peers[server::slot(id)].latency, 100000);
    assert(game.rewind_tick(id, 8) == 97);
    assert(game.rewind_tick(id, 8, 100000) == 92);
    assert(game.view_tick(0, 20) == -1);
    assert(game.view_tick(id, 20) == 94);
    assert(game.view_tick(id, 20, 20) == 88);
    assert(game.view_tick(id, 8, 20) == 92);
    game.begin_drain();
    assert(!game.accepting && game.running && game.active(id));
    assert(b.connect(udp::loopback(game.port()), "ticket") == 0);
    assert(game.poll() == server::Event.Idle && b.poll() == client::Event.Idle);
    assert(game.poll() == server::Event.Idle);
    match b.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::DENIED);
        },
        _ => {
            abort("a draining game cannot admit new players");
        },
    }
    assert(game.broadcast("finish") == 1);
    match a.wait(100000) {
        Update u => {
            assert(u.data == "finish" && u.tick == 100);
        },
        _ => {
            abort("existing player lost during drain");
        },
    }
    assert(a.playback.latest_tick == 100);
    let at = a.render_tick(20);
    assert(at >= 94.0 && at <= 100.0);
    assert(game.count == 1);
}

// The client predicts three moves immediately. The first is lost and the
// server blocks the second. Its first snapshot supersedes both commands.
// Only the third input should be replayed over that corrected position.
fn prediction_round_trip() {
    var game = server::Server {};
    start(game);
    defer {
        game.close();
    }
    var c = client::Client {};
    defer {
        c.close();
    }
    let player = join(game, c, false);
    var storage: prediction::Input<u8>[8] = default<prediction::Input<u8>[8]>();
    var moves = prediction::track(storage[..]);
    var x: i64 = 10;
    let _unused, accepted = c.input("");
    assert(!accepted);
    for i in 3 {
        let sequence, sent = c.input("d");
        assert(sent && sequence == i);
        assert(prediction::save(moves, sequence, 'd'));
        x++;
    }
    assert(x == 13);
    discard(game.io.socket, wire::UPDATE);
    for i in 1..3 {
        match game.poll() {
            Update input => {
                assert(input.player == player && input.sequence == i && input.data == "d");
                var snapshot: u8[5] = [0; 5];
                wire::put32(snapshot[..], 0, input.sequence);
                snapshot[4] = if i == 1 { 10 } else { 11 };
                assert(game.update(player, snapshot[..]));
            },
            _ => {
                abort("missing player movement");
            },
        }
        match c.wait(100000) {
            Update state => {
                assert(state.data.len == 5);
                let last = binary::u32le(state.data, 0);
                assert(prediction::confirm(moves, last) == 3 - i);
                x = state.data[4];
                for j in moves.len {
                    let step = prediction::pending(moves, j);
                    if step && step.command == 'd' { x++; }
                }
                assert(x == 11 && moves.len == 2 - i);
            },
            _ => {
                abort("missing authoritative state");
            },
        }
    }
    // A final lost movement update would otherwise keep replaying forever.
    // Send and save a neutral input even after movement has stopped.
    assert(game.poll() == server::Event.Idle); // drain any outstanding PING
    let seq, sent = c.input("d");
    assert(sent && prediction::save(moves, seq, 'd'));
    discard(game.io.socket, wire::UPDATE);
    let stop, accepted_stop = c.input("x");
    assert(accepted_stop && prediction::save(moves, stop, 'x'));
    match game.poll() {
        Update u => {
            assert(u.sequence == stop && u.data == "x");
            var confirmation: u8[4] = [0; 4];
            wire::put32(confirmation[..], 0, u.sequence);
            assert(game.update(player, confirmation[..]));
        },
        _ => {
            abort("missing neutral input");
        },
    }
    match c.wait(100000) {
        Update state => {
            assert(prediction::confirm(moves, binary::u32le(state.data, 0)) == 2);
            assert(moves.len == 0);
        },
        _ => {
            abort("missing confirmation for neutral input");
        },
    }
}

// A wrap at the end of the handle generation space must not produce the
// zero sentinel. The following join must still reject the old generation.
fn handle_wrap() {
    var game = server::Server {};
    start(game);
    defer {
        game.close();
    }
    game.generations[0] = 0xffffff00;
    var c = client::Client {};
    defer {
        c.close();
    }
    let old = join(game, c, false);
    assert(old == 256 && game.kick(old));
    c.close();
    assert(game.poll() == server::Event.Idle);
    let next = join(game, c, false);
    assert(next == 512 && !game.active(old) && game.active(next));
    assert(!game.update(old, "old") && !game.reliable(old, "old"));
    assert(!game.kick(old) && game.count == 1);
}

fn main() {
    check_delivery();
    prediction_round_trip();
    handle_wrap();
    unanswered();
    draining();
    print("client tests passed");
}
