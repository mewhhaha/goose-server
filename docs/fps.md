# A server-authoritative FPS in Goose

[Range](../examples/fps.goose) targets **60 simulation steps per second for up to 64 players**. The snapshot rate defaults to 20 Hz and supports every integer from 20 to 60 Hz. The headless clients strafe, jump, aim at interpolated opponents and fire. The server owns position, health, cooldowns, visibility through static cover and all hit decisions. Each player receives an individually filtered world by default. Replace `controls` with local input and attach your renderer to the same playback and prediction state.

## Run it

```sh
mkdir -p build/replays
./games.sh fps --players 4 --impaired --record build/replays/round.gsr
./build/fps --output-limit 16777216 --allow-files "$PWD/build/replays" -- replay "$PWD/build/replays/round.gsr"
```

The first bot loses a delta baseline, requests a full frame and reconnects. A relay delays both directions, drops consecutive inputs, and drops, duplicates and reorders snapshots. The runner verifies the replay against the final tick, digest, shot count, hit count and kills. Use a new output file each time.

To run the programs separately, start the first process once and join from other terminals.

```sh
./build.sh examples/fps.goose
./build/fps -- serve --slots 64 --snapshot-hz 60 7777
./build/fps -- join 7777 30
./build/fps -- join 7777 30 recover
```

A bare port uses loopback. Use the [QUIC gateway](secure.md) for remote traffic. The example version marker identifies a compatible client. Provide real account and match authorization before admitting public players.

### Size a recording

`games.sh` reserves enough space for the requested duration, including long full-room runs. When starting `build/fps` directly, recording is optional. Give it a new file path and a capacity in KiB. At 64 seats, allow 2,620 bytes for the header and checkpoint plus up to 986 bytes per tick. The default 16 MiB holds about 4 minutes 43 seconds at full load. The example below reserves 64 MiB for a 15-minute match. Stop the server with SIGTERM to save the replay.

```sh
mkdir -p build/replays
dir="$PWD/build/replays"
./build/fps --allow-files "$dir" -- serve --slots 64 --snapshot-hz 60 7777 "$dir/full.gsr" 65536
./build/fps --output-limit 67108864 --allow-files "$dir" -- replay "$dir/full.gsr"
```

If the journal fills, play continues and shutdown saves the verified prefix with a warning. A replay includes every player's decisions and hidden state. Keep it private during play.

## Check a full room

```sh
./games.sh fps --players 64 --snapshot-hz 60 --seconds 120 \
  --isolate --no-recovery --require-realtime --summary
./games.sh fps --players 64 --snapshot-hz 60 --seconds 12 \
  --isolate --no-recovery --stall-ms 180 --summary
```

The first command launches 64 separate compiled players, with one CPU set aside for the server. It sends a private update on every active player tick. The second pauses just the server with SIGSTOP two seconds into play, then resumes it with SIGCONT. Clients continue sending. Choose a pause of 100–500 ms to test recovery. The runner verifies that the pause created a backlog and that at most one step remained due at shutdown. These tests run on Linux. Omit `--isolate` if only one logical CPU is available.

