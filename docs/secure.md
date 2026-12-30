# Encrypted game traffic

Run a client tunnel on each player's machine and one gateway beside a Goose server. Both use [qh3](https://github.com/jawah/qh3) for QUIC DATAGRAM and TLS 1.3. Its Python wheel includes a native Rust transport. Existing Goose games keep their wire format, build tools and sockets.

```text
Goose client  ── local UDP ──>  client tunnel
                                     ⇅  authenticated QUIC over UDP
Goose server  <── local UDP ──  gateway
```

**Only the path between the tunnel and gateway is encrypted.** The two loopback legs carry plaintext, including game tickets. Isolate each pair in a trusted host or network namespace. A local process that can reach the game port can bypass the gateway. Expose only the gateway's UDP port to the network.

## Try it locally

Use Linux with CPython 3.11 or newer, `venv` and pip. The tunnel client opens a dual-stack IPv6 socket even for IPv4 destinations. Leave IPv6 socket support enabled on client machines. From the repository root, build the existing Goose example, install the optional adapter in `build/secure-venv` and generate a temporary local identity.

```sh
./build.sh
./secure/setup.sh
./secure/run.sh init --dir build/keys --clients 2
```

Run each of the following commands in its own terminal, in order.

```sh
# 1. Goose server listening on 127.0.0.1
./build/arena -- 7777

# 2. Gateway listening on 127.0.0.1 by default
./secure/run.sh gateway --port 7443 --game-port 7777 \
    --cert build/keys/server.pem --key build/keys/server.key \
    --clients build/keys/clients

# 3. Client tunnel listening on 127.0.0.1 after it authenticates
./secure/run.sh client --host 127.0.0.1 --port 7443 --local-port 7778 \
    --ca build/keys/ca.pem --token build/keys/clients/1.token

# 4. A game client connects to the client tunnel
./play.sh 7778
```

For a noninteractive match use `./build/client -- 7778 bot 10` in terminal 4. For a second player on the same host, start another client tunnel with `2.token` and `--local-port 7779`, then join port 7779. Use Ctrl+C to stop the processes. Shut down the game server first if players should receive its best-effort shutdown notice.

Each adapter prints `ready PORT` after binding. Use `--port 0` on the gateway or `--local-port 0` on the client to let the OS choose the port. The client prints readiness only after certificate verification and authenticated admission. The gateway can bind before the game starts, so check the game process separately.

`init` requires a new directory and creates a seven-day certificate valid for localhost, 127.0.0.1 and ::1. It discards the CA private key. Use fresh demo material when it expires. Keep key directories out of commits, build artifacts, container build contexts and logs.

## Deploy to a trusted server

1. Bind your Goose game to IPv4 loopback. Run the gateway in the same network namespace, under an unprivileged account. Use `--listen` with the server's literal IP, a PEM certificate chain for its DNS name in `--cert`, and the corresponding unencrypted private key in `--key`. Allow inbound UDP to the chosen gateway port in your firewall. The example's loopback certificate is only for local testing.
2. Generate one credential for each player or device in a private directory on the gateway machine. For example, run `./secure/run.sh issue --file /srv/goose/clients/alice.token`. The directory must exist. `issue` creates a new file exclusively. It contains 32 random binary bytes. Private keys and tokens must be owner-only regular files, typically mode 0600. Protect their parent directories as well.
3. Deliver only that player's token and any required private CA certificate through a protected channel. Keep the TLS private key on the server. Use `--host game.example.org` on the client. The certificate must match the host. To connect to a specific IP and verify a known DNS identity, also set `--server-name game.example.org`. By default the client trusts certifi's public roots. `--ca` replaces them with a supplied PEM bundle. Verification failures stop the connection.
4. Point `--clients` at the directory of unique `*.token` files. Each is a reusable bearer credential with one active connection allowed. The gateway loads the set at startup and on SIGHUP. Rotate compromised credentials immediately.

