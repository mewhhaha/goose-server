# goose-server

Build an authoritative multiplayer game in Goose. A single event loop handles UDP, player admission, a fixed simulation clock, and reliable messages. Your game owns the rules, state, and snapshot format.

- **Admission** can use one-time tickets linked to your game's account IDs. Unanswered requests are denied.
- **Inputs and snapshots** use a sequenced stream. Late packets cannot overwrite newer state.
- **Actions** have a separate ordered stream with acknowledgments, selective retries, and a bounded queue. Snapshots can be delivered while an earlier action awaits a retry.
- **Latency** is measured for each player. Use the round-trip time, jitter, and recent loss estimate to tune interpolation, or rewind a bounded history for hit tests.
- **Client prediction** lets a player see local movement immediately, then replay only unconfirmed inputs over the server's corrected position.
- **Overload** has explicit limits on player count, pending challenges, retries, packet rate, outgoing bytes, and catch-up steps. You can inspect drops, retries, and skipped ticks.

The library, optional client, Linux host extension, and example game are Goose source. [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm) compiles them to Wasm64 and [mewhhaha/wtime](https://github.com/mewhhaha/wtime) compiles the modules into static Linux executables.

**Network boundary.** The default listener is IPv4 loopback. The protocol is plaintext UDP. Use an authenticated, encrypted network or a trusted datagram gateway for remote play. Validate admission tickets and game inputs in your application. Read [deployment and security](docs/operations.md) before exposing a service.

## Try a game

On Linux x86-64, use Bash, curl, tar, gzip, and GNU coreutils. The first build downloads and checks two pinned release archives. Later builds can run offline.

```sh
./play.sh
```

This launches a private tag match with a bot. You are `@`, opponents are `o`. Press **W A S D** to move, **X** to stop, **Space** to tag within two cells, and **Q** to quit. The status line shows RTT, jitter, and snapshot loss. Use a terminal at least 60 columns wide and 21 rows tall.

For a shared local match, start the server once and join from other terminals.

```sh
./build.sh
./build/arena -- 7777        # terminal 1
./play.sh 7777               # terminal 2
./build/client -- 7777 bot 30  # optional bot for 30 seconds
```

On an authenticated private network you can substitute an address such as `10.8.0.1:7777` or `[fd00::1]:7777` for a bare port. The server must own the address you select.

The [arena](examples/arena.goose) simulates at 60 Hz and broadcasts at 20 Hz. It accepts directions, expires stale input, caps movement, and scores tags against recent server positions. The [client](examples/client.goose) uses the same protocol as a bot or an interactive player.

## Write a server

Save this as `game.goose`. This small loopback example echoes the newest input immediately and handles actions in order. The ticket is a demo version marker.

```goose
import server;

fn main() {
    var game = server::Server {};
    let cfg = server::Config { max_players: 16, tick_hz: 60, watch_signals: true, .. };
    let rc = game.listen(7777, cfg);
    if rc < 0 { print("listen failed ", rc); exit(1); }
    defer { game.close(); }
    loop {
        match game.next() {
            Request r => {
                if r.ticket == "demo-v1" { let _ = game.accept(); }
                else { game.reject(); }
            },
            Update u => { let _ = game.update(u.player, u.data); },
            Message m => {
                if !game.reliable(m.player, m.data) { let _ = game.kick(m.player); }
            },
            Tick t => { /* Step the world at t.number. */ },
            Left l => { print("left ", l.player); },
            Stopped => { break; },
            Error e => { print("socket error ", e.code); break; },
            Idle => {},
        }
    }
}
```

```sh
./build.sh game.goose
./build/game
```

Keep your code in a separate project if you prefer. Run `/path/to/goose-server/build.sh path/to/main.goose` to stage the library alongside your modules. Pass `BUILD_DIR="$PWD/out"` to choose the destination. The build leaves your source files unchanged.

## Verify and measure

```sh
./test.sh
OPT=-O0 ./test.sh
./bench.sh --players 64 --hz 60 --size 32 --seconds 10
./bench.sh --players 64 --hz 60 --snapshot-hz 20 --seconds 10
```

The tests and benchmark runner also use Python 3.10+ and its standard library. The suite runs native Goose tests, an independent UDP peer, and a real match with deliberate packet loss, delay, and reordering. The benchmark runs a compiled server and load generator in separate processes. Measure either immediate round trips or the time to the next authoritative snapshot. Both modes report percentiles, skipped ticks, CPU time, and peak resident memory. For a longer session with player turnover and sudden disconnects, run `python3 -B tests/soak.py` after the native build.

| Guide | What it covers |
| --- | --- |
| [Game API](docs/api.md) | Configuration, event lifetimes, player handles, sending, interpolation, lag compensation |
| [Wire protocol v1](docs/protocol.md) | Implement a client in another language, including handshake, packet formats, and retry rules |
| [Deployment and security](docs/operations.md) | Toolchain, ARM64, trusted networking, resource limits, shutdown, and monitoring |
| [Performance](docs/performance.md) | How to run and interpret the loopback benchmark |
