# An RTS match in Goose

[Squads](../examples/rts.goose) is a headless client, authoritative order server and replay viewer in one binary. It runs **20 turns per second**. Up to eight players each direct two squads. Every machine advances the same integer [simulation](../examples/strategy.goose), including movement, simultaneous attacks and respawns.

## Play a complete match

```sh
mkdir -p build/replays
./games.sh rts --players 4 --units 2048 --impaired --record build/replays/battle.gsr
./build/rts --output-limit 16777216 --allow-files "$PWD/build/replays" -- replay "$PWD/build/replays/battle.gsr"
```

The runner launches four separate Goose clients. The first client deliberately corrupts its own score and later reconnects. The relay drops an order, a checkpoint fragment, a turn, an acknowledgment and the original disconnect. Each client must agree with the recorded hash **at its last verified turn**. The runner also re-simulates the whole recording, compares it with the server and checks that every seat got orders into the simulation. Use a new filename for each recording.

For independent terminals, start a server, join from each client, then press Ctrl+C in the server terminal. File access is optional.

```sh
./build.sh examples/rts.goose
mkdir -p build/replays
./build/rts --allow-files "$PWD/build/replays" -- serve 7777 4096 "$PWD/build/replays/squads.gsr"
# Run each of these in a different terminal.
./build/rts -- join 7777 30
./build/rts -- join 7777 30 recover
```

Use `./build/rts -- serve 7777` for the default 2,048 units without a recording. A bare port binds loopback. For remote play, keep that binding behind the [encrypted gateway](secure.md). The example assigns seats to anyone with access and the matching version marker. Production games should validate an account and match grant before assigning a seat.

## How orders reach the simulation

1. A join or resume binds a [logical seat](replication.md) to a fresh network handle. The server sends a private credential, then a checkpoint at the end of a completed turn. The client validates the terrain, goals, unit count, unique cells and hit points.
2. While the checkpoint travels, the server continues advancing. A 256-turn circular log holds **12.8 seconds** of history at 20 Hz. Each peer can enqueue up to eight fragments or turns per tick, subject to the 16-message reliable window. After catch-up, an ordered `live` marker enables new orders. An expired log triggers a newer checkpoint.
3. Replace `issue` with your own controls. An order holds a squad number (0 or 1) and a little-endian 16-bit cell. The server chooses the player from the connection and rejects blocked destinations or invalid orders. It accepts at most one action per seat and turn within a 32-turn window. The bot schedules 3–12 turns ahead, using two turns plus the measured round trip and twice the jitter, rounded up.
4. The server closes one turn at each tick. A missing order is a no-op that leaves the previous goal in place. A late order cannot rewrite the past. The movement example uses `lockstep::schedule` to append orders in reliable arrival order for the seat. It can defer a goal change by up to eight turns (400 ms) from the requested turn. An order outside the allowance is rejected. Use `lockstep::submit` for exactly timed actions such as a synchronized ability. The lower-level [lockstep API](lockstep.md) also supports waiting for all participants. In that mode the game needs an explicit deadline and departure policy.
5. The client checks the previous hash, simulates a candidate world and compares its canonical hash with the server's. On disagreement it discards the candidate, stops issuing orders and sends a reliable `sync` request. The server limits repairs to one per second per connection. A new checkpoint and all subsequent turns restore play.

The 64×64 map supports 16–2,048 units. Larger games use 128×128 up to 8,192 units. Each of the 16 squads shares a cached [navigation field](navigation.md). The movement pass resolves competing destinations across all sides. Dense choke points can jam. Cache data and scratch buffers stay local. The canonical checkpoint costs 80 bytes plus 3 bytes per unit, at most **24,656 bytes**. A quiet turn is 32 payload bytes, and all eight orders together take 88 bytes, independent of army size.

## Adapt it

- Keep clock readings, randomness and map construction out of simulation decisions unless the relevant inputs are part of the recording. Keep traversal order stable. Bump the game schema when a rule or layout changes.
- Full-world lockstep exposes the whole battlefield to participants. Games with secret information should keep hidden state on the authority and construct separate, visibility-filtered snapshots and baseline caches for each audience.
- Size the history for the largest checkpoint, round trip and packet budget. Repeated rebases mean the client cannot consume the stream. Set an application policy to move that client to spectator mode or disconnect it.
- Track `orders`, `noops`, `late`, `deferred`, `rejected`, `moves`, `checkpoints`, `retries`, `over_budget` and `skipped`. No-ops include unoccupied seats. A late arrival can still be deferred. A change to the client’s scheduling lead can also cause two requested turns to overlap, so a deferral does not always indicate a missed deadline. See [measurements](performance.md) and [recording limits](replication.md#record-and-replay).
