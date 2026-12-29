// A small, independent-protocol test target. Bind an ephemeral loopback port.
import os;
import server;

fn main() {
    var game = server::Server {};
    let policy = channel::Policy { ping_us: 100000, timeout_us: 1000000, .. };
    let config = server::Config { max_players: 2, policy: policy, watch_signals: true, .. };
    assert(game.listen(0, config) == 0);
    defer {
        game.close();
    }
    print("ready ", game.port());
    flush_stdout();
    loop {
        match game.next() {
            Request r => {
                if r.ticket == "play" { let _ = game.accept(); }
                else { game.reject(); }
            },
            Update u => {
                let _ = game.update(u.player, u.data);
            },
            Message m => {
                let _ = game.reliable(m.player, m.data);
            },
            Tick _t => {},
            Left _l => {},
            Stopped => {
                break;
            },
            Error e => {
                print("socket error ", e.code);
                abort("failed");
            },
            Idle => {
                abort("unexpected idle");
            },
        }
    }
}
