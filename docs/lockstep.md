# Lockstep and replay

Use [lockstep](../src/server/lockstep.goose) when every participant can simulate the same result from the same world and orders. A strategy game can send a squad order once and advance thousands of units locally. The server decides which commands belong to each turn. The [example simulation](../examples/strategy.goose) uses integer arithmetic and a fixed traversal order.

The lockstep coordinator supports **1–16 logical slots**. Keep the mapping from player handles to slots in your game. A reconnect may get a new network handle and still own the same slot. A turn carries one command of 1–16 bytes per slot, or a no-op. Even the largest coordinated turn fits in one reliable message.

Games that send snapshots can record **up to 64 slots** in a local replay. The [FPS server](../examples/fps.goose) builds one `lockstep::Turn` from the inputs it actually simulated. Clients receive filtered snapshots. The full turn stays on the server for replay.

## Run one turn

This complete program starts from turn 100, records one turn and replays it against a fresh copy. The example world contains one byte per player. Each order adds to that player's score.

```goose
import server.lockstep;
import server.replay;

fn step(scores: u8[8]&, t: const lockstep::Turn&) -> u32, bool {
    if t.players != scores.len { return 0, false; }
    for i in t.players {
        let data = t.commands[i].data[..];
        if data.len == 0 { continue; }
        if data.len != 1 || data[0] > 3 { return 0, false; }
        scores[i] += data[0];
    }
    return lockstep::checksum(scores[..]), true;
}

fn main() {
    var scores: u8[8] = [0; 8];
    var storage: u8[4096] = [0; 4096];
    var log, created = replay::begin(storage[..], 1, 8, 100, scores[..]);
    assert(created);

    var game = lockstep::Coordinator {};
    assert(lockstep::start(game, 8, 100));
    let order: u8[1] = [2];
    assert(lockstep::submit(game, 3, 101, 0, order[..]));
    var turn = lockstep::Turn {};
    assert(lockstep::advance(game, turn, log.cursor.checksum));
    let checksum, valid = step(scores, turn);
    assert(valid);
    turn.after = checksum;
    assert(replay::append(log, turn));

    var reader, loaded = replay::open(replay::bytes(log), 1);
    assert(loaded && reader.checkpoint.len == 8);
    var copy: u8[8] = [0; 8];
    copy[..].copy_from(reader.checkpoint);
    var local = reader.start;
    while replay::next(reader, turn) {
        let ok = lockstep::apply(local, turn, copy) { world, batch => step(world, batch) };
        assert(ok);
    }
    assert(local == reader.end && copy == scores && copy[3] == 2);
}
```

The example asserts known inputs. For remote orders, handle rejection without stopping the match.

## Schedule and deliver orders

1. Start the coordinator with the number of seats and the last **completed** turn. Initial state is turn zero. Start again on a restored checkpoint to clear pending commands.
2. Choose a future turn for each command. For 20 turns/s, two turns of lead allow roughly 100 ms for travel and scheduling. Include a margin for jitter. Use `encode_command(out, number, sequence, bytes)` and queue the returned bytes with the client's `reliable`. Zero length reports failure.
3. On a server `Message`, decode with `decode_command(bytes, order)` into a `lockstep::Command`. Resolve the logical slot from the session and check the order's shape, ownership, permissions and targets. Then call `submit(game, slot, order.number, order.sequence, order.data[..])`. The library copies the order. Recheck state-dependent rules when executing it.
4. Only the next 32 turns are open. Completed, out-of-range and empty orders are refused. For one slot and turn, the highest unsigned revision wins. Equal revisions choose the lexicographically smallest byte string, including shorter prefixes first. Exact duplicates return false. Revisions may start again at zero each turn. `discard(game, slot)` removes that slot's queued orders on a change of ownership.
5. Freeze a turn with `advance(game, turn, before)`. Missing slots become no-ops. To wait for everyone, pass `true` as the fourth argument. A wait with missing orders returns false and leaves the turn open. Use `missing(game)` to count missing orders, then apply your deadline policy. An explicit one-byte pass can satisfy a strict barrier. Schedule on the server and keep simulation turns consecutive even if the network tick scheduler skips time.
6. Simulate the frozen turn in ascending slot order and set `turn.after`. Encode it with `lockstep::encode(out, turn)` and send the same bytes to all replicas. Keep unsent turns available if `reliable` returns false. [Catch-up](../src/server/catchup.goose) sends a checkpoint and subsequent turns to a slower peer.

A turn number is a positive integer up to 2⁶³−1. At that limit `missing` returns −1 and `advance` returns false. There is no implicit wrap.

## Detect divergence

Serialize all simulation inputs explicitly, including random state, cooldowns and any counters that affect later outcomes. Use stable ordering and fixed numeric precision. Exclude pointers, padding, wall times, visual effects and transport state. Checksum the exact bytes you would use to restore the world.

