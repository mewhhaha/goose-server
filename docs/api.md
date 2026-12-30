# Game API

`import server;` loads the server, UDP addresses, timing, wire constants, and history helpers. A client only needs `import server.client;`. Keep one owner for each `server::Server` and `client::Client`. Pass them by reference to other functions. A running server uses one thread and one nonblocking UDP socket.

## Listen

```goose
var game = server::Server {};
let limits = channel::Policy { bytes_per_second: 96000, .. };
let config = server::Config { max_players: 32, policy: limits, watch_signals: true, .. };
let status = game.listen(udp::loopback(0), config);
if status < 0 { print("listen failed ", status); exit(1); }
defer { game.close(); }
print("port ", game.port());
```

`listen()` uses port 7777 on IPv4 loopback. Port 0 asks Linux to choose a free port. Pass `udp::ipv4(a, b, c, d, port)` to select an interface, or `udp::Address { ip: bytes, port: port }` for IPv6. `udp::any(port)` exposes all IPv4 and IPv6 interfaces and requires IPv6 support. `udp::ipv4(0, 0, 0, 0, port)` exposes all IPv4 interfaces. The [deployment guide](operations.md) explains the trust boundary.

The result is zero on success or a negative Linux errno. Common failures are -22 for an invalid configuration, -98 for a port already in use, -16 for an existing owner, and -5 for missing clock or entropy. A failed startup closes any descriptors it opened.

