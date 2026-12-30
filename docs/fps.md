# A server-authoritative FPS in Goose

[Range](../examples/fps.goose) runs **60 simulation steps per second** for up to 16 players. The snapshot rate defaults to 20 Hz and supports every integer from 20 to 60 Hz. The headless clients strafe, jump, aim at interpolated opponents and fire. The server owns position, health, cooldowns, visibility through static cover and all hit decisions. Each player receives an individually filtered world by default. Replace `controls` with local input and attach your renderer to the same playback and prediction state.

## Run it

```sh
mkdir -p build/replays
./games.sh fps --players 4 --impaired --record build/replays/round.gsr
./build/fps --output-limit 16777216 --allow-files "$PWD/build/replays" -- replay "$PWD/build/replays/round.gsr"
```

The first bot loses a delta baseline, requests a full frame and reconnects. A relay delays both directions, drops consecutive inputs, and drops, duplicates and reorders snapshots. The runner verifies the replay against the final tick, digest, shot count, hit count and kills. Use a new output file each time. For a sustained local workload, try `./games.sh fps --players 16 --seconds 60 --isolate --no-recovery`.

To run the programs separately, start the first process once and join from other terminals.

```sh
./build.sh examples/fps.goose
./build/fps -- serve 7777
./build/fps -- join 7777 30
./build/fps -- join 7777 30 recover
```

A bare port uses loopback. Use the [QUIC gateway](secure.md) for remote traffic. The example version marker identifies a compatible client. Provide real account and match authorization before admitting public players.

## Trade bandwidth for faster feedback

```sh
./games.sh fps --players 8 --snapshot-hz 60 --impaired
./build/fps -- serve --snapshot-hz 60 7777
```

The server sends the chosen rate as a four-byte ordered settings message after the resume credential (`GF`, version 1, rate u8). Both ends use the same rate when estimating what remote bodies the player saw. The client's base interpolation buffer is two snapshot periods, so 20 Hz starts at 100 ms and 60 Hz starts near 33 ms. Jitter adds to that buffer. Local movement prediction runs every simulation step either way.

Higher rates cost bandwidth and CPU. At 60 Hz, even full frames here need about 43,200 game bytes per second per viewer before control traffic and encryption. Check actual `bytes_out`, `limited`, `p95_feedback_us` and `over_budget` on your network. Tune the queue, snapshot rate and rewind cap together.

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
| Rewind | Stamp the first copy of each input with `game.view_tick(player, 12, rate)`. Include server queue delay and the age of a redundant copy. Clamp the final age to **12 ticks (200 ms)**. Ignore client clocks and claimed hit positions. Translate through a ring of transport ticks and simulation turns. A shot aimed at a skipped tick has no authoritative pose and is suppressed, counted in `unavailable_views`. |
| Trace | `lag::trace` casts from the server eye towards the submitted direction. Require the exact historical frame and matching nonzero life IDs for shooter and targets. Exclude the shooter. The nearest body within 30 m wins unless a wall is at least as close. |
| Resolve | Fire at most once per eight ticks. Apply 34 damage per hit and resolve damage simultaneously. A new life on spawn, resume or slot reuse isolates older hitboxes. The demo uses static cover and a single box per player. |
| Replicate | [Delta snapshots](replication.md#snapshot-deltas) use a separate 32-entry baseline cache per player. Projection happens before encoding. A periodic full frame, missing baseline or explicit request repairs loss. The full state is 664 bytes, plus a 24-byte delta header and the 32-byte transport header. |

A `lag::Frame` can hold 32 targets. Keep enough history for the permitted rewind plus the current tick. Remote playback uses `c.playback.latest_tick` as the key and `lag::sample(history, c.render_tick(rate), slot, 12)` for a position. It refuses to interpolate through missing history, large gaps or a changed life. The [example rules](../examples/shooter.goose) deliberately record server-chosen rewind ages and lifecycle decisions so a replay needs no sockets or clock. For a mid-match checkpoint retain recent frames too, or warm up from an earlier checkpoint.

## Limit what each player sees

The authority builds a separate view for each connected player. [server.visibility](../src/server/visibility.goose) checks the observer's eye against seven sample points on each opposing body. A record is visible when at least one segment clears the static walls and the target's center is within 30 m. The shooter always receives their own record. Hidden and disconnected actors have **every byte** of their record zeroed. The public header still reports match-wide counts. `hidden` counts omitted online actor records across all generated views, so one actor may contribute on many ticks.

This is sampled visibility. A small exposed sliver can fall between samples. A visible player exposes their whole record, and a client can remember previously seen information. Use your actual team, spectator and geometry rules in `shooter::project`. Hit validation is independent and uses the authoritative ray against the full scene. Never make hidden data available to spectators with a weaker authorization policy, or share complete replay files during a live competitive match.

For deliberately public worlds, `fps -- serve-public` or `./games.sh fps --shared-world` disables filtering. Only that mode uses a single cache and reuses an encoded packet across recipients with the same baseline.

## Input format and measurements

An input starts with `GI`, version byte 1, move count 1–3, newest sequence as u32 and the snapshot acknowledgment as signed i64. All multibyte values are little-endian. Each of the 1–3 contiguous moves, oldest first, is eight bytes. The first byte holds `dx + 1` in bits 0–1 and `dy + 1` in bits 2–3. Each axis is -1, 0 or 1. The next byte uses bit 0 for jump and bit 1 for fire. Other bits are zero. Three signed i16 aim components follow, each in -32767…32767, with a nonzero vector. Maximum payload is 40 bytes. Sequence numbers wrap at 32 bits.

Compare `rtt_us` with `p95_feedback_us`. Feedback includes input transport, buffering, simulation, the next snapshot and delivery. Acknowledgment covers inputs retired by the authority, including skipped holes. `corrected` counts position changes after reconciliation. `replayed` counts repeated movement steps. `encoded` counts snapshot encodes, while `full + deltas` counts transmitted snapshots. See [performance](performance.md) before choosing a tick rate for your map and player count.
