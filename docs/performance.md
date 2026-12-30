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

Measure simulation work with scripted clients in separate OS processes, including client prediction, input buffering, movement, collision handling, attacks, replication and recording. `games.sh` builds the [RTS](rts.md) and [FPS](fps.md) binaries. Its standard output is one JSON object per match. Use `--summary` for a short report with the tick budget, deadline misses, gameplay counters and replay result. A nonzero status indicates a failed invariant or process. Running the following commands separately avoids competition between matches.

```sh
./games.sh rts --players 8 --units 8192 --seconds 120 --impaired --isolate
./games.sh fps --players 16 --seconds 120 --impaired --isolate
./games.sh fps --players 4 --seconds 30 --secure --impaired
```

- `--isolate` uses Linux CPU affinity. It reserves one allowed logical CPU for the server relative to the bots, any active relay and optional tunnels. Other workloads on the host may still interfere.
- `--impaired` places a UDP relay in front of one client. Both directions receive 15 ms of added delay. It loses an ACK and the original disconnect. In RTS it drops a checkpoint fragment, one batch and one order. In FPS it drops two inputs per 23 and one snapshot per 13, adds jitter, delays selected packets by 85 ms and duplicates some snapshots. These deterministic stress cases cover selected packet faults. Test real Internet paths separately.
- Use `--snapshot-hz 20` through `--snapshot-hz 60` to vary the FPS broadcast rate at a fixed 60 Hz simulation. FPS filters each player's view against cover by default. `--shared-world` is an explicit opt-in to publish all actors and share packet encodes.
- Use `--buffer-ticks 0` through `--buffer-ticks 7` to tune the [FPS input queue](fps.md#keep-input-latency-from-building-up). The default is two. Compare confirmation percentiles and prediction corrections on the same connection.
- `--secure` provisions temporary loopback identities, starts a shared QUIC gateway and one tunnel per bot, and removes the identities on exit. Use Python 3.11+ with `venv` and pip. Combining the flags applies the impairments on the client-side UDP leg. Gateway counters and game transport counters measure different layers. Use `--gateways N` to spread encrypted clients over [separate processes](secure.md#distribute-gateway-work).
- By default one client also loses its local baseline or diverges from lockstep, repairs it and reconnects. Use `--no-recovery` for steady play. Add `--record build/name.gsr` for a new file containing the verified replay. The runner accepts 5–900 seconds and two or more players.
- `--outage --seconds 10` replaces the intentional repair with a real five-second outage on the impaired link. Both ends time out. The same client must automatically resume the same seat while the other players keep advancing. In FPS the bounded prediction queue can reset during this test.
- `--check-invalid` also tests corruption, truncation, cross-game schema mismatches, missing file grants and recording exhaustion. The test deliberately fills a 1 KiB journal while the game continues. It verifies the recorded prefix and checks that a second run cannot overwrite it.

### Simulate a link

Compare players on loopback with players behind a local delay and loss relay. The same options work for both games and can be combined with `--secure`. Use the custom controls separately from the fixed `--impaired` and `--outage` scenarios.

```sh
# Half of an eight-player FPS room has another 80 ms of round-trip delay.
./games.sh fps --players 8 --seconds 15 --no-recovery --snapshot-hz 60 --summary \
  --link-players 4 --rtt-ms 80 --jitter-ms 5 --loss-percent 2
# Put every RTS client on a delayed link and check the order schedule.
./games.sh rts --players 4 --units 2048 --seconds 20 --no-recovery --summary \
  --link-players 4 --rtt-ms 120 --jitter-ms 10 --loss-percent 1
```

| Option | Effect |
| --- | --- |
| `--link-players N` | Apply the link to the first N clients, default one. Each has a separate local socket, queue and random sequence. |
| `--rtt-ms N` | Add 0–400 ms of round-trip delay to game packets, half on each leg. |
| `--jitter-ms N` | Add an independent uniform offset between −N and +N ms to each one-way delay. N can be at most half the round trip. Packets may arrive out of order. |
| `--loss-percent P` | Independently drop each update, reliable message and ACK with probability P percent (0–20, fractions allowed). Retries are also eligible. Connection setup packets, probes and disconnects are delayed but exempt from loss. |

Omitted delay, jitter and loss values default to zero. The summary compares the median of individual FPS p95 confirmation times for each group. In JSON, `link.traffic` gives one entry per simulated player in client order. `up` and `down` count eligible packets before loss. `up_lost` and `down_lost` count dropped packets and default to zero when absent.

The relay runs on the client-side UDP leg, so an encrypted run still uses local QUIC paths. The test measures how the game handles delayed and missing messages. It cannot reproduce a distant network's congestion control, bandwidth ceiling or routing behavior. Each random sequence is seeded by client index. Process scheduling and retransmissions can change which packets encounter loss. Allow time for recovery on slow links, especially for large RTS checkpoints. Use `--no-recovery` to measure steady play.

### Read the results

| Field | Interpretation |
| --- | --- |
| `p50_step_us`, `p95_step_us`, `p99_step_us` | Wall time in the simulation's tick handler, including replay append and any snapshot sends. The nearest-rank window holds the latest 8,192 samples. It excludes time between events. |
| `over_budget`, `max_step_us` | All steps longer than one tick and the all-time maximum. Budgets are 50 ms at 20 Hz and about 16.67 ms at 60 Hz. |
| `late_us`, `skipped` | Worst scheduler lateness after catch-up and omitted clock ticks. A fast simulation can still fall behind during CPU contention. The example worlds count actual steps separately to preserve deterministic replay. |
| `bytes_in`, `bytes_out` | All transport bytes, including game headers, ACKs and retransmissions. IP, UDP and encryption overhead are outside this counter. |
| `bytes`, `raw_bytes`, `encoded` | FPS snapshot payload bytes including delta headers, uncompressed state bytes for the same sends, and packet encodes across all viewers. |
| `buffer_ticks`, `trimmed` | FPS target backlog after consuming an input, and the number of excess movements retired across all clients. Game steps and button transitions are separate from this count. |
| Client `orders`, `applied_orders` | In RTS, the first counts orders queued by the client. The second counts that seat's commands in the replay. Every player must have at least one applied order. Some queued orders can still be in flight or scheduled for later when the match ends. |
| `p95_feedback_us` | Per-client delay between a local input and the first snapshot retiring it. Includes inputs retired together, even skipped holes. Pending moves at disconnect or shutdown have no sample. |
| `rtt_us`, `jitter_us` | Final smoothed probe estimates on that transport, reset on reconnect. These are independent of gameplay confirmation time. |
| `resources` | Process CPU seconds and peak resident KiB for the server and each gateway, sampled from Linux /proc before shutdown. These include startup. |
| `digest` | Canonical final world checksum. The runner verifies every intermediate turn while replaying. Each RTS client is checked at its own last turn. |

To collect your own measurements, create a [metrics series](../src/server/metrics.goose) with `metrics::track(storage[..])`, record elapsed microseconds and an optional budget with `metrics::record`, then call `metrics::summary` with separate scratch space. Retrieve summaries away from the tick handler because they sort a copy of the active window. For input feedback use `metrics::feedback`, `sent` and `confirmed` on a single local monotonic clock. Keep in-flight sequence numbers within half of the 32-bit sequence space. Size the stamp ring above the worst expected round trip and monitor `evicted`. Reset the ring on a connection change.

### Interpret a slow match

| Observation | What to check first |
| --- | --- |
| Steps frequently exceed 50 ms for RTS or 16.67 ms for FPS | Profile the simulation and per-client replication separately. Repeat with your largest map, busiest unit formation and maximum number of viewers. |
| Step p99 fits and the clock still skips | Check the longest pauses, scheduler delay, receive load and the CPU use of other rooms and gateways on the host. A step timer excludes gaps between events. |
| FPS confirmation takes much longer than measured RTT | Compare input backlog, lost copies, snapshot rate and gateway load. Shorter queues can increase prediction corrections. RTT is a smoothed probe value, so do not subtract it from a percentile to infer exact processing cost. |
| Late RTS orders or recurring checkpoints | Check scheduling lead, retries and whether a late joiner can download the map and catch up inside the history window. |
| A room passes locally but slows down across regions | Test with clients in the intended regions. Collect link loss, jitter and confirmation percentiles separately for each region. |

Before sizing a fleet, repeat with multiple rooms, a realistic mix of players, your production access checks and the same CPU allocation as the deployment. Validate individual slow clients as well as the room median. The workload runner puts all game clients and tunnels on one machine. In a deployment, client-side CPU and network paths will differ.

### Comparing FPS rates and gateways

One shared Linux x86-64 VM with a four-CPU quota ran the native optimized server, 16 clients and, where applicable, the tunnel processes. All runs used the two-tick input queue target. The original single-player relay used default CPU placement for these and the following fixed-impairment trials. The current runner also pins that relay with the clients under `--isolate`. Encrypted runs used qh3 2.1.2. Each row is a separate **30-second match** with visibility filtering, a recording, one deliberately impaired connection and a recovery. Run `./games.sh fps --players 16 --seconds 30 --impaired --isolate --snapshot-hz 20 --buffer-ticks 2`, then vary the rate and add `--secure --gateways 1` or `--secure --gateways 4`.

Each client measures the time from local input to confirmation of its sequence. A confirmed sequence can include an input the authority retired without simulating it. The impaired column is the 95th percentile of the player on the lossy link. The regular column is the median of the other 15 clients’ individual 95th percentiles. Outbound kB/s per player is the server’s total game traffic divided by 16 players and 30 seconds. This includes game headers and control traffic and excludes QUIC, UDP and IP framing. Gateway CPU seconds sum all gateway processes, excluding the client tunnels. All six replays matched.

| Snapshots/s | Path | Regular p95 | Impaired p95 | kB/s per player | Gateway CPU | Clock skips |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 20 | Private UDP | 66.74 ms | 152.94 ms | 5.3 | — | 0 |
| 20 | 1 QUIC gateway | 84.64 ms | 167.65 ms | 5.3 | 14.13 s | 1 |
| 20 | 4 QUIC gateways | 81.60 ms | 154.80 ms | 5.3 | 20.32 s | 0 |
| 60 | Private UDP | 42.44 ms | 96.69 ms | 13.2 | — | 4 |
| 60 | 1 QUIC gateway | 53.09 ms | 103.67 ms | 13.4 | 15.36 s | 5 |
| 60 | 4 QUIC gateways | 48.61 ms | 100.57 ms | 13.4 | 28.34 s | 1 |

Increasing the snapshot rate reduces the time until the next broadcast and costs more bandwidth. Each gateway has an event loop and consumes CPU. Additional workers can help when one worker is saturated. On a constrained host, more processes can also compete with the simulation. These runs differ in scheduler noise, retries and match history. Repeat before choosing a configuration.

### Tuning the FPS input queue

A later comparison used the same encrypted 16-player workload with 60 snapshots/s and four gateways. It varied only the [target number of queued inputs](fps.md#keep-input-latency-from-building-up). Each setting ran twice for 30 seconds, first in the order 7, 1, 0, 2 and then in reverse. The two numbers in each cell are the results from the first and second runs. Every replay matched.

```sh
./games.sh fps --players 16 --snapshot-hz 60 --buffer-ticks 2 --seconds 30 --secure --gateways 4 --impaired --isolate
```

| Target | Regular p50 (ms) | Regular p95 (ms) | Impaired p95 (ms) | Moves retired | Corrections per 100 snapshots | Clock skips |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 15.3 / 14.4 | 54.9 / 97.7 | 106.0 / 135.6 | 2121 / 2149 | 15.7 / 16.7 | 3 / 11 |
| 1 | 27.8 / 29.1 | 34.6 / 41.4 | 88.5 / 97.3 | 90 / 292 | 4.5 / 7.7 | 1 / 5 |
| 2 | 41.7 / 42.7 | 57.0 / 50.2 | 109.2 / 101.4 | 261 / 63 | 8.8 / 7.3 | 3 / 1 |
| 7 | 42.2 / 61.6 | 68.2 / 91.2 | 136.0 / 133.6 | 0 / 0 | 8.0 / 9.8 | 0 / 2 |

Regular p50 and p95 are medians of the 15 regular clients' own percentiles. The server retires buffered moves to limit latency. Corrections count how often a client's position changed after reconciliation, summed across players. This measure does not distinguish a small adjustment from a large one.

A target of one gave regular p95 feedback of **34.6 and 41.4 ms**. Both were lower than the two-tick trials. With no backlog, median feedback was fastest but corrections were much more frequent. The worst run also had 11 clock skips, so scheduling noise may have affected its tail latency. Try one tick for a low-latency room and measure corrections under the loss patterns you expect.

With a target of seven, normal bursts can leave the authority several moves behind. A target of zero prioritizes recent direction changes and gives redundant packets less time to arrive. The default of two leaves time for two extra copies while retiring some old movement. Check the effect on your game's input patterns and connection quality.

### Full encrypted matches

Two further runs used the same VM and the same impairment and recovery settings. Both matches lasted **120 seconds**. FPS used the default two-tick input backlog target. The first client played through a relay with delay and loss. Each authenticated tunnel had a distinct credential. Both recordings replayed from the starting checkpoint on native x86-64 and on ARM64 under QEMU. The ARM64 executables matched all 2,400 RTS turns and 7,195 FPS steps, including the final checksums and FPS combat counts.

```sh
./games.sh rts --players 8 --units 8192 --seconds 120 --secure --gateways 2 --impaired --isolate
./games.sh fps --players 16 --snapshot-hz 60 --seconds 120 --secure --gateways 4 --impaired --isolate
```

| Game | Simulated turns | p99 step | Maximum step | Over budget | Clock skips | Server peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RTS | 2,400 | 20.16 ms | 119.09 ms | 6 | 0 | 19.9 MiB |
| FPS | 7,195 | 2.49 ms | 104.58 ms | 6 | 8 | 17.1 MiB |

The RTS match applied **9,540 orders** across 8,192 units and completed 16,677,055 cell moves. Of the valid submissions, 13 arrived after the requested deadline. The scheduler deferred 14 orders to preserve the submission sequence or recover a missed deadline. It rejected no orders. Every client matched the authoritative checksum at its last turn.

The FPS match accepted **113,196 input packets**, retired 149 excess moves and resolved 14,274 shots, 11,389 hits and 3,731 eliminations. Snapshot payloads, including delta headers, used 21.49 MB against 76.41 MB of full state, saving 71.9%. Regular p95 feedback as defined above was 50.54 ms. The impaired client measured 101.72 ms. In 11 cases a requested rewind had no matching authoritative frame, so the server suppressed that fire input and kept the movement.

A 120-second local trial of this queue with the earlier aioquic transport had a regular p95 of 55.81 ms, an impaired p95 of 106.53 ms and 11 skipped clock ticks. Under heavier CPU contention, the earlier transport also exceeded one second at regular p95 and timed out during client shutdown in a separate run. This led to the native qh3 transport and a client shutdown deadline. The shared VM produced different scheduling delays between runs. Treat the transport trials as individual observations.

[Measurement data](gameplay.json) includes server counters, replay sizes, gateway CPU and relay losses. Clock skips cover the entire server lifetime including tunnel setup. Maximum step time and deadline misses matter even when the p99 fits. These are local observations with scripted players on a shared machine. Re-run with your own rules, maps, hardware, player distribution and network before sizing a competitive service.

### Adding latency to every seat

In each of these 30-second trials, every player used a [separate simulated link](#simulate-a-link). The FPS room added 80 ms of round-trip delay, ±5 ms per leg and 2% data and ACK loss. The RTS room added 120 ms of round-trip delay, ±10 ms per leg and 1% loss. The relay ran between each player and their local tunnel. QUIC itself ran over loopback. Both rooms exercised a reconnect, a state repair and a complete replay.

```sh
./games.sh fps --players 16 --seconds 30 --isolate --secure --gateways 4 --snapshot-hz 60 \
  --link-players 16 --rtt-ms 80 --jitter-ms 5 --loss-percent 2
./games.sh rts --players 8 --seconds 30 --isolate --secure --gateways 2 --units 8192 \
  --link-players 8 --rtt-ms 120 --jitter-ms 10 --loss-percent 1
```

| Game | Dropped / eligible packets | p99 step | Maximum step | Over budget | Clock skips |
| --- | ---: | ---: | ---: | ---: | ---: |
| FPS | 1,160 / 56,960 | 2.85 ms | 10.97 ms | 0 | 3 |
| RTS | 156 / 16,013 | 31.10 ms | 51.10 ms | 1 | 0 |

FPS player p95 confirmation times ranged from 151.7 to 168.0 ms, with a median of **159.4 ms**. In RTS the simulation applied **2,257 orders**, between 266 and 290 per seat. The server recorded 119 late, 142 deferred and 11 rejected orders. These counters can overlap.

Reliable delivery cannot guarantee that an order is still useful when it arrives. The [RTS example](rts.md#how-orders-reach-the-simulation) rejects goal changes that cannot fit within eight turns of the requested turn. For a game with timed abilities, track accepted and rejected commands separately and show the result to the player. Keep exact deadlines for actions whose meaning depends on a specific turn.
