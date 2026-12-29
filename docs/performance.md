# Measuring latency

The [load generator](../bench/load.goose) and [server](../bench/room.goose) run as separate compiled Goose processes. Python starts them and collects measurements. The driver admits one IPv4 loopback socket per player, then submits a synchronized wave of updates every frame. It answers heartbeat probes throughout the run.

## Choose a workload

```sh
./bench.sh --players 256 --hz 60 --size 64 --seconds 120
./bench.sh --players 256 --hz 60 --size 64 --seconds 120 --snapshot-hz 20
```

**Echo** measures the transport. The server immediately returns each accepted update to the sender while running a 60 Hz simulation clock. Each `rtt_us` sample starts just before the driver sends an update and ends after the driver reads and decodes that individual reply. Missing echoes have no timing sample.

**Snapshots** measure feedback on a simulation schedule. Add `--snapshot-hz` to broadcast one packet to all players on selected ticks. Each snapshot contains the server's latest processed input sequence for every player. The payload is four bytes per player. With 256 players, each broadcast sends 256 datagrams carrying 1,024 payload bytes each. A 20 Hz schedule can add up to 50 ms of waiting even on a healthy local connection.

Each `feedback_us` sample runs from sending an input until that player receives a snapshot reporting its sequence **or a newer one**. For example, if the first snapshot reports input 2, inputs 0, 1, and 2 each get a measurement ending at that snapshot's arrival. Two were superseded. This models the time until a client can discard a prediction. It does not show that the game applied every command.

- `sent` counts outbound input packets. `server.inputs` counts accepted inputs.
- `received` counts actual inbound game datagrams, either echoes or snapshots. Control traffic is excluded.
- In snapshot mode, `covered` includes the `coalesced` inputs superseded by newer ones. `unconfirmed` counts inputs still newer than the final feedback received by that player. Compare the number of inputs the server accepted with the number sent to measure application-level losses.
- Both workloads include driver work, burst queueing, Linux UDP, server work and scheduling. They exclude Internet transit, encryption, rendering and game physics. Repeat with representative gameplay and your deployment hardware.

## Example runs

A Linux x86-64 cloud VM with a four-CPU quota ran the workloads separately using the pinned `-O2` toolchain. Each run targeted 15,360 inputs/s. The server accepted all **1,843,200** inputs in each run. All echoes and all 623,360 snapshot datagrams reached the driver.

| Measurement | [Echo](benchmark.json) | [20 Hz snapshots](snapshots.json) |
| --- | ---: | ---: |
| Median feedback | 0.838 ms | 33.348 ms |
| p95 | 1.701 ms | 50.423 ms |
| p99 | 4.058 ms | 64.487 ms |
| Maximum | 142.215 ms | 180.979 ms |
| Skipped server ticks | 17 of 7,287 | 12 of 7,311 |
| Longest server tick lateness | 65.747 ms | 66.258 ms |
| Missed driver frame deadlines | 84 | 104 |
| Elapsed time for paced sends | 121.40 s | 121.73 s |
| Server CPU time | 6.80 s | 5.93 s |
| Peak server resident memory | 4,556 KiB | 4,556 KiB |

The 2,435 world broadcasts covered all inputs, with 1,224,489 superseded inside the feedback window. A good median can coexist with visible frame hitches. Treat these numbers as observations from one shared machine and check the tail and skipped ticks on your own hosts.

## Reading the results

- `--players` accepts 1–256, `--hz` 1–240, `--size` 4–1,168 payload bytes, and `--seconds` 1–3,600. Each run is capped at two million samples. The server allocates 256 player slots in every run and increases the handshake budget to 1,024 requests/s to admit a large group quickly. This keeps memory and maintenance capacity fixed across populations.
- The driver preallocates timestamps and a microsecond histogram. Quantiles use nearest ranks. The last histogram bucket includes RTTs of one second and above. The observed maximum is recorded separately. A one-second final receive window allows late echoes or snapshots to arrive before the final count.
- `late_driver_frames` counts skipped scheduling opportunities. The generator shifts its schedule to avoid sending a backlog of artificial bursts. `elapsed_us` measures paced sends. `skipped` and `max_late_us` refer to the server's timeline over its whole lifetime, including admission and the final receive window.
- Memory comes from the server's Linux `VmHWM`. CPU time is its user plus kernel time, sampled just before shutdown. The driver has its own memory and CPU usage.
- The default outgoing byte limit remains in effect. For example, 1,168-byte updates at 60 Hz would cost 72,000 bytes/s per peer including the header. Expect drops above the 65,536-byte default after burst credit runs out. Reduce the snapshot rate or payload, or deliberately change the budget.
- For real matches, estimate fan-out as `(snapshot bytes + 32) × snapshots/s × recipients` before transport overhead. Sending every player's position to everyone can make total bandwidth grow quadratically. Filter by area or visibility and test your actual payload distribution.

