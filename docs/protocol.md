# Datagram protocol v1

This is the contract used by the [Goose client](../src/server/client.goose), [server](../src/server.goose), and [independent Python tests](../tests/integration.py). One UDP datagram carries exactly one frame. A session is identified by its source address and port, player handle, and token. Run the protocol over a protected path. Every field, including ticket and token, is visible to anyone on the path.

## Frame layout

All integers are unsigned and little-endian. The maximum datagram payload is 1,200 bytes including the 32-byte header. The UDP length determines the body length. There is no application fragmentation or compression.

| Byte offset | Width | Meaning |
| ---: | ---: | --- |
| 0 | 2 | ASCII `GS`, bytes `47 53` in hex |
| 2 | 1 | Version 1 |
| 3 | 1 | Kind, from the table below |
| 4 | 4 | Player handle, 0 before admission |
| 8 | 16 | Opaque server token, all zero only on HELLO |
| 24 | 4 | Sequence, nonce word, rate, or reason |
| 28 | 4 | Tick or nonce word |
| 32 | 0–1,168 | Kind-specific body |

A Python reader can use `struct.Struct("<2sBBI16sII")`. Treat the token as 16 opaque bytes. Reject truncated, oversized, unknown-version, and incorrectly shaped frames before touching session state. [wire.goose](../src/server/wire.goose) defines all allowed shapes.

| Value | Kind | Player | Sequence | Tick | Body bytes |
| ---: | --- | --- | --- | --- | ---: |
| 1 | HELLO | 0 | Nonce low | Nonce high | 0 |
| 2 | CHALLENGE | 0 | Echo | Echo | 0 |
| 3 | JOIN | 0 | Echo | Echo | 0–256 ticket |
| 4 | WELCOME | Assigned | Tick rate, 1–1,000 Hz | Server tick | 0 |
| 5 | REFUSE | 0 | FULL or DENIED | 0 | 0 |
| 6 | UPDATE | Assigned | Stream sequence | Sender tick | 1–1,168 |
| 7 | MESSAGE | Assigned | Ordered sequence | 0 | 1–512 |
| 8 | ACK | Assigned | One MESSAGE sequence | 0 | 0 |
| 9 | PING | Assigned | Probe identifier | Sender tick | 0 |
| 10 | PONG | Assigned | Echo | Echo | 0 |
| 11 | BYE | Assigned | Exit reason | 0 | 0 |

## Admission

1. The client chooses a fresh nonzero 64-bit nonce and sends HELLO. Keep the same UDP socket throughout the session.
2. The server replies with CHALLENGE containing an OS-generated, nonzero 128-bit token and the echoed nonce. It retains up to 256 address-bound challenges for three seconds. Duplicate HELLO replies are spaced at least 100 ms apart while the challenge is pending. No player slot is assigned yet.
3. Check the source endpoint and nonce. Send JOIN with the echoed token and nonce, plus any application ticket. The server verifies all of them except the ticket, which is passed to the game's admission handler. A full, draining, or rejecting server sends REFUSE with the same token. With `allow_replacement`, a full server first lets the game check a resume credential.
4. WELCOME contains the allocated handle, same token, tick rate, and current tick. Check the endpoint and token before accepting. A repeated matching JOIN resends WELCOME without a new admission or resetting the streams. An active endpoint cannot create another session concurrently. The optional [seat protocol](replication.md) allows a different nonce from that same endpoint to replace the old handle only after the game authorizes its removal.

The bundled client retries at 250 ms intervals, repeating HELLO periodically to recover expired challenges. Its handshake deadline is the greater of three seconds and the local idle timeout. A server may silently drop traffic when it has no challenge slots or the handshake budget is exhausted. Address or port changes require a fresh connection. A new endpoint does not inherit the previous handle.

## State and actions

Maintain independent UPDATE and MESSAGE counters in each direction. Start at zero and wrap modulo 2³². Treat `a` as newer than `b` when `0 < ((a - b) & 0xffffffff) < 0x80000000`. Exactly half a sequence space apart is ambiguous.

**UPDATE** carries replaceable information. The [delta codec](replication.md#snapshot-deltas) references only a separately acknowledged, retained baseline. It falls back to a complete frame when needed. The first valid sequence establishes a baseline. Deliver only newer packets. Never ACK or retry updates. Old packets inside the loss-estimation window can repair a sequence gap without changing the last delivered value. Server ticks also wrap modulo 2³². Client ticks are untrusted metadata.

**MESSAGE** carries one invocation on a single ordered channel. A receiver expecting sequence `N` buffers first arrivals in `[N, N+16)` modulo 2³². ACK each accepted message, including duplicates already buffered or delivered. Discard messages beyond the window without ACK. Deliver consecutive messages starting at `N`, once per session, even if they arrived in reverse order. A duplicate cannot replace stored bytes.

**ACK** confirms only its named sequence. Release that exact sent slot. Do not advance the sender more than 16 sequence positions beyond the oldest missing ACK. An ACK for a free, unsent, or different-generation slot has no effect. If a sequence exhausts its retries, end the session to avoid silently creating a permanent gap.

Before RTT samples, the initial retry delay is 250 ms. Afterward it is the smoothed RTT plus the larger of 10 ms and four jitter estimates, clamped to 50 ms through 2 s. Each subsequent interval doubles up to 2 s. The sender allows eight attempts including the first transmission, and waits the last interval before closing. A nonblocking socket send failure costs an attempt. Running out of byte budget defers the attempt.

## Probes and termination

Both sides can initiate PING. Reply with PONG carrying the same sequence and tick. Accept at most one reply for each outstanding probe and measure elapsed time locally. Only a fresh update, new message, valid outstanding ACK, or matching PONG refreshes the idle deadline. Answer probes even while paused. A client sending only PING will time out.

| Value | Reason | Used by |
| ---: | --- | --- |
| 1 | QUIT | Client departure |
| 2 | TIMEOUT | Idle deadline or local handshake timeout |
| 3 | UNDELIVERED | Reliable retry exhaustion |
| 4 | SHUTDOWN | Server close |
| 5 | KICKED | Server-initiated removal |
| 6 | FULL | Admission at capacity |
| 7 | DENIED | Application denial or draining |

BYE is best effort. A valid client BYE always becomes a QUIT event on the server. A lost BYE is handled by expiry. REFUSE is used only during admission. Never reuse old tokens, message counters, or history after establishing a new session.


## Optional application payloads

The 32-byte transport header and its counters stay unchanged. Application schemas use their own sequence spaces. [Lockstep commands and batches](lockstep.md#binary-layout-version-1), [resume credentials and checkpoint chunks](replication.md), [snapshot deltas](replication.md#delta-format) and [FPS moves](fps.md#input-format-and-measurements) are opt-in. The [encrypted transport](secure.md) carries each complete frame as a QUIC datagram.
