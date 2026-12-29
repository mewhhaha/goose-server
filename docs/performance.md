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