The FPS server uses [`preserve_ticks`](api.md#measure-timing-and-compensate-for-latency). A stall leaves steps due on the original timeline. The server interleaves I/O and simulation while it catches up. A sustained step cost over 16.67 ms will keep adding delay. Reduce the snapshot rate, simplify the world or admit fewer players if the backlog keeps growing. The server reserves 64 slots by default. Choose `--slots 1..64` to fit a smaller room. The runner sets it to the player count.

Every benchmark checks that all requested players were present together, that the server advanced through consecutive ticks with zero skips, and that replay and snapshot accounting agree. At 60 Hz, the number of attempted snapshots must equal the sum of active players across all ticks. `--require-realtime` also requires the following.

- The room reached capacity for at least 90% of the requested ticks.
- Measured cadence was within 1% of 60 Hz and at most one step remained due at shutdown.
- The p99 simulation step fit in 16.67 ms, at most 1% of steps over the entire match exceeded that work budget, and the server discarded no updates.

For a deadline target, add `--max-late-percent 1` to allow at most 1% of ticks to finish late, or `--max-late-percent 0` to reject even one. This can be used separately from `--require-realtime`. Both timing checks print the measured result before returning a nonzero exit status on failure.

Check `deadline_misses` separately. It counts steps that finished at or after the following tick boundary, including scheduler delays. `p99_step_us` times game code through submission of the last snapshot. `p99_completion_us` also includes the wait from the scheduled start. `active_peak_backlog` is the maximum number of *additional* ticks due when a gameplay tick started. `active_catch_up_steps` counts those starts with a backlog. The clock-wide counters also include idle time before players joined. Percentiles use the last 8,192 samples. Maximums, counts and late steps cover the full match. Read [the measured results](performance.md#64-player-fps) before sizing a deployment.

## Trade bandwidth for faster feedback

```sh
./games.sh fps --players 8 --snapshot-hz 60 --impaired
./build/fps -- serve --snapshot-hz 60 7777
```

Upgrade live FPS clients and servers together. The `range-v2` handshake uses a five-byte ordered settings message after the resume credential (`GF`, version 2, rate u8, slots u8). Both ends use the same rate when estimating what remote bodies the player saw. The client's base interpolation buffer is two snapshot periods, so 20 Hz starts at 100 ms and 60 Hz starts near 33 ms. Jitter adds to that buffer. Local movement prediction runs every simulation step either way.

At 64 seats a full snapshot is 1,056 bytes including the game header. Sixty full snapshots cost 63,360 bytes/s per viewer before control traffic, UDP/IP and encryption. Deltas usually reduce this. Watch `bytes_out`, `dropped_updates`, `p95_feedback_us` and `over_budget` on your network. Tune the queue, snapshot rate and rewind cap together.

## Keep input latency from building up

After a delay, a burst of old moves can leave the server several inputs behind. A queue that receives and plays one move per tick will keep that backlog. The FPS server can retire excess movement before simulating the next input. Its **default target is two queued ticks** after consumption, about 33 ms at 60 Hz. It waits up to two ticks on startup for redundant copies. It does not keep pausing the game to fill the queue.

For a low-latency room, try one tick and compare `p95_feedback_us`, `trimmed` and client `corrected` counts under the same conditions. The [encrypted trials](performance.md#tuning-the-fps-input-queue) show how latency and corrections changed for four queue targets.

```sh
./games.sh fps --players 4 --snapshot-hz 60 --buffer-ticks 1 --impaired
./build/fps -- serve --snapshot-hz 60 --buffer-ticks 1 7777
```

| Target | Behavior |
| --- | --- |
| 0 | Start immediately. Favor the freshest available movement. Expect more corrections under jitter. |
| 1–2 | Leave space for a late input to be recovered from the next one or two packets. |
| 3–6 | Tolerate a longer backlog before retiring movement. Startup delay still caps at two ticks. |
| 7 | Disable trimming. The eight-slot queue still discards stale backlog on overflow or a long gap. |

Call `inputs::trim(queue, target)` immediately before `inputs::consume(queue)` on the authority. Trimming stops at a jump or fire transition, a missing input or the move just before a hole. Preserving these events can temporarily exceed the target. An intermediate direction or held aim may be retired. Each tick still simulates at most one move, and only consumption advances the confirmation. The [example](../examples/shooter.goose) also clears held buttons across lives and accounts for presses that validation suppressed.

Use the ordered channel for actions that must arrive even during an extended outage. A redundant input stream can still lose an entire tap when every copy is dropped. Keep server-side rate limits and authorization on both paths.

## Predict movement locally

The [controller](../src/server/controller.goose) combines an input sender, bounded prediction history and a local body. This complete program predicts three moves, loses the first two datagrams and reconciles the first confirmation. The third packet covers all three inputs.

```goose
import server.controller;

fn main() {
    var slots: prediction::Input<inputs::Move>[128] = [prediction::Input<inputs::Move> {}; 128];
    var local = controller::track(slots[..]);
    let walls: fps::Box[1] = [
        fps::Box { fps::Vec { 3000, -1000, 0 }, fps::Vec { 3100, 1000, 3000 } }
    ];
    var body = fps::Body {};
    let _ = controller::reconcile(local, 1, body, false, 0, walls[..]);
    var buf: u8[inputs::MAX_PACKET] = [0; inputs::MAX_PACKET];
    var n: i64 = 0;
    for _i in 3 {
        let move = inputs::Move { dx: 1, .. };
        n = controller::input(local, buf[..], move, walls[..]);
        assert(n > 0);
    }
    var q = inputs::Queue {};
    assert(inputs::receive(q, buf[..n]));
    let move = inputs::consume(q);
    fps::step(body, move.dx, move.dy, move.jump, walls[..]);
    assert(q.ready && q.processed == 1);
    assert(controller::reconcile(local, 1, body, q.ready, q.processed, walls[..]) == 2);
    assert(local.body.pos.x > body.pos.x);
}
```

In a real client, submit one input each 60 Hz step with `controller::input(local, buf[..], move, walls[..], ack)` and pass the resulting prefix to `c.update`. Use the number of the latest installed snapshot for `ack` or -1 to request a keyframe. Render `local.body` immediately. On a validated newer snapshot, pass the server's life, body, confirmation flag and processed sequence to `reconcile`. This replaces the old prediction and reapplies movement only. A life change discards pending predictions and redundant copies without restarting the sequence. The server requires the acknowledged image for a jump or shot to show the current life. Delayed actions from the old life are ignored. Call `controller::reset` on a new connection.

The reference client retains 128 predictions. On overflow it counts a reset, drops the old backlog and keeps sending fresh input. A future authoritative snapshot corrects the position. Replaying a movement never triggers another shot or visual effect.

## Validate and simulate on the server

| Stage | Contract |
| --- | --- |
| Receive | One `inputs::Queue` per connection. `inputs::receive` validates the whole packet before changing any slot. Repeated copies cannot replace the first buffered command. |
| Consume | Optionally [trim queued movement](#keep-input-latency-from-building-up), then call `inputs::consume` exactly once per simulation tick. Missing input briefly holds movement, releases fire and jump, then stops. Large gaps discard stale backlog. An input burst cannot buy extra steps. |
| Move | `fps::step` uses integer millimetres, Z up, a 300 mm half-width, 1,800 mm height and 1,600 mm eye height. It sweeps against static boxes, slides and checks support before jumping. A clear floor is at Z = 0. Player bodies in this sample do not push each other. |
| Rewind | Stamp the first copy of each input with `game.view_tick(player, 12, rate)`. Include server queue delay and the age of a redundant copy. Clamp the final age to **12 ticks (200 ms)**. Ignore client clocks and claimed hit positions. Translate through a ring of transport ticks and simulation turns. Suppress shots without an authoritative pose and count them in `unavailable_views`. |
| Trace | `lag::trace` casts from the server eye towards the submitted direction. Require the exact historical frame and matching nonzero life IDs for shooter and targets. Exclude the shooter. The nearest body within 30 m wins unless a wall is at least as close. |
| Resolve | Fire at most once per eight ticks. Apply 34 damage per hit and resolve damage simultaneously. A new life on spawn, resume or slot reuse isolates older hitboxes. The demo uses static cover and a single box per player. |
| Replicate | [Delta snapshots](replication.md#snapshot-deltas) use a separate 32-entry baseline cache per player. Filter before encoding and stagger periodic keyframes across seats. A missing baseline or explicit request also triggers a full frame. Send each player's packet with `game.snapshots`. |

A `lag::Frame` can hold 64 targets. Keep enough history for the permitted rewind plus the current tick. Remote playback uses `c.playback.latest_tick` as the key and `lag::sample(history, c.render_tick(rate), slot, 12)` for a position. It refuses to interpolate through missing history, large gaps or a changed life. The [example rules](../examples/shooter.goose) record server-chosen rewind ages and lifecycle decisions so a replay needs no sockets or clock. For a mid-match checkpoint retain recent frames too, or warm up from an earlier checkpoint.

## Limit what each player sees

The authority builds a separate view for each connected player. [server.visibility](../src/server/visibility.goose) checks the observer's eye against seven sample points on each opposing body. A record is visible when at least one segment clears the static walls and the target's center is within 30 m. The shooter always receives their own record. Hidden and disconnected actors have **every byte** of their record zeroed. The public header still reports match-wide counts. `hidden` counts omitted online actor records across all generated views, so one actor may contribute on many ticks.

This is sampled visibility. A small exposed sliver can fall between samples. A visible player exposes their whole public record, and a client can remember previously seen information. Use your actual team, spectator and geometry rules in [`fpsview::project`](../examples/fps_view.goose). Hit validation is independent and uses the authoritative ray against the full scene. Never make hidden data available to spectators with a weaker authorization policy, or share complete replay files during a live competitive match.

For deliberately public worlds, `fps -- serve-public` or `./games.sh fps --shared-world` disables filtering. Only that mode uses a single cache and reuses an encoded packet across recipients with the same baseline.

## Snapshot layout

The replay still stores a full 40-byte record per seat. Live updates use a compact image and a separate prediction trailer. Each packet has one [24-byte GD header](replication.md#snapshot-deltas), a full or patched image, then the 16-byte trailer. Multibyte fields are little-endian.

| Region | Fields in order |
| --- | --- |
| Image header, 24 bytes | `GV`, version 1, slot count u8, simulation turn u64, shots, hits and kills as three u32 values |
| Each seat, 15 bytes | Life u32, score u32, three signed i16 positions in millimetres, health u8. All zeros means absent. |
| Owner trailer, 16 bytes | Processed input u32, X and Y velocity as two i8 values, Z velocity i16, seat u8, cooldown u8, flags u8 (bit 0 confirmed, bit 1 grounded), version 1, checksum u32 |

At 64 slots the image occupies 984 bytes. The trailer checksum combines the lockstep checksum of its first 12 bytes with the snapshot number and reconstructed-image checksum using XOR. It detects accidental mismatches. Use QUIC for authenticity. The decoder validates the complete frame in scratch space before publishing the new world or baseline. Review position, velocity and visibility limits before enlarging the arena.

## Input format and measurements

An input starts with `GI`, version byte 1, move count 1–3, newest sequence as u32 and the snapshot acknowledgment as signed i64. All multibyte values are little-endian. Each of the 1–3 contiguous moves, oldest first, is eight bytes. The first byte holds `dx + 1` in bits 0–1 and `dy + 1` in bits 2–3. Each axis is -1, 0 or 1. The next byte uses bit 0 for jump and bit 1 for fire. Other bits are zero. Three signed i16 aim components follow, each in -32767…32767, with a nonzero vector. Maximum payload is 40 bytes. Sequence numbers wrap at 32 bits.

Compare `rtt_us` with `p95_feedback_us`. Feedback includes input transport, buffering, simulation, the next snapshot and delivery. Acknowledgment covers inputs retired by the authority, including skipped holes. `corrected` counts position changes after reconciliation. `replayed` counts repeated movement steps. `encoded` counts snapshot encodes, while `full + deltas` counts transmitted snapshots. See [performance](performance.md) before choosing a tick rate for your map and player count.
