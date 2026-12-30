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
fn fairness(preserve: bool) {
    var game = server::Server {};
    assert(game.listen(0, server::Config { max_players: 1, preserve_ticks: preserve, .. }) == 0);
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
            if preserve {
                assert(t.number == 1 && game.timer.skipped == 0 && game.timer.behind >= 59);
            } else {
                assert(t.number >= 57 && game.timer.skipped >= 56);
            }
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

// A busy catch-up pass gets one room's worth of datagrams, then has to
// simulate. An empty socket ends the pass without delaying the next tick.
fn catch_up_burst() {
    var game = server::Server {};
    assert(game.listen(0, server::Config { max_players: 3, preserve_ticks: true, .. }) == 0);
    defer {
        game.close();
    }
    var remote = udp::Socket {};
    let loopback = udp::loopback(0);
    assert(udp::open(remote, loopback) == 0);
    defer {
        udp::close(remote);
    }
    let now = server::now_us();
    game.timer.origin_us = now - 1000000;
    game.service_us = now + 60000000;
    game.count = 3;
    for &p, i in game.peers {
        p.player = 256 + i as u32;
        p.token[0] = (1 + i) as u8;
        p.address = udp::loopback(remote.port);
    }
    let target = udp::loopback(game.port());
    var packet: u8[wire::MTU] = [0; wire::MTU];
    for turn in 2 {
        for &peer in game.peers {
            let h = channel::packet(peer, wire::UPDATE, turn as u32);
            let n = wire::encode(packet[..], h, "input");
            assert(n > 0 && udp::send(remote, target, packet[..n]) == n);
        }
    }
    for turn in 2 {
        match game.poll() {
            Tick t => {
                assert(t.number == turn + 1);
            },
            _ => {
                abort("input stream starved the simulation");
            },
        }
        for i in 3 {
            match game.poll() {
                Update u => {
                    assert(u.player == 256 + i && u.sequence == turn && u.data == "input");
                },
                _ => {
                    abort("catch-up step starved a queued input");
                },
            }
        }
    }
    for tick in 3..6 {
        match game.poll() {
            Tick t => {
                assert(t.number == tick);
            },
            _ => {
                abort("waited for unavailable input");
            },
        }
    }
}

fn main() {
    lifecycle();
    admission();
    fairness(false);
    fairness(true);
    catch_up_burst();
    print("server tests passed");
}
