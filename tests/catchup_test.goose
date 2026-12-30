import server.catchup;
import server.client;

// Real loopback handshakes and ordered ACKs. Move maintenance deadlines out
// of the way so only explicit pump/receive calls affect the window.
fn join(game: server::Server&, c: client::Client&) -> u32 {
    assert(c.connect(udp::loopback(game.port()), "join") == 0);
    assert(game.poll() == server::Event.Idle && c.poll() == client::Event.Idle);
    var player: u32 = 0;
    match game.poll() {
        Request r => {
            assert(r.ticket == "join");
            player = game.accept();
        },
        _ => {
            abort("missing request");
        },
    }
    match c.wait(100000) {
        Connected h => {
            assert(h.player == player && player != 0);
        },
        _ => {
            abort("missing welcome");
        },
    }
    c.service_us += 60000000;
    return player;
}

fn pending(game: const server::Server&, player: u32) -> i64 {
    let quality, ok = game.quality(player);
    assert(ok);
    return quality.pending;
}

fn fragment(c: client::Client&, rx: transfer::Stream&, out: u8[:], complete: bool) {
    match c.wait(100000) {
        Message m => {
            let result = transfer::receive(rx, m.data, out);
            if complete {
                assert(result == transfer::Result.Complete);
            }
            else {
                assert(result == transfer::Result.Partial);
            }
        },
        _ => {
            abort("missing checkpoint fragment");
        },
    }
}

// One command increments the first byte of this test world.
fn record(log: catchup::Recent&, world: u8[:]) {
    var t = lockstep::Turn {
        players: 1,
        number: log.cursor.turn + 1,
        before: lockstep::checksum(world),
        ..
    };
    t.commands[0].number = t.number;
    t.commands[0].data.push(1);
    world[0]++;
    t.after = lockstep::checksum(world);
    assert(catchup::append(log, t));
    assert(!catchup::append(log, t));
}

fn turn(c: client::Client&, local: lockstep::Cursor&, world: u8[:]) {
    match c.wait(100000) {
        Message m => {
            var t = lockstep::Turn {};
            assert(lockstep::decode(m.data, t) && lockstep::expected(local, t));
            assert(t.commands[0].data.len == 1);
            world[0] += t.commands[0].data[0];
            assert(lockstep::verify(local, t, lockstep::checksum(world)));
        },
        _ => {
            abort("missing turn");
        },
    }
}

const LARGE: i64 = transfer::BLOCK * (ordered::WINDOW + 1) + 3;

fn backpressure(game: server::Server&, c: client::Client&, id: u32) {
    var checkpoint: u8[LARGE] = [0; LARGE];
    for &byte, i in checkpoint { byte = i as! u8; }
    var world = checkpoint;
    var copy: u8[LARGE] = [0; LARGE];
    var local = lockstep::Cursor { 1, 120, lockstep::checksum(checkpoint[..]) };
    var records: catchup::Record[4] = [catchup::Record {}; 4];
    var log = catchup::recent(records[..], local);
    var link = catchup::Link {};
    var rx = transfer::Stream {};
    assert(!catchup::start(link, log, "wrong"));
    assert(catchup::pump(link, log, checkpoint[..], game, id) == catchup::Status.Rebase);
    assert(catchup::start(link, log, checkpoint[..]));
    assert(catchup::pump(link, log, checkpoint[..], game, id, 0) == catchup::Status.Pending);
    assert(link.stream.offset == 0 && pending(game, id) == 0);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 2) == catchup::Status.Pending);
    assert(link.stream.offset == 2 * transfer::BLOCK && pending(game, id) == 2);
    let partial_link = link;
    record(log, world[..]);
    assert(!catchup::start(link, log, world[..]) && link == partial_link);
    assert(catchup::pump(link, log, checkpoint[..], game, id, -1) == catchup::Status.Pending);
    assert(link == partial_link && pending(game, id) == 2);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 100) == catchup::Status.Pending);
    assert(link.stream.offset == ordered::WINDOW * transfer::BLOCK);
    let stalled = link;
    assert(catchup::pump(link, log, checkpoint[..], game, id) == catchup::Status.Pending);
    assert(link == stalled && pending(game, id) == ordered::WINDOW);

    // Independent peers have independent windows. The stalled transfer
    // must not prevent a new client from obtaining its own checkpoint.
    var other = client::Client {};
    defer {
        other.close();
    }
    let second = join(game, other);
    var fast = catchup::Link {};
    assert(catchup::start(fast, log, world[..]));
    assert(catchup::pump(fast, log, world[..], game, second, 1) == catchup::Status.Pending);
    var partial = transfer::Stream {};
    fragment(other, partial, copy[..], false);
    assert(game.poll() == server::Event.Idle);
    assert(pending(game, second) == 0 && pending(game, id) == ordered::WINDOW);
    assert(game.kick(second));
    assert(catchup::pump(fast, log, world[..], game, second) == catchup::Status.Closed);

    // Free exactly two slots. The checkpoint finishes but the first turn
    // must wait for another ACK, preserving its own cursor.
    fragment(c, rx, copy[..], false);
    fragment(c, rx, copy[..], false);
    assert(game.poll() == server::Event.Idle && pending(game, id) == ordered::WINDOW - 2);
    record(log, world[..]);
    assert(catchup::pump(link, log, checkpoint[..], game, id) == catchup::Status.Pending);
    assert(transfer::done(link.stream) && link.completed == local.turn);
    for i in ordered::WINDOW {
        fragment(c, rx, copy[..], i + 1 == ordered::WINDOW);
    }
    assert(copy == checkpoint && game.poll() == server::Event.Idle);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 0) == catchup::Status.Pending);
    assert(link.completed == 120 && pending(game, id) == 0);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 1) == catchup::Status.Pending);
    assert(link.completed == 121 && pending(game, id) == 1);
    assert(catchup::pump(link, log, checkpoint[..], game, id) == catchup::Status.Current);
    assert(catchup::pump(link, log, checkpoint[..], game, id) == catchup::Status.Current);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 0) == catchup::Status.Current);
    assert(link.completed == 122 && pending(game, id) == 2);
    turn(c, local, copy[..]);
    turn(c, local, copy[..]);
    assert(local == log.cursor && copy == world && c.poll() == client::Event.Idle);
    assert(game.poll() == server::Event.Idle && pending(game, id) == 0);
}

