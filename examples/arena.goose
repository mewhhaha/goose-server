// Authoritative tag. A client submits directions and actions, never a
// position, score, elapsed time or the outcome of an interaction.
import std;
import os;
import server;
import rules;

struct Player {
    position: arena::Position = arena::Position {},
    direction: u8 = 'x',
    input_tick: i64 = 0,
    ready_tick: i64 = 0,
    score: u16 = 0,
    trail: history::History<arena::Position> = history::History<arena::Position> {},
}

fn tag(game: server::Server&, players: Player[:], id: u32) {
    let tick = game.timer.tick;
    let i = server::slot(id);
    let me .= players[i];
    if tick < me.ready_tick { return; }
    me.ready_tick = tick + arena::HZ / 2;

    // The target position in a snapshot is already old on arrival. Use
    // measured network time and cap the allowance at 150 ms. Never rewind
    // to a client-supplied timestamp or to a previous occupant of a slot.
    let target_tick = game.view_tick(id, 9);
    if target_tick < 0 { return; }
    var hit = false;
    for j in players.len {
        if i == j || game.player_at(j) == 0 { continue; }
        let then = history::lookup(players[j].trail, target_tick);
        if then && arena::distance(me.position, then.state) <= 2 {
            hit = true;
            if me.score < 65535 { me.score++; }
            break;
        }
    }
    // A full reliable window is explicit backpressure. The next snapshot
    // still carries the score, so this cosmetic reply can be discarded.
    let _ = game.reliable(id, if hit { "hit" } else { "miss" });
}

fn step(game: server::Server&, players: Player[:], tick: i64) {
    var snapshot: u8[>..] = [];
    let publish = game.snapshot_due(arena::SNAPSHOT_HZ);
    let move = timing::at_rate(game.timer, 10);
    for i in players.len {
        let id = game.player_at(i);
        if id == 0 { continue; }
        let p .= players[i];
        // At most ten cells per second. Lost input expires after 250 ms.
        if move && tick - p.input_tick <= 15 {
            arena::move(p.position, p.direction);
        }
        let _ = history::record(p.trail, tick, p.position);
        if publish {
            arena::encode(snapshot, id, p.position, p.score);
        }
    }
    if snapshot.len > 0 {
        let _ = game.broadcast(snapshot[..]);
    }
}

fn run(game: server::Server&) -> i32 {
    var trails: history::Sample<arena::Position>[16][arena::CAPACITY] =
        default<history::Sample<arena::Position>[16][arena::CAPACITY]>();
    var players: Player[arena::CAPACITY] = [Player {}; arena::CAPACITY];
    loop {
        match game.next() {
            Request r => {
                if r.ticket != arena::TICKET {
                    game.reject();
                    continue;
                }
                let id = game.accept();
                if id == 0 { continue; }
                let i = server::slot(id);
                let spawn = arena::Position {
                    (19 + 11 * i) % arena::WIDTH,
                    (7 + 3 * i) % arena::HEIGHT
                };
                players[i] = Player { position: spawn, trail: history::track(trails[i][..]), .. };
                let _ = history::record(players[i].trail, game.timer.tick, spawn);
            },
            Update u => {
                if u.data.len != 1 || !arena::direction(u.data[0]) { continue; }
                let p .= players[server::slot(u.player)];
                p.direction = u.data[0];
                p.input_tick = game.timer.tick;
            },
            Message m => {
                if m.data == "tag" {
                    tag(game, players[..], m.player);
                }
            },
            Tick t => {
                step(game, players[..], t.number);
            },
            Left l => {
                history::reset(players[server::slot(l.player)].trail);
            },
            Stopped => {
                return 0;
            },
            Error e => {
                print("socket error ", e.code);
                return 1;
            },
            Idle => {},
        }
    }
}

fn main() {
    let argv = args();
    if argv.len == 2 && (argv[1] == "--help" || argv[1] == "-h") {
        print("Usage: arena -- [endpoint]");
        print("Supply a port, IPv4:port or [IPv6]:port. Default: 127.0.0.1:7777");
        print("Use port 0 to choose a free port. Send SIGINT or SIGTERM to stop.");
        return;
    }
    if argv.len > 2 {
        write_stderr("usage: arena -- [endpoint]\n");
        exit(2);
    }
    let endpoint = if argv.len == 2 { arena::endpoint(argv[1], true) } else { udp::loopback(7777) };
    var game = server::Server {};
    let config = server::Config {
        max_players: arena::CAPACITY,
        tick_hz: arena::HZ,
        watch_signals: true,
        ..
    };
    let status = game.listen(endpoint, config);
    if status < 0 {
        print("listen failed ", status);
        exit(1);
    }
    print("ready ", game.port());
    flush_stdout();
    let result = run(game);
    game.close();
    let stats = game.stats();
    print(
        "ticks=",
        game.timer.tick,
        " skipped=",
        game.timer.skipped,
        " max_late_us=",
        game.timer.max_late_us,
        " joins=",
        stats.accepted,
        " timeouts=",
        stats.timeouts,
        " receive_errors=",
        stats.receive_errors,
        " send_errors=",
        stats.send_errors,
        " packets_in=",
        stats.packets_in,
        " packets_out=",
        stats.packets_out,
        " retries=",
        stats.retries,
        " limited=",
        stats.limited,
        " dropped_updates=",
        stats.dropped_updates
    );
    exit(result);
}
