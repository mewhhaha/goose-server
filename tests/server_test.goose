import server;
import os;

fn lifecycle() {
    var s = server::Server {};
    assert(s.poll() == server::Event.Stopped && s.wait_us() == 0);
    assert(s.listen(0, server::Config { max_players: 0, .. }) == -22);
    assert(s.listen(0, server::Config { max_players: 257, .. }) == -22);
    assert(s.listen(0, server::Config { tick_hz: 0, .. }) == -22);
    assert(s.listen(0, server::Config { tick_hz: 1001, .. }) == -22);
    assert(s.listen(0, server::Config { max_catch_up: 0, .. }) == -22);
    assert(s.listen(0, server::Config { handshakes_per_second: 0, .. }) == -22);
    assert(s.listen(0, server::Config { max_players: 256, watch_signals: true, .. }) == 0);
    let port = s.port();
    assert(port != 0 && s.peers.len == 256 && s.count == 0);
    assert(s.listen(0) == -16 && s.port() == port);
    assert(s.player_at(-1) == 0 && s.player_at(256) == 0);
    assert(!s.active(0) && !s.kick(0) && !s.update(0, "x") && !s.reliable(0, "x"));
    assert(s.accept() == 0 && s.broadcast("nothing") == 0);
    var other = server::Server {};
    assert(other.listen(port) == -98);
    assert(other.listen(0, server::Config { watch_signals: true, .. }) == -16);
    assert(other.port() == 0);
    s.close();
    s.close();
    assert(s.port() == 0 && s.count == 0 && !s.running);
    assert(other.listen(port) == 0);
    other.close();
    assert(s.listen(0, server::Config { max_players: 1, .. }) == 0);
    assert(s.peers.len == 1);
    s.close();
}

// Exercise the admission state machine with an explicit clock, including
// the exact expiry boundary and the independent handshake rate budget.
fn admission() {
    var s = server::Server {};
    let here = udp::loopback(0);
    var remote = udp::Socket {};
    assert(udp::open(remote, here) == 0);
    defer {
        udp::close(remote);
    }
    let from = udp::loopback(remote.port);
    assert(s.listen(0, server::Config { handshakes_per_second: 1, .. }) == 0);
    defer {
        s.close();
    }
    let hello = wire::Header { kind: wire::HELLO, sequence: 17, .. };
    let start = server::now_us();
    assert(!server::handshake(s, from, hello, start));
    assert(s.count == 0 && s.stats().packets_out == 1 && s.accept() == 0);
    var join = s.challenges[0].header;
    join.kind = wire::JOIN;
    assert(!server::handshake(s, from, join, start + server::CHALLENGE_US));
    for i in 50 {
        let _ = server::handshake(s, from, hello, start + server::CHALLENGE_US + i);
    }
    assert(s.stats().limited == 35 && s.count == 0);
    assert(s.stats().packets_out == 2);
    assert(!server::handshake(s, from, join, start + server::CHALLENGE_US + 1000000));
    assert(s.request == -1);
}

// A permanently overdue simulation must still read the socket. An
// unlimited stream of invalid packets must also yield back to the caller.
fn fairness() {
    var game = server::Server {};
    assert(game.listen(0, server::Config { max_players: 1, .. }) == 0);
    defer {
        game.close();
    }
    var c = udp::Socket {};
    let here = udp::loopback(0);
    assert(udp::open(c, here) == 0);
    defer {
        udp::close(c);
    }
    let target = udp::loopback(game.port());
    for _i in 2 * server::RECEIVE_BATCH {
        assert(udp::send(c, target, "invalid") == 7);
    }
    // A one-second simulated backlog. Avoid sleeping in this test.
    game.timer.origin_us = server::now_us() - 1000000;
    match game.poll() {
        Tick t => {
            assert(t.number >= 57 && game.timer.skipped >= 56);
        },
        _ => {
            abort("tick starvation");
        },
    }
    assert(game.stats().packets_in == 0);
    let _ = game.poll();
    assert(game.stats().malformed == server::RECEIVE_BATCH);
    let _ = game.poll();
    assert(game.stats().malformed == 2 * server::RECEIVE_BATCH);
}

fn main() {
    lifecycle();
    admission();
    fairness();
    print("server tests passed");
}
