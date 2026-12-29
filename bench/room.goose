// Two local baseline workloads. Echo returns every accepted UPDATE at once.
// Snapshot mode broadcasts the last processed sequence of every player in
// one packet on scheduled ticks. Keep the game logic tiny in both modes.
import std;
import os;
import server;

fn main() {
    let argv = args();
    assert(argv.len == 3);
    let players, valid = parse_int(argv[1]);
    let hz, ok = parse_int(argv[2]);
    assert(valid && players >= 1 && players <= server::MAX_PLAYERS);
    assert(ok && hz >= 0 && hz <= 60);
    var snapshot: u8[4 * server::MAX_PLAYERS] = [255; 4 * server::MAX_PLAYERS];
    var inputs: i64 = 0;
    var broadcasts: i64 = 0;
    var game = server::Server {};
    let config = server::Config {
        max_players: 256,
        handshakes_per_second: 1024,
        watch_signals: true,
        ..
    };
    assert(game.listen(0, config) == 0);
    defer {
        game.close();
    }
    print("ready ", game.port());
    flush_stdout();
    loop {
        match game.next() {
            Request r => {
                if r.ticket == "play" && game.count < players { let _ = game.accept(); }
                else { game.reject(); }
            },
            Update u => {
                inputs++;
                if hz == 0 {
                    let _ = game.update(u.player, u.data);
                } else {
                    wire::put32(snapshot[..], server::slot(u.player) * 4, u.sequence);
                }
            },
            Tick _t => {
                if hz > 0 && inputs > 0 && game.snapshot_due(hz) {
                    let _ = game.broadcast(snapshot[..4 * players]);
                    broadcasts++;
                }
            },
            Stopped => {
                break;
            },
            Error e => {
                print("socket error ", e.code);
                exit(1);
            },
            _ => {},
        }
    }
    let stats = game.stats();
    print(
        "ticks=",
        game.timer.tick,
        " skipped=",
        game.timer.skipped,
        " max_late_us=",
        game.timer.max_late_us,
        " inputs=",
        inputs,
        " broadcasts=",
        broadcasts,
        " limited=",
        stats.limited,
        " dropped_updates=",
        stats.dropped_updates,
        " receive_errors=",
        stats.receive_errors,
        " send_errors=",
        stats.send_errors
    );
}
