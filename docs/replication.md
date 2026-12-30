# Reconnect, synchronize and record

The network server owns transient player handles. A game owns longer-lived seats, simulation time, and the bytes that represent a world. The [RTS](rts.md) sends a checkpoint plus authoritative turns. The [FPS](fps.md) sends replaceable snapshots against a baseline each player acknowledges. Both use the same reconnect and replay machinery.

## Keep a seat across connections

Use [server.session](../src/server/session.goose) with a fixed array of `session::Seat`, one entry per logical player. A seat holds the game's nonzero account ID, current player handle (zero offline), grace deadline and a private resume credential. Store scores and persistent state by seat. Continue checking the full transport handle before processing network input.

1. Enable `server::Config.allow_replacement` if a verified reconnect should be possible while the old connection is still live. The server will surface validated requests at capacity. The application still decides which player, if any, can be replaced.
2. On `Request` with a fresh grant, check account and match authorization. Then call `session::join(game, seats[..], account)`. See [single-use admission tickets](api.md#admit-authorized-players). A duplicate account is refused. The version strings in the examples are for local testing.
3. For a resume request call `session::resume(game, seats[..], r.ticket)`. Either call returns a zero-based seat or -1 and completes admission or rejection. Read the new handle from `seats[seat].player`. Invalidate all connection-local queues, old acknowledgments and prediction state. A live replacement sends a kick to the old handle during the call. There is no separate departure event for this replacement.
4. The first ordered server message contains a new credential. Store it privately with `session::remember(key, m.data)` and retrieve the seat with `session::index(key)`. Reconnect a closed client with `session::reconnect(c, address, key)`. Zero means the handshake started. Wait for the new credential and an authoritative checkpoint or full snapshot before resuming.
5. On `Left`, call `session::leave(seats[..], l.player)`. After a server-initiated kick call it explicitly. The default 30-second reservation is configurable up to one hour. Pass zero for logout. A stale departure cannot unbind a newer player. The examples pause after the last reservation expires.

The 20-byte credential is `GR`, version 1, seat u8 and 16 bytes of OS randomness. Each successful bind invalidates its predecessor immediately. Loss of the entire new connection before receiving its first reliable message can leave a player without a valid credential. After **independent account reauthentication and authorization for this match**, `session::reauthorize(game, seats[..], account)` can replace the existing reservation. Never trust an account ID supplied by the reconnecting client. An expired reservation requires fresh admission. These are in-process reservations. A server restart needs a separate persistence and authorization policy.

Keep credentials out of recordings and logs. A replay checksum detects accidental divergence. Only an authenticated transport protects the bytes in transit. Use [QUIC](secure.md) or an equivalent protected network.

## Snapshot deltas

Allocate fixed state slots on each side. The client acknowledges a snapshot only after validating and installing it. A negative acknowledgment requests a full frame. This complete program loses its client baseline and recovers without accepting a partial update.

```goose
import server.delta;

fn main() {
    var send_entries: delta::Entry[4] = [delta::Entry {}; 4];
    var recv_entries: delta::Entry[4] = [delta::Entry {}; 4];
    var send_bytes: u8[256] = [0; 256];
    var recv_bytes: u8[256] = [0; 256];
    var tx = delta::cache(send_entries[..], send_bytes[..]);
    var rx = delta::cache(recv_entries[..], recv_bytes[..]);
    var state: u8[64] = [0; 64];
    var buf: u8[88] = [0; 88];
    var temp: u8[64] = [0; 64];
    let full = delta::pack(tx, buf[..], 1, state[..]);
    assert(delta::remember(tx, 1, state[..]));
    assert(delta::receive(rx, buf[..full], temp[..]));
    let ack: i64 = rx.latest;
    state[8] = 7;
    let patch = delta::pack(tx, buf[..], 2, state[..], ack);
    assert(patch < full);
    delta::reset(rx);
    assert(!delta::receive(rx, buf[..patch], temp[..]));
    let repair = delta::pack(tx, buf[..], 2, state[..], -1);
    assert(delta::receive(rx, buf[..repair], temp[..]));
    assert(delta::lookup(rx, rx.latest) == state[..]);
}
```

- **Send** a new, wrapping u32 snapshot number. Use the same immutable state to pack all recipients before calling `delta::remember` once. Each cache slot has capacity `storage.len / entries.len`. Hold enough slots for the worst expected acknowledgment lag. The FPS example uses 32 slots, covering 1.6 seconds at 20 Hz or about 533 ms at 60 Hz.
- **Fan out** with `delta::batch(variants[..], storage[..], number, state)`, then `delta::packet(batch, cache, ack)` per recipient. Send the borrowed packet before the next call. Variants reuse encoded bytes for identical baselines. Reserve at least `state.len + 24` bytes per variant. Additional distinct baselines evict earlier variants. Keep separate caches for different audiences.
- **Receive** into separate scratch storage. `delta::receive` returns false for a stale number, missing or mismatched base, invalid size, bad checksum or malformed patch. Published cache entries are unchanged. Only inspect the new state through `delta::lookup` after success. Validate the game schema before installing or acknowledging it. Reset both sides appropriately on a new connection.
- **Repair** using an acknowledgment of -1 on the next input. Expired acknowledgments, changed size, non-beneficial patches and unavailable baselines produce a full frame. Send periodic keyframes as a safety net. The game must fit its full state in **1,144 bytes** for one UDP update. Larger logical states need visibility filtering, independent application objects or an ordered checkpoint.

### Filter before encoding

[server.visibility](../src/server/visibility.goose) supplies `project(destination, canonical, header_bytes, visible[..])` for layouts with a public header and equally sized records. Set one boolean per record from an authoritative policy such as line of sight, team, observer role or distance. The destination must be the same length as the input and be either a separate buffer or exactly the same slice. The function zeros hidden records, checks the layout before writing and returns a boolean. Keep all private data out of the public header. Supply an independent baseline history for each audience, clearing it on reassignment. The [FPS example](fps.md#limit-what-each-player-sees) uses individual views by default.

### Delta format

All multibyte fields are little-endian. The 24-byte header contains `GD`, version byte 1, flags byte (0 full, 1 patch), and five u32 fields for snapshot number, base number, state size, base checksum and reconstructed checksum. A full frame zeros both base fields and carries the complete state. A patch stores one bit per state byte, lowest bit first within each mask byte, followed by changed bytes in increasing offset order. Unused bits are zero. The codec accepts states from 1 byte to 1 MiB outside the game transport. Both hashes use the [lockstep checksum](lockstep.md#binary-layout-version-1).

## Send a checkpoint while the game runs

Use [server.transfer](../src/server/transfer.goose) over the ordered channel. A chunk contains `GC`, version 1, zero, then four little-endian u32 values for nonzero stream ID, total size, offset and complete checksum. A command in the opposite direction has a nonzero fourth byte. Payload is 492 bytes except for the final fragment. The receiver supplies bounded storage. The codec's maximum is 16 MiB.

1. Keep the checkpoint immutable from `transfer::begin` through `transfer::done`. Call `transfer::pump` on later ticks until all fragments have entered the reliable window. Zero progress means retry later. Never interleave two checkpoint streams.
2. Pass ordered fragments to `transfer::receive`. Accept the bytes only after `Complete` and game validation. On `Invalid` abandon the stream and coordinate a reset. Reset the receive cursor for each new checkpoint. Completion at the sender only means queued.
3. For a live lockstep game, [server.catchup](../src/server/catchup.goose) combines transfer with a caller-sized ring of encoded turns. Start the ring at the same cursor as the initial checkpoint. Append each authoritative turn once. Use one `Link` per connection. Call `start` with the exact current checkpoint and `pump` every tick. `Pending` preserves progress, `Current` means fully queued, `Rebase` calls for a new checkpoint after an expired history and `Closed` retires the link.

## Record and replay

Both examples accept a new filename and an optional recording limit in KiB. Restrict file access to a private directory. For example, start a server with a 32 MiB recording budget and replay it after graceful shutdown.

```sh
mkdir -p build/replays
./build/fps --allow-files "$PWD/build/replays" -- serve 7777 "$PWD/build/replays/match.gsr" 32768
# After Ctrl+C or SIGTERM
./build/fps --output-limit 33554432 --allow-files "$PWD/build/replays" -- replay "$PWD/build/replays/match.gsr"
```

The host needs Linux `openat2` support for restricted file access. If creation fails despite a new filename and a writable grant, check the host kernel, container policy and [emulator version](operations.md). Keep file access restricted to the recording directory.

The example writes an initial checkpoint, records in a preallocated buffer, closes the socket and atomically replaces the file on graceful shutdown. **A crash may leave only the initial checkpoint.** The default is 16 MiB, configurable up to 128 MiB. Full buffers preserve a valid prefix, keep the match running and report the last recorded turn with nonzero exit status at shutdown.

For the FPS example, budget `60 + 40 × slots` bytes for the initial journal and up to `26 + 15 × slots` bytes per turn. At 64 seats and 60 Hz this is up to 59,160 bytes/s. A 16 MiB recording holds about 283 seconds at that rate. Use 65,536 KiB for 15 minutes and allow 67,108,864 bytes for the subsequent replay read. The match runner sizes its buffer and replay limit automatically. The live FPS packet format changed, while the replay reader still accepts earlier 16-seat recordings.

Use unique filenames with one writer per match. A path existence check is not a lock between processes. Use only locally generated files in a trusted directory. Set wtime's `--output-limit` to cap a whole-file read before allocation. The readers also check the game schema, lengths, checksum chain and each simulated result. For crash recovery, send completed journal segments to durable storage outside the simulation loop. The [replay library](lockstep.md) supports new checkpoints, validation and seeking. Include all hidden simulation history needed for a deterministic restart.