fn expiry(game: server::Server&, c: client::Client&, id: u32) {
    var world: u8[1] = [9];
    var copy: u8[1] = [0];
    var local = lockstep::Cursor { 1, 200, lockstep::checksum(world[..]) };
    var records: catchup::Record[2] = [catchup::Record {}; 2];
    let empty = catchup::recent(records[..0], local);
    var link = catchup::Link {};
    assert(!catchup::start(link, empty, world[..]));
    var log = catchup::recent(records[..], local);
    assert(catchup::start(link, log, world[..]));
    assert(catchup::pump(link, log, world[..], game, id) == catchup::Status.Current);
    var rx = transfer::Stream {};
    fragment(c, rx, copy[..], true);
    assert(game.poll() == server::Event.Idle && copy == world);
    let stale = link;

    // Ring length two cannot retain three turns. Sending just the newer
    // turns would leave an undetectable simulation gap without verification.
    for _i in 3 { record(log, world[..]); }
    assert(catchup::pump(link, log, copy[..], game, id) == catchup::Status.Rebase);
    assert(!catchup::start(link, log, copy[..]));
    assert(link == stale && pending(game, id) == 0);

    // Rebase at 203 and add exactly two more turns. A two-message pass
    // can enqueue the new checkpoint and one turn, then must yield.
    let checkpoint = world;
    local = log.cursor;
    assert(catchup::start(link, log, checkpoint[..]));
    assert(link.stream.id != stale.stream.id && link.completed == 203);
    record(log, world[..]);
    record(log, world[..]);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 2) == catchup::Status.Pending);
    assert(link.completed == 204 && pending(game, id) == 2);
    assert(catchup::pump(link, log, checkpoint[..], game, id, 1) == catchup::Status.Current);
    assert(link.completed == 205 && pending(game, id) == 3);
    rx = transfer::Stream {};
    fragment(c, rx, copy[..], true);
    assert(rx.id == link.stream.id && copy == checkpoint);
    turn(c, local, copy[..]);
    turn(c, local, copy[..]);
    assert(copy == world && local == log.cursor && c.poll() == client::Event.Idle);
    assert(game.poll() == server::Event.Idle && pending(game, id) == 0);
}

fn local_only() {
    // A sparse 64-seat record might fit, but the next full turn would
    // exceed the ordered message limit. Reject the stream at setup.
    let cursor = lockstep::Cursor { 64, 0, lockstep::checksum("x") };
    var records: catchup::Record[1] = [catchup::Record {}; 1];
    var log = catchup::recent(records[..], cursor);
    var link = catchup::Link {};
    assert(!catchup::start(link, log, "x"));
    var t = lockstep::Turn { players: 64, number: 1, before: cursor.checksum, .. };
    assert(lockstep::expected(cursor, t) && !catchup::append(log, t));
    for &order in t.commands {
        order.number = 1;
        order.data.append("0123456789");
    }
    assert(lockstep::expected(cursor, t) && !catchup::append(log, t));
    assert(log.cursor == cursor && records[0].size == 0);
}

fn main() {
    local_only();
    var game = server::Server {};
    // Exercise the message window independently of the byte budget.
    let policy = channel::Policy { bytes_per_second: 1000000, .. };
    assert(game.listen(0, server::Config { max_players: 2, policy: policy, .. }) == 0);
    defer {
        game.close();
    }
    game.timer.origin_us += 60000000;
    game.service_us += 60000000;
    var c = client::Client {};
    defer {
        c.close();
    }
    let id = join(game, c);
    backpressure(game, c, id);
    expiry(game, c, id);
    print("catchup tests passed");
}