## Exercise a full match

```sh
./build.sh
python3 -B tests/soak.py --waves 20 --seconds 15
```

The [soak test](../tests/soak.py) runs a real 32-player tag arena on loopback. Sixteen bots stay connected throughout. Each wave joins another sixteen and terminates one of those clients without a goodbye. The server must time it out and reuse that slot in the next wave. The other rotating players exit normally. At the end, the server must release the long-lived clients with a shutdown notice.

The test checks for reused handles, early disconnects, lost sessions, a changing descriptor count, and failure to score. It records server resident memory and open descriptors after each wave. Look for an upward trend over a longer run. Memory samples cannot prove the absence of leaks. The default three waves take about 36 seconds. Each wave needs at least 12 seconds to exceed the arena's ten-second idle deadline.

## Gameplay workloads

Measure simulation work with real players in separate OS processes, including client prediction, input buffering, movement, collision handling, attacks, replication and recording. `games.sh` builds the [RTS](rts.md) and [FPS](fps.md) binaries. Its standard output is one JSON object per match. A nonzero status indicates a failed invariant or process. Running the following commands separately avoids competition between matches.

```sh
./games.sh rts --players 8 --units 8192 --seconds 120 --impaired --isolate
./games.sh fps --players 16 --seconds 120 --impaired --isolate
./games.sh fps --players 4 --seconds 30 --secure --impaired
```