The gateway grants access to one configured game port. The game receives a distinct, stable loopback UDP source port per admitted connection. It does not receive the remote IP or the gateway credential. Check player identity and match rights separately using [game tickets](api.md#admit-authorized-players). The sample arena's demo ticket grants access to anyone admitted by the gateway.

## Rotate or revoke credentials

Stage a replacement outside the live directory on the same filesystem. Deliver it securely, then rename it atomically over the old file. For example, with `gateway_pid` set to the running gateway process ID, use the following commands.

```sh
mkdir -p -m 700 /srv/goose/next
./secure/run.sh issue --file /srv/goose/next/alice.token
# Deliver the new token to Alice through a protected channel.
mv -T /srv/goose/next/alice.token /srv/goose/clients/alice.token
kill -HUP "$gateway_pid"
```

For revocation, remove the old token and send SIGHUP. Finish all file changes before signaling. Wait for a `clients=N revoked=M` line on gateway stderr before changing more files. It reports the new credential count and how many live connections were closed. Other players keep their sockets and the game keeps running. Revoking a tunnel closes its path to the server. An existing game slot may remain until the game timeout.

**A failed reload preserves all previous grants.** If the gateway logs `reload rejected`, correct unreadable files, duplicate credentials, bad permissions or invalid lengths and signal it again. A readable directory with no token files intentionally revokes everyone on reload. Starting a new gateway requires at least one credential. Restart the gateway to change its TLS certificate or private key.

## Protocol and lifecycle

Both peers negotiate ALPN `goose-datagram-v1`. The gateway requires QUIC Retry address validation. After a full certificate-verified handshake, the client sends the 32 credential bytes on bidirectional stream 0 with FIN. The gateway answers with byte `0x01` and FIN on that stream after admission. Other streams, malformed credentials and early game data close the connection. There is no 0-RTT or session resumption.

Each nonempty game packet travels in one QUIC DATAGRAM. Delivery and ordering remain best effort. Goose keeps its own sequence numbers and retries for reliable actions. Control-stream setup adds startup latency. Measure gameplay over the actual tunnel and network before sizing a deployment.

On Linux the adapter uses qh3’s batched UDP transport. A burst of already queued Goose UPDATEs on one local socket can share a QUIC transmit call. Each remains a separate DATAGRAM frame. The adapter submits at most four together, reserves transport credit per frame and flushes before a control message. It adds no batching delay. `batched` counts transmit calls saved and `dropped` counts frames discarded at the adapter.

A client tunnel serves one local UDP peer at a time. It checks a Goose challenge against the current HELLO nonce, a WELCOME or REFUSE against the current JOIN token, and subsequent packets against the admitted player handle and token. It discards delayed replies from previous sessions, including when a relay keeps the same local port. A matching Goose v1 BYE in either direction frees the local peer slot immediately. If the game process vanished, a fresh HELLO from a different port can take over after two seconds without local input. A previous game session can still occupy a server slot until its game timeout. Keep retrying the handshake or use your game's authorized reconnect logic.

SIGINT and SIGTERM close the private sockets and QUIC connections. The client allows one second for final transport cleanup after requesting closure. The adapters print counters to stderr on shutdown. If the connection drops, restart the client tunnel and rejoin the game. An unclean disconnect can leave a credential busy until the QUIC idle timeout. A supervisor should use backoff and wait for `ready PORT` before restarting the game client.

## Operating limits

| Resource | Current limit |
| --- | --- |
| Credentials | 1–256 distinct tokens, one active connection per token |
| New QUIC Initial packets | 256/s globally, burst of 64, up to 32 pending connections |
| Timeouts | 8 seconds for setup, 60 seconds of QUIC inactivity |
| Game traffic | 512 packets/s per direction per connection, burst of 128 |
| Payload | 1–1,200 bytes including the game header. Larger packets are dropped whole |
| Outstanding game data | At most 128 game datagrams per direction without confirmation of transport progress, including in-flight data |
| Early backpressure | Pause submissions on insufficient congestion credit, eight unresolved transmit stalls or a full adapter write buffer. The gateway shares its UDP write buffer across players |

The adapter needs **1,242 bytes of UDP payload** for a full game packet with QUIC framing. It checks negotiated limits and uses a fixed packet size ceiling. Active path MTU discovery is disabled. A successful handshake cannot guarantee delivery of full-size packets on every path. Account for IP, UDP and additional tunnel headers in the path MTU. Test full-size packets on the deployment network.

The sender immediately tries to transmit each admitted datagram. It adds a QUIC PING after every four submissions and when a flush appears to stall. Acknowledgment of a marker releases credit for preceding frames in the same send queue. Only the game's own acknowledgment establishes reliable delivery. The stall counter uses aggregate path bytes as an estimate. After exhausting credit, the adapter drops game traffic and allows up to eight further markers at most once per second while submissions continue. If credit still fails to return it closes the connection.

These caps bound application work per connection. They do not establish player capacity or replace upstream traffic filtering. Monitor CPU, socket drops, latency and the final `limited`, `denied` and `dropped` counters. The [core benchmark](performance.md) measures the direct game path. Run separate load tests with the gateway and your expected packet sizes.

## Distribute gateway work

Each gateway runs one asyncio event loop. The benchmark defaults to one gateway per 32 encrypted clients. Supply `--gateways` for an explicit count. When gateway CPU time or input confirmation delays increase, measure a match with several processes alongside the same game. For example, `./games.sh fps --secure --gateways 4 --players 16 --snapshot-hz 60 --isolate --seconds 30` runs four gateways on distinct local ports, each serving four players. Compare it with the same command using `--gateways 1`.

In a deployment, give each process a different external UDP port or address and a **disjoint credential directory**. Give each player the endpoint that accepts their token. Use the same private game address. Admission limits and duplicate-connection checks are local to each process. Pointing all workers at one token directory would permit a client to connect on every worker. Rotate credentials separately for each directory and signal the correct worker.

For local load tests above 16 players the runner groups up to eight client tunnels for the same gateway on each client event loop. Each player still has its own credential, authenticated QUIC connection and loopback UDP socket. The `clients` subcommand accepts one `--token` per connection and prints the bound ports in token order only after all are admitted. Use the regular `client` subcommand for a single player.

With `--isolate`, the simulator reserves one logical CPU for the game server. Above 16 players, if there are enough CPUs for each gateway plus two more for clients, it assigns a distinct CPU to each gateway. All client tunnel groups share the remaining CPUs. The native players can use any CPU except the game's. The JSON report gives each gateway's CPU in `resources.gateway_cpus` and the shared set in `resources.tunnel_cpus`. Empty lists mean the OS scheduled those processes across the available set.

Simulating both ends of 64 encrypted connections can saturate a shared benchmark machine. Inspect the worst player's feedback as well as the median. Run clients on separate hosts before estimating public capacity.

## Verify the adapter

```sh
./secure/test.sh
./secure/games.sh
```

Both scripts install dependencies and build missing Goose executables. The first runs loopback tests for full-size traffic in both directions, credential and certificate rejection, live rotation, isolated players, queue limits, socket reuse and shutdown. The second runs the RTS and FPS examples through separate gateways. Each match has two encrypted clients for five seconds, one of which triggers recovery and reconnects to its original seat. Pass `rts` or `fps` to `games.sh` to test one game. Tests create temporary credentials and remove them on completion.

For a longer encrypted match, try `./games.sh fps --players 8 --seconds 30 --secure --impaired` or `./games.sh rts --players 4 --units 4096 --secure`. Each player has its own tunnel and ephemeral credential. The [gameplay runner](performance.md#gameplay-workloads) verifies the complete saved replay too.

Set `BUILD_DIR` consistently across scripts to change the build location. Set `PYTHON` for `setup.sh` to choose an interpreter. The installer uses only wheels and checks pinned package hashes in [requirements.txt](../secure/requirements.txt). After upgrading an existing deployment, run `./secure/setup.sh` on both ends. The match runner and test scripts refresh their environment automatically when the lock changes.

For dependency updates, regenerate the lock from [requirements.in](../secure/requirements.in) using the command in the lock header, create a fresh environment and run the complete suite. [The adapter](../secure/relay.py) depends on qh3 2.1.2 internals for the protocol table, connection lifecycle, negotiated parameters, active path counters, congestion credit and optimized UDP sockets. Check that the library still enqueues DATAGRAM and PING frames in order before changing versions.
