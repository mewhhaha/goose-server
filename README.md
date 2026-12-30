# goose-server

Build an authoritative multiplayer game in Goose. A single event loop handles UDP, player admission, a fixed simulation clock, and reliable messages. Your game owns the rules, state, and snapshot format.

- **Admission** can use one-time tickets linked to your game's account IDs. Unanswered requests are denied.
- **Inputs and snapshots** use a sequenced stream. Late packets cannot overwrite newer state.
- **Actions** have a separate ordered stream with acknowledgments, selective retries, and a bounded queue. Snapshots can be delivered while an earlier action awaits a retry.
- **Latency** is measured for each player. Use the round-trip time, jitter, and recent loss estimate to tune interpolation, or rewind a bounded history for hit tests.
- **Client prediction** lets a player see local movement immediately, then replay only unconfirmed inputs over the server's corrected position.
- **Overload** has explicit limits on player count, pending challenges, retries, packet rate and outgoing bytes. Choose bounded catch-up or retain every simulation tick. Track backlog, lateness and skipped steps.

The library, optional client, Linux host extension and all three example games are Goose source. [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm) compiles them to Wasm64 and [mewhhaha/wtime](https://github.com/mewhhaha/wtime) compiles the modules into static Linux executables.

**Keep the game socket private.** The default listener is IPv4 loopback. Raw game traffic is plaintext UDP. For remote play, use the included [QUIC DATAGRAM and TLS 1.3 gateway](docs/secure.md) or an authenticated private network. Validate admission tickets and game inputs in your application. Read [deployment and security](docs/operations.md) before exposing a service.

## Choose a game model

On Linux x86-64, use Bash, curl, tar, gzip and GNU coreutils. The first build downloads and checks two pinned release archives. Later builds can run offline.

| Game | Simulation | What to reuse |
| --- | --- | --- |
| [RTS](docs/rts.md) | 20 Hz, 8 seats, 16–8,192 units | Scheduled orders, deterministic lockstep, shared navigation fields, collision avoidance, desync repair and catch-up |
| [FPS](docs/fps.md) | 60 Hz, up to 64 seats, 20–60 snapshots/s | Redundant inputs, predicted movement, reconciliation, interpolated opponents, hitbox rewind, private delta snapshots and batched sends |
| [Tag](examples/arena.goose) | 60 Hz, 20 snapshots/s | A small interactive terminal game with an authoritative server and bot client |

Start a complete headless match with Python 3.10+ and the standard library. The runner builds both games, launches separate compiled players, exercises reconnection and verifies an entire replay. Add `--impaired` to delay and drop packets on one connection. Use a fresh recording filename.

```sh
./games.sh rts --players 4 --units 2048 --impaired --summary
./games.sh fps --players 4 --seconds 10 --snapshot-hz 60 --record build/round.gsr --summary
```

To [check a full FPS room](docs/fps.md#check-a-full-room) at 60 simulation ticks and 60 private snapshots per player per second, run

```sh
./games.sh fps --players 64 --snapshot-hz 60 --seconds 120 \
  --isolate --no-recovery --require-realtime --summary
```

The FPS clock keeps every step after a stall. A late step can still cause a hitch. The [64-player measurements](docs/performance.md#64-player-fps) include both lateness and game-client feedback.

The summary compares the slowest steps with the tick budget, reports FPS input confirmation or RTS orders, and verifies the replay. Omit `--summary` for JSON with per-player counters. Add `--secure` to include QUIC. For a faster FPS response, [tune the input queue](docs/fps.md#keep-input-latency-from-building-up) and compare corrections under packet loss.

To compare nearby and distant players, [simulate a link](docs/performance.md#simulate-a-link) for half the room. This adds 80 ms round trip, varies each direction by up to 5 ms and drops 2% of game data and acknowledgments on average.

```sh
./games.sh fps --players 8 --seconds 15 --no-recovery --snapshot-hz 60 --summary \
  --link-players 4 --rtt-ms 80 --jitter-ms 5 --loss-percent 2
```

For separate server and client processes, build either example. In the first terminal run `./build.sh examples/fps.goose` and `./build/fps -- serve 7777`. In other terminals run `./build/fps -- join 7777 30`. The [RTS](docs/rts.md) and [FPS](docs/fps.md) guides show how to use your own controls and rules. The example player and unit counts are configuration limits. [Measure](docs/performance.md) your own map and hardware before choosing a room size.

### Play terminal tag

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

In a [15-minute 64-player FPS match](docs/performance.md#64-player-fps) on one shared VM, the server averaged 60.00 Hz over loopback UDP, completed 54,014 steps and skipped zero. Including scheduling delays, 1,028 steps finished late (1.90%). It sent 3,456,016 private snapshots and verified the full replay. The [measurements](docs/performance.md#64-player-fps) also cover QUIC, packet loss and a forced stall. Measure your own map and host under load.

```sh
./test.sh
OPT=-O0 ./test.sh
./bench.sh --players 64 --hz 60 --size 32 --seconds 10
./bench.sh --players 64 --hz 60 --snapshot-hz 20 --seconds 10
```

The tests and benchmark runner also use Python 3.10+ and its standard library. The suite runs native Goose tests, documented programs, an independent UDP peer and all three games. It exercises loss, delay, reordering, reconnects, desync repair, missing baselines and damaged recordings. Use `./secure/test.sh` and `./secure/games.sh` for the optional encrypted path on Python 3.11+. The benchmark runs a compiled server and load generator in separate processes. Measure either immediate round trips or the time to the next authoritative snapshot. Both modes report percentiles, skipped ticks, CPU time, and peak resident memory. For a longer session with player turnover and sudden disconnects, run `python3 -B tests/soak.py` after the native build.

| Guide | What it covers |
| --- | --- |
| [Game API](docs/api.md) | Configuration, event lifetimes, player handles, sending, interpolation, lag compensation |
| [RTS](docs/rts.md) · [Lockstep and replay](docs/lockstep.md) · [Navigation](docs/navigation.md) | Schedule commands, compare state hashes, replay turns and move groups |
| [FPS](docs/fps.md) | Validate inputs, predict and reconcile movement, handle shots and bound rewind |
| [Replication](docs/replication.md) | Reconnect a logical seat, transfer a checkpoint, send delta snapshots and record a match |
| [Encrypted transport](docs/secure.md) | Configure QUIC, provision players, rotate credentials and test full matches |
| [Wire protocol v1](docs/protocol.md) | Implement a client in another language, including handshake, packet formats, and retry rules |
| [Deployment and security](docs/operations.md) | Toolchain, ARM64, trusted networking, resource limits, shutdown, and monitoring |
| [Performance](docs/performance.md) | Measure feedback, simulate slow links and tune snapshot rates, input queues and gateways |
