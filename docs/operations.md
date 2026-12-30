# Deployment and security

## Choose a network boundary

Keep the raw UDP listener on loopback or a protected interface. **Traffic is plaintext.** A challenge checks return reachability. Matching the sender's IP, port, player handle, and random token helps exclude unrelated datagrams. Anyone who can observe or modify the path can see those values. The raw game socket provides neither confidentiality nor cryptographic integrity. The optional [encrypted transport](secure.md) protects the network leg using TLS 1.3 and QUIC DATAGRAM. Keep both local UDP legs isolated.

For remote games, choose a path with authenticated encryption and an explicit admission policy.

- For managed players, use an existing authenticated private network such as WireGuard. Bind the arena to its tunnel IP. Restrict the game port to that interface and approved sources in your firewall.
- For remote players, use the included [QUIC gateway](secure.md) or terminate another secure datagram transport at a trusted edge. Keep the Goose socket private. Preserve datagram boundaries and map each connection to a distinct, stable UDP source address and port for the life of the match. A gateway multiplexing everyone through one UDP socket will fail admission.
- For any untrusted player population, enforce identity and match authorization in the game or gateway. Use short-lived, single-use tickets bound to a player and match. The [optional ticket book](api.md#admit-authorized-players) issues one-time, in-memory grants. Distribute them over a protected channel and verify them before `accept()`. Avoid long-lived credentials and personal information in game traffic or logs. All example games use a shared version string and admit anyone with reachability and a matching client.

Answer a `Request` synchronously. If a database lookup would block the simulation, validate the ticket at the gateway or arrange for a bounded, already validated admission record to be available locally. Never accept position, score, elapsed time, client tick, or cooldown claims as authoritative. Cap rewind even for a player who deliberately delays probe replies.

A bare port always means loopback. `udp::parse(text)` returns an address and success flag. It accepts a decimal port, dotted IPv4 with port, or bracketed hexadecimal IPv6 with port and optional numeric scope. It performs no DNS lookup. For example, on a private network where the server owns 10.8.0.1, the server runs `./build/arena -- 10.8.0.1:7777` and players run `./play.sh 10.8.0.1:7777`. For IPv6 loopback use `'[::1]:7777'` on both sides. A bind address of `0.0.0.0` or `[::]` exposes the service on every interface of the selected families.

## Build and ship

[build.sh](../build.sh) downloads [goose-to-wasm v2026.6-35](https://github.com/mewhhaha/goose-to-wasm/releases/tag/v2026.6-35) and [wtime-aot v0.18.59](https://github.com/mewhhaha/wtime/releases/tag/v0.18.59). SHA-256 digests are pinned in the script and checked before extraction. The cache is in `build/tools/`. Keep the build directory writable only by trusted users. Remove a damaged tool directory to fetch it again. The release tools require a glibc-based Linux x86-64 build machine.

```sh
./build.sh examples/arena.goose
# Your own application, using local tools and a separate output directory
GOOSEW=/opt/goose/bin/goosew WTIME_AOT_BIN=/opt/wtime/wtime-aot \
    BUILD_DIR="$PWD/out" ./build.sh ../my-game/main.goose
# ARM64 cross-build and a test run under qemu-aarch64
BACKEND=aarch64 BUILD_DIR="$PWD/build/arm64" ./test.sh
```

- The release profile uses `-O2` and index checks. `OPT=-O0` requests a debug build with extra checks. `OPT=-O1` is also supported.
- The script stages source links in a temporary directory because goosew resolves imports beside the entrypoint. Imports of `server`, `server.*`, and `linux` are reserved for the library and host. The game entrypoint itself can be called `server.goose`. Keep modules and files referenced with `embed_file` beside the entrypoint or in its subdirectories. Hidden entries at the project root and paths above it are outside the staged project. A custom compiler should retain its adjacent standard library and host directory. Set `GOOSE_HOST` to a matching `host/linux` directory if needed.
- The application and Linux host are separate direct Wasm64 modules. [stop.goose](../host/stop.goose) adds an opt-in signalfd watcher. `wtime-aot --host` links the modules with guard pages. The default CPU target is x86-64-v2. Use `BACKEND=aarch64` for ARM64 and `RUNNER` to select your emulator for tests.
- [CI](../.github/workflows/ci.yml) runs ARM64 under a pinned static QEMU 10.0.13. The replay tests require `openat2` for restricted file access. Ubuntu 24.04's QEMU 8.2.2 reports unknown syscall 437 when creating a recording. Use the tested emulator or a compatible native Linux host.
- To update the emulator, verify the Debian archive signature on `InRelease`, check the amd64 package index against it, then use the `qemu-user` package path and SHA-256 from that index. Set the snapshot fallback to a date that carries the same package.
- Run the resulting Linux executable. It is statically linked and needs no installed Wasm runtime. Its host can make real system calls. Use trusted code and a dedicated unprivileged user. The intermediate `.wasm` relies on Linux host imports. Separate application arguments from wtime options with `--` and leave the monotonic clock enabled.
- Retain applicable dependency notices when distributing builds. The compiler archive includes `LICENSE` and `native/runtime/LICENSE`. The wtime archive includes `LICENSE-MIT` and `LICENSE-APACHE`.

## Process lifecycle

A small match can own one server per process and port. The game loop is single-threaded. Scale independent matches across processes or machines and keep routing sticky. State, retransmission windows, and player handles live in process memory. Arrange persistence and reconnect behavior in your game if needed.

The example prints `ready PORT` after a successful bind. Set `watch_signals: true` on at most one server in a process. It receives `Stopped` on SIGINT or SIGTERM, even when input is busy. Always close the server to release the watcher and restore the previous signal mask. The arena sends one best-effort shutdown notice per player and prints a final counter summary. For match-aware upgrades, stop assigning new players first, call `begin_drain()`, wait for the round to end or for your own deadline, then close.

Two optional packaging examples are included.

- [goose-arena.service](../deploy/goose-arena.service) runs `/opt/goose-server/arena -- 7777` as a dynamic user with a read-only system and a 128 MiB memory limit. Install the executable with mode 0755 and the service with mode 0644. Adjust its memory limit to your game and test the complete service on the target distribution.
- [Dockerfile](../deploy/Dockerfile) packages the default build as a non-root scratch image. It uses the build output as its context. With the default command the arena is visible only inside its network namespace. A trusted gateway can share that namespace. Keep the public port closed.

```sh
./build.sh
docker build -f deploy/Dockerfile -t goose-arena:local build
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges goose-arena:local
```

[match.Dockerfile](../deploy/match.Dockerfile) packages one headless match. Use `--build-arg GAME=rts` for the strategy server. The game listens on IPv4 loopback inside its container. In this example a gateway can join the same network namespace. Set up any public port mapping for the **encrypted gateway's UDP port only**. Never add keys, tokens or a virtual environment to a game image.

```sh
./build.sh examples/fps.goose examples/rts.goose
docker build -f deploy/match.Dockerfile --build-arg GAME=fps -t goose-fps:local build
docker run --rm --name range --read-only --cap-drop=ALL --security-opt=no-new-privileges goose-fps:local
# In another terminal, run one bot inside the same namespace.
docker exec range /match -- join 7777 5
```

## Operating limits

| Resource | Behavior |
| --- | --- |
| Memory | The server initializes the configured player slots once. Each peer has two 16 × 512-byte reliable windows plus metadata. The host uses sparse virtual memory. Budget resident memory separately from virtual address space. |
| Admission | A pool of 256 challenges expires after 3 seconds. A global token bucket allows a burst of `max(16, 2 × rate)`. An attempted connection normally costs two packets. Exhaustion drops excess traffic. |
| Input | A poll reads at most 64 datagrams. UPDATE and MESSAGE share a per-peer token bucket. The burst is `max(16, rate / 4) + 4`, with four credits reserved for reliable actions. Matching ACKs and probe replies remain usable at the limit. Incoming PING has a separate 32/s budget and burst of eight. |
| Output | Each peer has a byte bucket with a burst of `max(2400, rate / 8)`. It includes the 32-byte game header and excludes UDP, IP, tunnel, and control overhead. Under pressure, new snapshots are discarded before queued reliable work. |
| Clock | Socket polling uses microsecond deadlines. Server maintenance runs roughly every 10 ms while the application keeps polling. The default scheduler caps catch-up after a stall. The FPS server enables `preserve_ticks` and runs overdue steps in order. Watch backlog and completion time when sizing a room. |
| Socket | The server asks for 1 MiB receive and send buffers. Linux can clamp these to local maxima. Check OS receive drops as well as application counters. |

The [FPS batch API](api.md#choose-a-delivery-mode) uses nonblocking Linux `sendmmsg` on x86-64 and ARM64. Include it in a custom syscall allowlist. If the syscall returns an error, the server falls back to individual sends. A sandbox that terminates the process on a denied call must explicitly allow this syscall.

These bounds help a healthy process handle bursts. Use upstream filtering and per-source controls for volumetric traffic. The library has fixed bandwidth limits and no automatic path congestion controller. Adapt application send rates to measured conditions. Account for tunnel overhead when choosing a payload size.

## Monitor a live match

Sample `game.stats()` and `game.timer` periodically. Use deltas for cumulative counters.

- Compare `packets_in`, `packets_out`, `bytes_in`, and `bytes_out` with expected traffic at the active player count.
- Investigate `malformed`, `ignored`, `limited`, and `refused`. A stale update is ignored, so some ignored traffic is normal on a reordered path.
- Track `dropped_updates`, `receive_errors`, `send_errors`, `retries`, `timeouts`, and per-player `pending`. Linux can report an earlier UDP delivery failure during a receive. The library counts transient delivery errors and keeps servicing the match. An invalid descriptor still raises an `Error` event. Lower snapshot volume if reliable actions are backing up.
- Compare `late_us`, `max_late_us`, and changes in `skipped` against your step budget. One 60 Hz step is 16.67 ms. Monitor slow handlers, CPU contention, and socket queueing separately.
- For a clock with `preserve_ticks`, sample `game.timer.behind` at each tick. A brief spike followed by zero means the game caught up. A rising backlog means players are waiting longer, even while `skipped` stays at zero. Track the number of late completions and the slowest players' input confirmation times. Stop assigning new rooms to a host that cannot keep up. For the [64-player workload](performance.md#64-player-fps), set a deadline target with `--max-late-percent` and test the gateway separately with remote clients.

Before launch, test with representative gameplay, real client networks, your gateway, and expected concurrent matches. Run a drain and restart drill. The bundled tests exercise local networking and controlled impairments. They cannot establish Internet latency or production capacity for a particular game.


## Deploy a match

- Keep long-lived identity and permissions in your application. Bind a logical seat only after validating the account, match and entitlement. Rotate resume credentials, reserve disconnected seats for a bounded grace period, and handle key loss through a fresh independently authenticated grant.
- Isolate matches when a long step in one room would stall other rooms. Test the actual rules, map, client population and gateway under load. Monitor late steps, skips, egress limits, missing input, checkpoint rebases and confirmation latency. The [gameplay runner](performance.md#gameplay-workloads) can pin the server and clients to disjoint CPU sets.
- The example recording mode is opt-in. Use a private, per-match directory and unique paths. Bound file access and report partial recordings. Plan a durable checkpoint and log pipeline outside the game loop if recovery after a process crash is required. See [recording limits](replication.md#record-and-replay).
- Terminate admission before maintenance. Drain or end live matches and allow the server time to write out the replay. A running process holds its own session keys, history and world. Restarting an example starts a new match.
