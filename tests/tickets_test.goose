import server;
import server.client;
import server.tickets;

fn grants() {
    var grants: tickets::Grant[2] = [tickets::Grant {}; 2];
    var book = tickets::open(grants[..]);
    let _invalid, a = tickets::issue(book, 0);
    let _short, b = tickets::issue(book, 123, 0);
    let _long, c = tickets::issue(book, 123, 300000001);
    assert(!a && !b && !c);
    let alice, ok1 = tickets::issue(book, 1);
    let bob, ok2 = tickets::issue(book, 2);
    let _overflow, ok3 = tickets::issue(book, 3);
    assert(ok1 && ok2 && !ok3);
    assert(!wire::empty_token(alice) && !wire::same_token(alice, bob));
    assert(tickets::redeem(book, alice[..15]) == 0);
    assert(tickets::redeem(book, "not a valid code") == 0);
    let replacement, ok = tickets::issue(book, 1);
    assert(ok && tickets::redeem(book, alice[..]) == 0);
    assert(tickets::redeem(book, replacement[..]) == 1);
    assert(tickets::redeem(book, replacement[..]) == 0);
    // Reissue a later entry while an earlier one is free.
    let second, renewed = tickets::issue(book, 2);
    assert(renewed && tickets::redeem(book, bob[..]) == 0);
    assert(tickets::revoke(book, 2) && !tickets::revoke(book, 2));
    assert(tickets::redeem(book, second[..]) == 0);
    assert(tickets::redeem(book, bob[..]) == 0);
    let expired, installed = tickets::issue(book, 3);
    assert(installed);
    grants[0].expires_us = server::now_us();
    assert(tickets::redeem(book, expired[..]) == 0);
    let current, added = tickets::issue(book, 4);
    assert(added && grants[0].account == 4);
    var separate: tickets::Grant[1] = [tickets::Grant {}];
    var other = tickets::open(separate[..]);
    assert(tickets::redeem(other, current[..]) == 0);
    assert(tickets::redeem(book, current[..]) == 4);
    let previous, active = tickets::issue(book, 9);
    assert(active);
    var next_match = tickets::open(grants[..]);
    assert(tickets::redeem(next_match, previous[..]) == 0);
    var empty = tickets::open(grants[..0]);
    let _none, accepted = tickets::issue(empty, 5);
    assert(!accepted);
}

// Two different endpoints present the same ticket. Only one can join.
fn admission() {
    var game = server::Server {};
    assert(game.listen(0, server::Config { max_players: 2, .. }) == 0);
    defer {
        game.close();
    }
    game.timer.origin_us += 60000000;
    game.service_us += 60000000;
    var storage: tickets::Grant[1] = [tickets::Grant {}];
    var book = tickets::open(storage[..]);
    let token, ok = tickets::issue(book, 42);
    assert(ok);
    var first = client::Client {};
    var second = client::Client {};
    defer {
        first.close();
        second.close();
    }
    let here = udp::loopback(game.port());
    assert(first.connect(here, token[..]) == 0);
    assert(second.connect(here, token[..]) == 0);
    assert(game.poll() == server::Event.Idle);
    assert(first.poll() == client::Event.Idle && second.poll() == client::Event.Idle);
    for i in 2 {
        match game.poll() {
            Request r => {
                let account = tickets::redeem(book, r.ticket);
                if account == 0 {
                    assert(i == 1);
                    game.reject();
                } else {
                    assert(i == 0 && account == 42 && game.accept() != 0);
                }
            },
            _ => {
                abort("missing request");
            },
        }
    }
    match first.wait(100000) {
        Connected _p => {},
        _ => {
            abort("valid ticket was denied");
        },
    }
    match second.wait(100000) {
        Disconnected d => {
            assert(d.reason == wire::DENIED);
        },
        _ => {
            abort("ticket was reusable");
        },
    }
    assert(game.count == 1 && game.stats().accepted == 1 && game.stats().refused == 1);
}

fn main() {
    grants();
    admission();
    print("ticket tests passed");
}