On each client, decode with `lockstep::decode(bytes, turn)` and check against a `lockstep::Cursor`. The cursor tracks player count, last completed turn and state checksum. For small value-only worlds, `apply` runs your callback against a copy and commits only when it returns a matching checksum and true. Keep side effects outside this callback. Copies of references or slices still alias the original.

For larger simulations, check `expected(cursor, turn)`, step into scratch storage, then call `verify(cursor, turn, local_checksum)`. Install the result only on success. A mismatch leaves the cursor unchanged. Pause the replica, request a trusted checkpoint and resume with the following turn. A duplicate older turn can simply be ignored.

## Record, rotate and resume

[Replay journals](../src/server/replay.goose) use caller-owned memory. `begin(storage, game, players, completed_turn, checkpoint)` copies a 1-byte to 16 MiB checkpoint. The game identifier is a `u32` chosen by your application. Change it when command semantics, rules or state representation change.

| Use | Maximum slots | Maximum encoded turn |
| --- | ---: | ---: |
| Coordinator and ordered catch-up | 16 (`lockstep::MAX_PLAYERS`) | 360 bytes (`lockstep::MAX_BATCH`) |
| Local turn codec and journal | 64 (`lockstep::MAX_TURN_PLAYERS`) | 1,368 bytes (`lockstep::MAX_TURN_BYTES`) |

For a larger journal, fill `turn.commands` directly and set `turn.players` to the slot count in the checkpoint. Each nonempty command must have the current turn number. Leave unused commands at their default values. Ordered catch-up refuses streams over 16 slots because a later turn could exceed the 512-byte reliable message limit.

- `append(log, turn)` requires a consecutive number and the previous state checksum. Reserve `2 + lockstep::encoded_size(turn)` bytes. A failed append leaves the segment unchanged. For capacity exhaustion, save the segment and start another with a fresh checkpoint. The recorded history contains finalized turns only.
- `bytes(log)` borrows the used prefix. Copy or save it before the next write, which updates the header. Keep persistence work off the simulation loop. `reopen(storage, used, game)` checks an existing prefix for continued appends.
- `open(bytes, game)` checks the entire segment, including sizes, version, checksums and turn continuity. It borrows immutable bytes. Validate the checkpoint using your game decoder before use. The file cursor advances through recorded claims. Use a separate simulation cursor and verify each resulting world.
- To catch up from a trusted local state, `seek(reader, local)` checks the turn and checksum against the journal and positions the reader **after** it. Continue with `next`. Seeking never restores or simulates a world. Seeking outside the segment or with a different checksum leaves the reader unchanged.

## Schedule flexible movement

Use `lockstep::schedule(coordinator, seat, requested, sequence, bytes, slack)` for a reliable stream of movement intents. Each invocation appends one distinct intent after that seat's last pending order, no earlier than the requested turn. It returns the actual assigned turn or zero if it cannot fit within the 32-turn horizon and the allowed delay. The delay must be between 0 and 32 turns. Use a short delay for orders whose value expires quickly. The [RTS server](../examples/rts.goose) allows at most eight turns for squad goals.

Send flexible orders over the ordered channel once. Its retransmissions are deduplicated by the transport. If you resubmit an intent at application level after a disconnect, handle duplicates in your own game. Keep `submit` for exact turns and revision selection. A subsequent explicit revision via `submit` can replace a pending intent, so decide which policy owns each slot. All clients simulate the assigned turn and the replay records that same turn.

## Binary layout, version 1

All integers are little-endian. Every frame begins with two ASCII bytes and a one-byte version. FNV-1a uses offset 2166136261 and multiplier 16777619 with unsigned 32-bit wrap. It detects accidental corruption and simulation mismatches. Authenticity requires a trusted channel or independent file verification.

| Frame | Remaining fields, in order |
| --- | --- |
| `GC` command, 17–32 bytes | Body length u8, turn u64, revision u32, body |
| `GT` authoritative turn, 25–1,368 bytes | Slots u8, turn u64, prior and resulting checksums u32 each, one entry per slot in ascending order, checksum u32 of all preceding frame bytes |
| Slot entry | Zero byte for no-op. Otherwise length u8, revision u32, body |
| `GR` journal header, 36 bytes | Slots u8, game u32, completed turn u64, checkpoint length u32, checkpoint checksum u32, record count u32, total bytes u32, checksum u32 of the first 32 header bytes |
| Journal body | Checkpoint followed by records. Each record is a u16 byte count and a complete `GT` frame |

The [lockstep tests](../tests/lockstep_test.goose) and [journal tests](../tests/replay_test.goose) contain fixed byte examples, reordered inputs, rollover boundaries, malformed records and mid-match restoration.