| `server::Config` | Default | Range and meaning |
| --- | ---: | --- |
| `max_players` | 64 | 1–256 active players per instance |
| `tick_hz` | 60 | 1–1,000 fixed steps per second |
| `max_catch_up` | 4 | 1–64 recent steps to retain after a stall |
| `preserve_ticks` | false | Set true to keep all due steps on the original timeline, overriding the catch-up limit |
| `handshakes_per_second` | 128 | 1–100,000 HELLO and JOIN packets combined, across the server |
| `watch_signals` | false | Set true for one server to own SIGINT and SIGTERM |
| `policy` | `channel::Policy {}` | Per-peer settings below |
| `allow_replacement` | false | Allow the game to authenticate a [reconnecting player](replication.md#keep-a-seat-across-connections) even at capacity |

| `channel::Policy` | Default | Range and meaning |
| --- | ---: | --- |
| `ping_us` | 500,000 | 50,000–60,000,000 µs between probes |
| `timeout_us` | 10,000,000 | At least three ping periods, at most one hour |
| `packets_per_second` | 240 | 1–1,000,000 incoming application datagrams per peer |
| `bytes_per_second` | 65,536 | 1,200–100,000,000 outgoing application bytes per peer, including framing and retries |

Set these before starting the server. Treat running state as read-only. Policies are local to each endpoint. Set the sender's pacing to fit the receiver's actual limits.

## Drive the game

`game.next()` waits for the next event. `game.poll()` performs a bounded nonblocking pass and can return `Idle`. If integrating with an existing loop, keep polling until idle, within your own frame budget. `game.wait_us()` gives the time left until scheduled work. An arriving datagram can need attention sooner. Avoid blocking on disk, external services, or a full send queue in the loop.

| Event | Handling |
| --- | --- |
| `Request r` | Check `r.ticket` and `r.from`. Call `game.accept()` for a nonzero player handle, or `game.reject()`. No decision by the next poll means rejection. Expired requests return handle 0. |
| `Update u` | Read `u.player`, `u.sequence`, `u.tick`, and `u.data`. Validate the input. The tick came from the client. Keep only the newest direction or other continuous state. |
| `Message m` | Apply an ordered action from `m.player` once. The bytes are in `m.data`. Validate permissions, ranges, and game cooldowns. |
| `Tick t` | Simulate one fixed step with number `t.number`. Numbers begin at 1 and include skipped ticks. Use `game.snapshot_due(20)` to send 20 snapshots per second. |
| `Left l` | Release the state of `l.player`. Reasons include `wire::QUIT`, `wire::TIMEOUT`, and `wire::UNDELIVERED`. |
| `Stopped` | The socket is closed or a watched signal arrived. Leave the loop and close the server. |
| `Error e` | A socket operation failed. Log `e.code`, close, and apply your restart policy. |
| `Idle` | The poll completed without an event. |

**Borrowed bytes.** Tickets and event data refer to a reusable receive buffer. Copy anything needed after the next `poll`, `next`, or client `wait`. Sending a reply uses a separate buffer.

**Player identity.** `server::slot(id)` is an index for your arrays. Use the full `u32` handle for delayed actions and calls to the library. It includes a generation to distinguish reused slots. `game.player_at(i)` returns 0 for an empty or out-of-range slot. `game.active(id)` checks the current generation. `game.count` is the active population. Persist account identifiers separately. Handles are local to this process and generations eventually wrap.

## Admit authorized players

For a private match with a trusted ticket issuer in the same process, add `import server.tickets;` and keep a book for the life of that match. Each outstanding grant takes one slot. The book uses a slice of your storage, so keep that storage alive too.

```goose
var grants: tickets::Grant[64] = [tickets::Grant {}; 64];
var book = tickets::open(grants[..]);
let ticket, issued = tickets::issue(book, 42);
if !issued { print("could not reserve admission"); }
```

Issue only after your application authorizes the nonzero account ID (42 here). On success, deliver the 16 opaque bytes to that player over a trusted, authenticated and encrypted path. Pass `ticket[..]` to the client's `connect` method. Keep the UDP transport protected too.

In `Request r`, call `let account = tickets::redeem(book, r.ticket);`. Reject if zero or if your rules prohibit an additional connection for that account. Otherwise call `game.accept()` and map its nonzero handle to the account. The [ticket test](../tests/tickets_test.goose) shows two clients presenting the same ticket.

Tickets expire after 30 seconds by default. Pass a third argument to `issue` to choose a lifetime between 1 and 300,000,000 microseconds (five minutes). Reissuing for an account cancels its previous unused ticket. Use `tickets::revoke(book, account)` to cancel explicitly. Redemption consumes the grant even if the subsequent admission fails. Repeated JOIN packets for an accepted session are handled by the transport without another redemption. A new connection needs a new ticket.

If a separate service owns identity, you can implement your own `Request` handler. Keep blocking calls out of the game loop.

### Reconnect an authorized account

Use [server.session](replication.md#keep-a-seat-across-connections) to bind a logical seat to a new handle. The underlying `game.accept(replace)` accepts a live handle only if `allow_replacement` is enabled. After validating the request, the server retires that handle before allocating a new one. The application must prove ownership first. Without a verified replacement, an ordinary join cannot take over an active endpoint. Coordinate your own cleanup when explicitly kicking or replacing a connection.

## Choose a delivery mode

| Call | Intended use | Result |
| --- | --- | --- |
| `game.update(id, bytes)` | Latest state, 1–1,168 bytes | True when Linux accepted the datagram. Old updates are never retried. |
| `game.snapshots(frames[..])` | One latest-state packet per recipient, 1–1,168 bytes each | Count accepted by Linux. Check each `frame.sent` for the individual result. |
| `game.broadcast(bytes)` | One snapshot for all active players | Count sent. Each peer has an independent byte budget. |
| `game.reliable(id, bytes)` | Discrete actions, 1–512 bytes | True when copied into the 16-message window. A full window or invalid send returns false. |

Each direction has one latest-state stream and one independent ordered stream. Combine related state into a single snapshot. If different objects use separate UPDATE packets, a newer packet for one can supersede an older packet for another. Use targeted updates to restrict interest or visibility. Clients have corresponding `update(bytes, tick)` and `reliable(bytes)` methods.

For private replication, populate a slice of `server::Snapshot { player: id, data: payload, .. }` values. Keep each payload alive and unchanged through the call. Use a separate region for each player's filtered state, as in [Range](../examples/fps.goose). The server checks handles at send time, shares sequence numbers and byte budgets with `update`, and submits groups of up to 64 independent datagrams with Linux `sendmmsg`. After a partial write only the unsent tail uses individual sends. Rejected handles, empty or oversized payloads, exhausted budgets and failed writes all leave `sent` false. The call retains no payloads between ticks.

For critical events, handle a false enqueue result. Pause the producer, retain a bounded queue or disconnect the slow consumer. On retry exhaustion the session ends. The peer acknowledges receipt into memory. For purchases and other durable operations use application-level transaction IDs and confirmations across reconnects.

## Measure timing and compensate for latency

`game.quality(id)` returns a `channel::Quality` and a success flag. A connected client calls `c.quality()`. The result includes `latency.rtt_us`, `latency.jitter_us`, `latency.samples`, `loss_percent`, `updates`, `stale`, and `pending` unacknowledged messages. Wait for a sample before treating an RTT of zero as a measurement.

- RTT comes from matching probe replies on a local monotonic clock. The estimator smooths RTT by 1/8 and absolute deviation by 1/4. The latter is the displayed jitter.
- Loss estimates missing sequence numbers in the most recent 64 UPDATE positions. A late packet repairs the estimate but is never delivered after a newer one. A quiet peer can time out without the estimate increasing.
- The scheduler derives deadlines from the clock origin. `game.timer.late_us`, `max_late_us`, and `skipped` expose scheduling pressure. `timing::at_rate(game.timer, hz)` works for non-divisor rates and emits at most one due action after crossing multiple boundaries.

Use `server::Config { tick_hz: 60, preserve_ticks: true, .. }` when the simulation needs consecutive steps after a stall. The standalone equivalent is `timing::ticker(60, 4, start_us, true)`. Each poll still yields at most one tick. While catching up, the server handles up to one room's worth of queued datagrams between steps, capped at 64. An empty socket ends the pass immediately. The default retains only the last `max_catch_up` due steps and counts discarded steps in `skipped`.

At dispatch, `game.timer.behind` counts additional steps already due, `max_behind` tracks its peak, and `catch_up_steps` counts steps that began with a backlog. Use `timing::scheduled_us(game.timer)` for the current tick's absolute scheduled start. Compare `timing::target_tick(game.timer, server::now_us())` with `game.timer.tick` to check the backlog after completing work. If the former stays larger, the game is falling behind even when `skipped` is zero.

### Server rewind

Allocate a ring for each entity you want to rewind. For example, record one position per authoritative tick. Reset the ring on respawn or slot reuse. The [tag example](../examples/arena.goose) performs the lookup during a player action.

```goose
struct Position { x: f64, y: f64 }
var storage: history::Sample<Position>[32] = default<history::Sample<Position>[32]>();
var trail = history::track(storage[..]);
let _ = history::record(trail, game.timer.tick, Position { 8.0, 4.0 });
let target = game.view_tick(shooter, 9);
let sample = history::lookup(trail, target);
if sample { print(sample.state.x); }
```

Choose a time according to what you are reconstructing.

- `game.rewind_tick(id, max_ticks, interpolation_us = 0)` estimates when the input was sent. It subtracts half the smoothed RTT plus any allowance you choose.
- `game.view_tick(id, max_ticks, snapshot_hz = 0)` estimates the remote positions a player saw at that time. It accounts for the trip out to the client and the action's trip back, using a full RTT. Leave `snapshot_hz` at zero if the client displays each snapshot immediately, as in the arena. When using `render_tick(20)`, pass 20 to add the corresponding playback delay. At 100 ms RTT, 20 snapshots per second and zero jitter, the estimate before capping is 200 ms.

Both estimates round to the nearest tick, clamp to your cap and the start of the match, and return -1 for an inactive handle. They assume an approximately symmetric network. Snapshot spacing, buffering and jitter make the exact view uncertain. Choose the settings on the server and discard client claims about how far to rewind.

`history::record` stores a copy, replacing the latest entry for the same tick. It refuses negative or decreasing ticks. Use plain values because slices still borrow their original storage. `lookup(trail, tick, max_age = 0)` defaults to an exact sample. A positive age permits an earlier sample inside the retained range. Queries outside the range fail. Results borrow the ring until its next write or reset.

### Client playback

Start with `var c = client::Client {};` and `c.connect(udp::loopback(7777), "tag-v1")`. A zero result means the handshake started. `c.poll()` returns immediately and `c.wait(max_us)` waits up to the supplied number of microseconds. Handle `Connected`, `Update`, `Message`, `Idle`, `Disconnected`, and `Error` as shown in the [client](../examples/client.goose). Close before reuse.

For smooth remote motion, record each decoded position using `c.playback.latest_tick`, which extends the 32-bit server tick across rollover. At render time, `c.render_tick(snapshot_hz)` gives a fractional position on that timeline. It stays two snapshot intervals plus a capped jitter margin behind arrivals. It pauses on gaps and never goes backwards or beyond known state. It returns -1 when disconnected.

For a 60 Hz simulation sending 20 snapshots per second, allow a gap of six ticks to bridge one missing snapshot.

```goose
let at = c.render_tick(20);
let left, right = history::bracket(trail, at as! i64, 6);
if left && right {
    let fraction = (at - left.tick) / (right.tick - left.tick);
    let x = left.state.x + (right.state.x - left.state.x) * fraction;
    print(x);
}
```

When no pair exists, hold the last known state or snap to a fresh authoritative position. Clear history across teleports and new sessions.

### Local movement prediction

For your own character, apply movement immediately, then reconcile it with a server snapshot. The [round-trip test](../tests/client_test.goose) sends three moves over real UDP, loses one, and has the server block another. The client corrects its position while keeping the third move visible.

1. Allocate `var storage: prediction::Input<u8>[64] = default<prediction::Input<u8>[64]>();` and `var moves = prediction::track(storage[..]);` for one player. Replace `u8` with your own fixed-size command type. Keep both alive across frames.
2. Call `let sequence, sent = c.input("d");` to send an UPDATE. If `sent` is true, save it using `prediction::save(moves, sequence, 'd')`. Apply your movement simulation immediately on success. A zero sequence is valid. Only save successfully sent commands.
3. At the server, validate and simulate the input on your schedule. Include the last **processed** `u.sequence` in the corrected state you send back to that player. The game decides when an input has been superseded, including a rejected move. Use a validity flag or omit the confirmation until the first input is processed.
4. Start from the snapshot's authoritative state. Call `prediction::confirm(moves, sequence)` with its confirmation, then iterate `for i in moves.len` and replay each `prediction::pending(moves, i)` command in order. Only replay simulation. Replaying sounds, effects or reliable actions can duplicate them.

Send fresh inputs periodically, including a neutral command after movement stops. Save and confirm neutral commands too. Otherwise a lost final movement may stay predicted indefinitely. Include the latest confirmation in every snapshot for that player. Match the fixed simulation step on both sides. If the send rate differs from the movement rate, record the steps represented by each command and replay those steps.

The queue handles wraparound and drops earlier lost inputs when a later command is confirmed. Unknown or repeated confirmations remove nothing. If `save` fails because the queue is full, fall back to authoritative movement until a fresh snapshot, then reset the queue. Also call `prediction::reset(moves)` on a respawn, teleport, or reconnect. At 60 commands per second, 64 entries cover just over one second of unconfirmed input.

## Leave and drain

`game.kick(id)` synchronously removes an active player. Clear your own state at the call site. There is no second `Left` event for a local kick. `game.begin_drain()` refuses new players and keeps current ones running. Close once they finish or when your own drain deadline arrives. `game.close()` attempts one shutdown notice per active peer and releases the socket and signal watcher. It is safe to call twice. Queued actions can be lost at shutdown.


## Add a gameplay model

| Need | Modules and working example |
| --- | --- |
| Deterministic turns, canonical checksums and replays | [server.lockstep and server.replay](lockstep.md), [RTS game](rts.md) |
| Route many units to shared goals | [server.navigation](navigation.md) |
| Recover from reconnects or a state mismatch | [server.session, server.transfer and server.catchup](replication.md) |
| Compress against acknowledged state | [server.delta](replication.md#snapshot-deltas) |
| Buffer and predict physical movement, then validate shots | [server.inputs, server.controller, server.fps, server.lag and server.visibility](fps.md) |
| Track local input feedback and simulation cost | [server.metrics](performance.md#gameplay-workloads) |