- `--isolate` uses Linux CPU affinity. It reserves one allowed logical CPU for the server relative to the bots and optional tunnels. Other workloads on the host may still interfere.
- `--impaired` places a UDP relay in front of one client. Both directions receive 15 ms of added delay. It loses an ACK and the original disconnect. In RTS it drops a checkpoint fragment, one batch and one order. In FPS it drops two inputs per 23 and one snapshot per 13, adds jitter, delays selected packets by 85 ms and duplicates some snapshots. These are deterministic stress cases, not a model of every Internet path.
- Use `--snapshot-hz 20` through `--snapshot-hz 60` to vary the FPS broadcast rate at a fixed 60 Hz simulation. FPS filters each player's view against cover by default. `--shared-world` is an explicit opt-in to publish all actors and share packet encodes.
- `--secure` provisions temporary loopback identities, starts a shared QUIC gateway and one tunnel per bot, and removes the identities on exit. Use Python 3.11+ with `venv` and pip. Combining the flags applies the impairments on the client-side UDP leg. Gateway counters and game transport counters measure different layers. Use `--gateways N` to spread encrypted clients over [separate processes](secure.md#distribute-gateway-work).
- By default one client also loses its local baseline or diverges from lockstep, repairs it and reconnects. Use `--no-recovery` for steady play. Add `--record build/name.gsr` for a new file containing the verified replay. The runner accepts 5–900 seconds and two or more players.
- `--outage --seconds 10` replaces the intentional repair with a real five-second outage on the impaired link. Both ends time out. The same client must automatically resume the same seat while the other players keep advancing. In FPS the bounded prediction queue can reset during this test.
- `--check-invalid` also tests corruption, truncation, cross-game schema mismatches, missing file grants and recording exhaustion. The test deliberately fills a 1 KiB journal while the game continues. It verifies the recorded prefix and checks that a second run cannot overwrite it.

### Read the results

| Field | Interpretation |
| --- | --- |
| `p50_step_us`, `p95_step_us`, `p99_step_us` | Wall time in the simulation's tick handler, including replay append and any snapshot sends. The nearest-rank window holds the latest 8,192 samples. It excludes time between events. |
| `over_budget`, `max_step_us` | All steps longer than one tick and the all-time maximum. Budgets are 50 ms at 20 Hz and about 16.67 ms at 60 Hz. |
| `late_us`, `skipped` | Worst scheduler lateness after catch-up and omitted clock ticks. A fast simulation can still fall behind during CPU contention. The example worlds count actual steps separately to preserve deterministic replay. |
| `bytes_in`, `bytes_out` | All transport bytes, including game headers, ACKs and retransmissions. IP, UDP and encryption overhead are outside this counter. |
| `bytes`, `raw_bytes`, `encoded` | FPS snapshot payload bytes including delta headers, uncompressed state bytes for the same sends, and packet encodes across all viewers. |
| `p95_feedback_us` | Per-client delay between a local input and the first snapshot retiring it. Includes inputs retired together, even skipped holes. Pending moves at disconnect or shutdown have no sample. |
| `rtt_us`, `jitter_us` | Final smoothed probe estimates on that transport, reset on reconnect. These are independent of gameplay confirmation time. |
| `resources` | Process CPU seconds and peak resident KiB for the server and each gateway, sampled from Linux /proc before shutdown. These include startup. |
| `digest` | Canonical final world checksum. The runner verifies every intermediate turn while replaying. Each RTS client is checked at its own last turn. |

To collect your own measurements, create a [metrics series](../src/server/metrics.goose) with `metrics::track(storage[..])`, record elapsed microseconds and an optional budget with `metrics::record`, then call `metrics::summary` with separate scratch space. Retrieve summaries away from the tick handler because they sort a copy of the active window. For input feedback use `metrics::feedback`, `sent` and `confirmed` on a single local monotonic clock. Keep in-flight sequence numbers within half of the 32-bit sequence space. Size the stamp ring above the worst expected round trip and monitor `evicted`. Reset the ring on a connection change.

### Comparing FPS rates and gateways

One shared Linux x86-64 VM with a four-CPU quota ran the native optimized server, 16 clients and all tunnel processes. Each row is a separate **30-second match** with visibility filtering, a recording, one deliberately impaired connection and a recovery. Run `./games.sh fps --players 16 --seconds 30 --impaired --isolate --snapshot-hz 20`, then vary the rate and add `--secure --gateways 1` or `--secure --gateways 4`.

Each client measures the time from local input to confirmation. The regular column is the median of the 15 unaffected clients’ individual 95th percentiles. The impaired column is the 95th percentile of the remaining client. Gateway CPU seconds sum all gateway processes, excluding the client tunnels. All six replays matched.

| Snapshots/s | Path | Regular p95 | Impaired p95 | Gateway CPU | Clock skips |
| ---: | --- | ---: | ---: | ---: | ---: |
| 20 | Private UDP | 83.08 ms | 168.96 ms | — | 1 |
| 20 | 1 QUIC gateway | 128.72 ms | 194.60 ms | 17.61 s | 13 |
| 20 | 4 QUIC gateways | 95.57 ms | 171.68 ms | 23.64 s | 3 |
| 60 | Private UDP | 42.98 ms | 117.37 ms | — | 3 |
| 60 | 1 QUIC gateway | 119.71 ms | 144.47 ms | 18.18 s | 3 |
| 60 | 4 QUIC gateways | 80.90 ms | 133.36 ms | 27.13 s | 5 |

On this host, higher snapshot rates reduced typical confirmation delays and required more bandwidth. Splitting credentials and traffic across four gateways reduced the measured p95 at both rates and used more combined CPU. For instance, at 60 Hz the four gateways used about 27 CPU seconds over the run. A single gateway used about 18. These runs differ in scheduler noise, retries and match history. Repeat before choosing a configuration.

### Full encrypted matches

Two further runs used the same VM and the same impairment and recovery settings. Both matches lasted **120 seconds**. The first client played through a relay with delay and loss. Each authenticated tunnel had a distinct credential. Every recording was simulated again from the starting checkpoint.

```sh
./games.sh rts --players 8 --units 8192 --seconds 120 --secure --gateways 2 --impaired --isolate
./games.sh fps --players 16 --snapshot-hz 60 --seconds 120 --secure --gateways 4 --impaired --isolate
```

| Game | Simulated turns | p99 step | Maximum step | Over budget | Clock skips | Server peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RTS | 2,400 | 22.01 ms | 104.92 ms | 7 | 0 | 19.9 MiB |
| FPS | 7,199 | 1.35 ms | 38.98 ms | 3 | 4 | 17.1 MiB |

The RTS match applied **9,538 orders** across 8,192 units and completed 16,679,812 cell moves. Of the valid submissions, 5 arrived after the requested deadline. The scheduler shifted 5 orders to preserve ordering or recover a missed deadline and refused 0 that did not fit. Every client matched the authoritative checksum at its last turn.

The FPS match accepted **113,586 inputs** and resolved 13,952 shots, 10,066 hits and 3,316 eliminations. Snapshot payloads, including delta headers, used 21.46 MB against 76.45 MB of full state, saving 71.9%. Regular p95 feedback as defined above was 109.14 ms. The impaired client measured 172.44 ms.

[Measurement data](gameplay.json) includes server counters, replay sizes, gateway CPU and relay losses. Clock skips cover the entire server lifetime including tunnel setup. Maximum step time and deadline misses matter even when the p99 fits. These are local observations with scripted players on a shared machine. Re-run with your own rules, maps, hardware, player distribution and network before sizing a competitive service.
