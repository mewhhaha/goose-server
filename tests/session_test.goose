import server.session;

fn handshake(
    s: server::Server&,
    c: client::Client&,
    seats: session::Seat[:],
    fresh: u64 = 0,
    authenticated: bool = false
) -> i64 {
    assert(s.poll() == server::Event.Idle);
    assert(c.poll() == client::Event.Idle);
    match s.poll() {
        Request r => {
            if authenticated {
                return session::reauthorize(s, seats, fresh);
            }
            if fresh != 0 {
                return session::join(s, seats, fresh);
            }
            return session::resume(s, seats, r.ticket);
        },
        _ => {
            abort("missing request");
        },
    }
}

fn claim(c: client::Client&, player: u32) -> session::Credential {
    match c.wait(100000) {
        Connected h => {
            assert(h.player == player);
        },
        _ => {
            abort("missing welcome");
        },
    }
    var key = session::Credential {};
    match c.wait(100000) {
        Message m => {
            assert(session::remember(key, m.data));
        },
        _ => {
            abort("missing credential");
        },
    }
    return key;
}

fn denied(c: client::Client&) {
    match c.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::DENIED);
        },
        _ => {
            abort("should refuse");
        },
    }
}

fn main() {
    var s = server::Server {};
    assert(s.listen(0, server::Config { max_players: 1, allow_replacement: true, .. }) == 0);
    defer {
        s.close();
    }
    s.timer.origin_us += 60000000;
    s.service_us += 60000000;
    var a = client::Client {};
    var b = client::Client {};
    defer {
        a.close();
        b.close();
    }
    let here = udp::loopback(s.port());
    var seats: session::Seat[1] = [session::Seat {}];
    var empty = session::Credential {};
    assert(session::index(empty) == -1 && session::reconnect(a, here, empty) == -22);
    assert(!session::remember(empty, "bad"));
    assert(a.connect(here, "new") == 0);
    assert(handshake(s, a, seats[..], 42) == 0);
    let first = seats[0].player;
    let key = claim(a, first);
    assert(session::index(key) == 0 && seats[0].account == 42);
    var wrong = key;
    wrong.bytes[5] ^= 1;
    assert(session::reconnect(b, here, wrong) == 0);
    assert(handshake(s, b, seats[..]) == -1);
    denied(b);
    assert(s.active(first) && s.count == 1);
    // Lost departure or connection change while the old client is live.
    assert(session::reconnect(b, here, key) == 0);
    assert(handshake(s, b, seats[..]) == 0);
    let second = seats[0].player;
    let rotated = claim(b, second);
    assert(first != second && !s.active(first) && s.active(second));
    assert(session::leave(seats[..], first) == -1);
    match a.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::KICKED);
        },
        _ => {
            abort("old connection not retired");
        },
    }
    assert(session::reconnect(a, here, key) == 0);
    assert(handshake(s, a, seats[..]) == -1);
    denied(a);
    assert(s.active(second));
    b.close();
    match s.poll() {
        Left l => {
            assert(session::leave(seats[..], l.player) == 0);
        },
        _ => {
            abort("expected disconnect");
        },
    }
    assert(a.connect(here, "new") == 0);
    assert(handshake(s, a, seats[..], 88) == -1);
    denied(a);
    assert(session::reconnect(b, here, rotated) == 0);
    assert(handshake(s, b, seats[..]) == 0);
    let third = seats[0].player;
    let last = claim(b, third);
    assert(s.kick(third) && session::leave(seats[..], third) == 0);
    seats[0].until_us = server::now_us();
    assert(session::reconnect(a, here, last) == 0);
    assert(handshake(s, a, seats[..]) == -1);
    denied(a);
    assert(a.connect(here, "new") == 0);
    assert(handshake(s, a, seats[..], 77) == 0 && seats[0].account == 77);
    assert(session::occupied(seats[..], server::now_us()));
    // A lost key permits recovery only with a fresh trusted identity grant.
    var fresh = client::Client {};
    defer {
        fresh.close();
    }
    assert(fresh.connect(here, "new grant") == 0);
    assert(handshake(s, fresh, seats[..], 78, true) == -1);
    denied(fresh);
    let active = seats[0].player;
    assert(fresh.connect(here, "new grant") == 0);
    assert(handshake(s, fresh, seats[..], 77, true) == 0);
    assert(!s.active(active) && s.count == 1 && seats[0].account == 77);
    let replacement = claim(fresh, seats[0].player);
    assert(session::index(replacement) == 0);
    assert(session::leave(seats[..], seats[0].player, 0) == 0);
    assert(!session::occupied(seats[..], server::now_us()));
    assert(!session::reserved(seats[0], 0));
    print("session tests passed");
}
