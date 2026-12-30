// Fixed-tick authoritative UDP server. One owner drives the socket and calls
// next() or poll(). Event payloads borrow the receive buffer until the next
// such call. Sending a reply does not overwrite that buffer.
namespace server;

import std;
import os;
import server.udp;
import server.timing;
import server.wire;
import server.channel;
import server.ordered;
import server.history;

const MAX_PLAYERS: i64 = 256;
const MAX_PENDING: i64 = 256;
const CHALLENGE_US: i64 = 3000000;
const SERVICE_US: i64 = 10000;
const RECEIVE_BATCH: i64 = 64;

struct Config {
    max_players: i64 = 64,
    tick_hz: i64 = 60,
    max_catch_up: i64 = 4,
    handshakes_per_second: i64 = 128,
    policy: channel::Policy = channel::Policy {},
    watch_signals: bool = false,
    // Surface verified requests even at capacity so a game can explicitly
    // replace an interrupted connection after checking a resume ticket.
    allow_replacement: bool = false,
    // Keep every fixed step after a stall. This overrides max_catch_up.
    // Each poll still returns at most one tick and yields to socket I/O.
    preserve_ticks: bool = false,
}

enum Event {
    Idle,
    Request { from: udp::Address, ticket: const u8[:] },
    Update { player: u32, sequence: u32, tick: u32, data: const u8[:] },
    Message { player: u32, data: const u8[:] },
    Tick { number: i64 },
    Left { player: u32, reason: u32 },
    Stopped,
    Error { code: i64 },
}

struct Challenge {
    address: udp::Address = udp::Address {},
    header: wire::Header = wire::Header {},
    expires_us: i64 = 0,
    sent_us: i64 = 0,
}

root struct Server {
    config: Config = Config {},
    io: channel::Transport = channel::Transport {},
    timer: timing::Ticker = timing::Ticker {},
    count: i64 = 0,
    running: bool = false,
    accepting: bool = false,
    handshake: channel::Budget = channel::Budget {},
    challenges: Challenge[MAX_PENDING] = [Challenge {}; MAX_PENDING],
    request: i64 = -1,
    generations: u32[MAX_PLAYERS] = [0; MAX_PLAYERS],
    nonces: u32[2][MAX_PLAYERS] = [[0; 2]; MAX_PLAYERS],
    service_us: i64 = 0,
    cursor: i64 = 0,
    drain: u32 = 0,
    after_tick: bool = false,
    catch_up_reads: i64 = 0,
    peers: channel::Peer[>..] = [],
}

fn now_us() -> i64 {
    clock_ns() / 1000
}

fn listen(s: Server&, address: udp::Address, config: Config = Config {}) -> i64 {
    if s.running || s.io.socket.fd >= 0 { return -16; }
    if config.max_players < 1 || config.max_players > MAX_PLAYERS { return -22; }
    if config.tick_hz < 1 || config.tick_hz > 1000 { return -22; }
    if config.max_catch_up < 1 || config.max_catch_up > 64 { return -22; }
    if config.handshakes_per_second < 1 || config.handshakes_per_second > 100000 { return -22; }
    if !channel::valid(config.policy) { return -22; }
    // Fail at startup instead of silently missing deadlines or every join.
    var entropy: u8[1] = [0];
    if clock_ns() <= 0 || !random_bytes(entropy[..]) { return -5; }
    let status = udp::open(s.io.socket, address);
    if status < 0 { return status; }
    udp::reserve_buffers(s.io.socket);
    if config.watch_signals {
        let rc = udp::watch_stop(s.io.socket);
        if rc < 0 {
            udp::close(s.io.socket);
            return rc;
        }
    }
    s.config = config;
    s.io.stats = channel::Stats {};
    s.handshake = channel::Budget {};
    s.challenges = [Challenge {}; MAX_PENDING];
    s.request = -1;
    s.count = 0;
    s.drain = 0;
    s.after_tick = false;
    s.catch_up_reads = 0;
    s.cursor = 0;
    s.peers.clear();
    for _i in config.max_players { s.peers.push(channel::Peer {}); }
    let now = now_us();
    s.timer = timing::ticker(config.tick_hz, config.max_catch_up, now, config.preserve_ticks);
    s.service_us = now + SERVICE_US;
    s.running = true;
    s.accepting = true;
    return 0;
}

// A bare port binds only IPv4 loopback. Pass an explicit address to expose it.
fn listen(s: Server&, port: u16 = 7777, config: Config = Config {}) -> i64 {
    return listen(s, udp::loopback(port), config);
}

fn port(s: const Server&) -> u16 {
    udp::local_port(s.io.socket)
}

fn stats(s: const Server&) -> channel::Stats {
    s.io.stats
}

// Handles contain a generation. Use the slot for your arrays and the full
// player handle for delayed actions so a new occupant can't receive them.
fn slot(player: u32) -> i64 {
    player & 255
}

fn player_at(s: const Server&, i: i64) -> u32 {
    if i < 0 || i >= s.peers.len { return 0; }
    return s.peers[i].player;
}

fn active(s: const Server&, player: u32) -> bool {
    return player != 0 && player_at(s, slot(player)) == player;
}

fn quality(s: const Server&, player: u32) -> channel::Quality, bool {
    if !active(s, player) {
        return default<channel::Quality>(), false;
    }
    return channel::quality(s.peers[slot(player)]), true;
}

// Consult the server's own history. Choose the render delay on the server
// and cap the total rewind regardless of what the remote player reports.
fn rewind_tick(s: const Server&, player: u32, max_ticks: i64, interpolation_us: i64 = 0) -> i64 {
    if !active(s, player) { return -1; }
    let latency .= s.peers[slot(player)].latency;
    let age = timing::rewind_ticks(latency, s.timer.hz, interpolation_us, max_ticks);
    return max(0, s.timer.tick - age);
}

// Estimate the remote objects the player saw when firing. Account for the
// trip out to the player and the action's trip back. A client rendering its
// latest snapshot uses no extra buffer. Supply snapshot_hz for render_tick.
fn view_tick(s: const Server&, player: u32, max_ticks: i64, snapshot_hz: i64 = 0) -> i64 {
    if !active(s, player) { return -1; }
    let net .= s.peers[slot(player)].latency;
    let delay = if snapshot_hz > 0 {
        timing::interpolation_us(net, snapshot_hz)
    } else { 0 };
    return rewind_tick(s, player, max_ticks, net.rtt_us / 2 + delay);
}

fn snapshot_due(s: const Server&, hz: i64) -> bool {
    timing::at_rate(s.timer, hz)
}

fn update(s: Server&, player: u32, data: const u8[:]) -> bool {
    if !active(s, player) { return false; }
    return channel::update(
        s.io,
        s.peers[slot(player)],
        s.config.policy,
        now_us(),
        s.timer.tick as! u32,
        data
    );
}

// The caller owns each payload through the end of snapshots(). The
// sent flag reports local submission, never delivery or acknowledgement.
struct Snapshot {
    player: u32 = 0,
    data: const u8[:],
    sent: bool = false,
}

const SEND_BATCH: i64 = 64;
const SEND_ROW: i64 = 32 + wire::MTU;

// Submit independent packets in bounded batches without queuing a tick.
// Recheck the full generation for each handle at the time of send.
fn snapshots(s: Server&, frames: Snapshot[:]) -> i64 {
    const assert SEND_ROW == 1232 && SEND_BATCH == 64, "match host sendmmsg layout";
    var raw: u8[28] = [0; 28];
    var rows: u8[SEND_ROW * SEND_BATCH] = [0; SEND_ROW * SEND_BATCH];
    var indices: i64[SEND_BATCH] = [0; SEND_BATCH];
    let now = now_us();
    var sent: i64 = 0;
    var start: i64 = 0;
    while start < frames.len {
        var count: i64 = 0;
        let end = min(start + SEND_BATCH, frames.len);
        for &frame, i in frames[start..end] {
            frame.sent = false;
            if !active(s, frame.player) { continue; }
            let p .= s.peers[slot(frame.player)];
            var h = wire::Header {};
            if !channel::begin_update(
                s.io,
                p,
                s.config.policy,
                now,
                s.timer.tick as! u32,
                frame.data.len,
                h
            ) { continue; }
            let row = rows[count * SEND_ROW..(count + 1) * SEND_ROW];
            let n = wire::encode(row[32..], h, frame.data);
            if n == 0 { continue; }
            let _ = udp::encode(p.address, s.io.socket.v4, raw);
            row[..28].copy_from(raw[..]);
            wire::put32(row, 28, n as u32);
            indices[count] = start + i;
            count++;
        }
        if count > 0 {
            // Linux reports only a successful prefix. On a partial write or
            // unavailable syscall, try each remaining datagram exactly once.
            let done = udp::server_send_batch(rows[..count * SEND_ROW], s.io.socket.fd);
            for i in count {
                let frame .= frames[indices[i]];
                let n = frame.data.len + wire::HEADER;
                if i >= done {
                    let p .= s.peers[slot(frame.player)];
                    let at = i * SEND_ROW + 32;
                    if udp::send(s.io.socket, p.address, rows[at..at + n]) != n {
                        s.io.stats.send_errors++;
                        continue;
                    }
                }
                s.io.stats.packets_out++;
                s.io.stats.bytes_out += n;
                frame.sent = true;
                sent++;
            }
        }
        start = end;
    }
    return sent;
}

// Send one current snapshot to everyone and return the number sent. No
// snapshot waits behind an older one in an application queue.
fn broadcast(s: Server&, data: const u8[:]) -> i64 {
    let now = now_us();
    var sent: i64 = 0;
    for &p in s.peers {
        if p.player != 0 &&
            channel::update(s.io, p, s.config.policy, now, s.timer.tick as! u32, data) {
            sent++;
        }
    }
    return sent;
}

fn reliable(s: Server&, player: u32, data: const u8[:]) -> bool {
    if !active(s, player) { return false; }
    return channel::reliable(s.io, s.peers[slot(player)], s.config.policy, now_us(), data);
}

fn remove(s: Server&, player: u32, reason: u32) {
    if !active(s, player) { return; }
    let p .= s.peers[slot(player)];
    if reason != 0 {
        let h = channel::packet(p, wire::BYE, reason);
        let _ = channel::write(s.io, p.address, h);
    }
    if s.drain == player { s.drain = 0; }
    p.player = 0;
    p.token = [0; 16];
    s.count--;
}

// A local kick is synchronous. Left events are for remote departures,
// timeouts and retry exhaustion.
fn kick(s: Server&, player: u32) -> bool {
    if !active(s, player) { return false; }
    remove(s, player, wire::KICKED);
    return true;
}

fn close(s: Server&) {
    for i in s.peers.len {
        let player = s.peers[i].player;
        if player != 0 {
            remove(s, player, wire::SHUTDOWN);
        }
    }
    udp::close(s.io.socket);
    s.running = false;
    s.accepting = false;
    s.request = -1;
}

fn welcome(s: Server&, i: i64) {
    let p .= s.peers[i];
    let h = channel::packet(p, wire::WELCOME, s.config.tick_hz as u32, s.timer.tick as! u32);
    let _ = channel::write(s.io, p.address, h);
}

fn refuse(s: Server&, reason: u32) {
    if s.request < 0 { return; }
    let pending .= s.challenges[s.request];
    let h = wire::Header { kind: wire::REFUSE, token: pending.header.token, sequence: reason, .. };
    let _ = channel::write(s.io, pending.address, h);
    pending.expires_us = 0;
    s.request = -1;
    s.io.stats.refused++;
}

fn reject(s: Server&) {
    refuse(s, wire::DENIED);
}

// Stop new admissions while continuing to service current players. The
// game owns the drain deadline and decides when to call close().
fn begin_drain(s: Server&) {
    s.accepting = false;
    reject(s);
}

// Only valid during Request. The game decides whether this ticket is valid.
// A player slot and its network queues are never assigned on HELLO alone.
fn accept(s: Server&, replace: u32 = 0) -> u32 {
    if s.request < 0 { return 0; }
    let pending .= s.challenges[s.request];
    let now = now_us();
    if now >= pending.expires_us {
        reject(s);
        return 0;
    }
    if replace != 0 && (!s.config.allow_replacement || !active(s, replace)) {
        reject(s);
        return 0;
    }
    if s.config.allow_replacement {
        // A tunnel may reuse its endpoint. An ordinary join can never
        // displace the current owner, even if a spare slot exists.
        for &peer in s.peers {
            if peer.player != 0 &&
                peer.player != replace &&
                udp::equal(peer.address, pending.address) {
                reject(s);
                return 0;
            }
        }
    }
    // No failure after this point can leave the old player evicted
    // without a free slot for the validated replacement.
    if replace != 0 {
        remove(s, replace, wire::KICKED);
    }
    for i in s.peers.len {
        if s.peers[i].player != 0 { continue; }
        s.generations[i] += 256;
        if s.generations[i] == 0 { s.generations[i] = 256; }
        let player = s.generations[i] | (i as u32);
        s.nonces[i] = [pending.header.sequence, pending.header.tick];
        s.peers[i] = channel::Peer {
            player: player,
            address: pending.address,
            token: pending.header.token,
            last_receive_us: now,
            next_ping_us: now,
            ..
        };
        s.count++;
        s.io.stats.accepted++;
        pending.expires_us = 0;
        s.request = -1;
        welcome(s, i);
        return player;
    }
    refuse(s, wire::FULL);
    return 0;
}

// A bounded set of short-lived challenges is separate from the player pool.
// Unverified addresses receive at most the size of their request. A repeated
// JOIN recovers a lost WELCOME without admitting the player a second time.
fn handshake(s: Server&, from: const udp::Address&, h: const wire::Header&, now: i64) -> bool {
    if h.kind != wire::HELLO && h.kind != wire::JOIN { return false; }
    let rate = s.config.handshakes_per_second;
    if !channel::take(s.handshake, now, 1, rate, max(16, 2 * rate)) {
        s.io.stats.limited++;
        return false;
    }
    if s.count > 0 {
        for i in s.peers.len {
            let p .= s.peers[i];
            if p.player == 0 || !udp::equal(p.address, from) { continue; }
            if s.nonces[i][0] != h.sequence || s.nonces[i][1] != h.tick {
                if s.config.allow_replacement { continue; }
                return false;
            }
            if h.kind == wire::JOIN && wire::same_token(h.token, p.token) {
                welcome(s, i);
            } else if h.kind == wire::HELLO {
                var response = h;
                response.kind = wire::CHALLENGE;
                response.token = p.token;
                let _ = channel::write(s.io, from, response);
            }
            return false;
        }
    }
    var free: i64 = -1;
    for i in s.challenges.len {
        let c .= s.challenges[i];
        if now >= c.expires_us {
            if free < 0 { free = i; }
            continue;
        }
        if !udp::equal(c.address, from) { continue; }
        if c.header.sequence != h.sequence || c.header.tick != h.tick { return false; }
        if h.kind == wire::HELLO {
            if now - c.sent_us >= 100000 {
                c.sent_us = now;
                let _ = channel::write(s.io, from, c.header);
            }
            return false;
        }
        if !wire::same_token(c.header.token, h.token) { return false; }
        s.request = i;
        if !s.accepting {
            reject(s);
            return false;
        }
        if s.count >= s.config.max_players && !s.config.allow_replacement {
            refuse(s, wire::FULL);
            return false;
        }
        return true;
    }
    if free < 0 || h.kind != wire::HELLO { return false; }
    var response = h;
    response.kind = wire::CHALLENGE;
    if !random_bytes(response.token[..]) || wire::empty_token(response.token) { return false; }
    s.challenges[free] = Challenge { from, response, now + CHALLENGE_US, now };
    let _ = channel::write(s.io, from, response);
    return false;
}

fn message(s: Server&, player: u32) -> Event {
    let rx .= s.peers[slot(player)].rx;
    let size = ordered::pop(rx, s.io.incoming[..]);
    s.drain = if ordered::ready(rx) { player } else { 0 };
    return Event.Message { player, s.io.incoming[..size] };
}

fn maintain(s: Server&, now: i64) -> Event {
    if s.config.watch_signals {
        let status = udp::wait_us(s.io.socket, 0);
        if status == 2 {
            s.running = false;
            return Event.Stopped;
        }
        if status < 0 && status != -4 { return Event.Error { status }; }
    }
    // Resume the sweep after emitting a departure. No event queue grows
    // when an entire match times out at once.
    while s.cursor < s.peers.len {
        let p .= s.peers[s.cursor];
        s.cursor++;
        if p.player == 0 { continue; }
        let reason = channel::service(s.io, p, s.config.policy, now, s.timer.tick as! u32);
        if reason != 0 {
            let player = p.player;
            remove(s, player, reason);
            return Event.Left { player, reason };
        }
    }
    s.cursor = 0;
    s.service_us = now + SERVICE_US;
    return Event.Idle;
}

fn dispatch_tick(s: Server&) -> Event {
    s.after_tick = true;
    // At 64 players and 60 Hz a delayed step may have 64 queued inputs.
    // Give that burst a bounded receive pass before the next preserved
    // step. Each poll still returns only one event and never waits for more.
    s.catch_up_reads = if s.timer.preserve_ticks && s.timer.behind > 0 {
        min(s.count, RECEIVE_BATCH)
    } else { 0 };
    return Event.Tick { s.timer.tick };
}

// Nonblocking. Work is bounded even when the receive queue never empties.
// Call frequently if driving poll() yourself. next() sleeps between events.
fn poll(s: Server&) -> Event {
    if !s.running { return Event.Stopped; }
    if s.request >= 0 { reject(s); }
    let now = now_us();
    if now >= s.service_us {
        let event = maintain(s, now);
        if event != Event.Idle { return event; }
    }
    // Alternate simulation and I/O during overload. Even if every game
    // step overruns the next deadline, peers still get a receive turn.
    if !s.after_tick && s.catch_up_reads == 0 && timing::due(s.timer, now) {
        return dispatch_tick(s);
    }
    s.after_tick = false;
    if s.drain != 0 {
        if s.catch_up_reads > 0 { s.catch_up_reads--; }
        return message(s, s.drain);
    }
    var from = udp::Address {};
    var h = wire::Header {};
    let limit = if s.catch_up_reads > 0 { s.catch_up_reads } else { RECEIVE_BATCH };
    for _i in limit {
        if s.catch_up_reads > 0 { s.catch_up_reads--; }
        let n = channel::read(s.io, from, h);
        if n == -11 { break; }
        if n == 0 || n == -4 { continue; }
        if n < 0 { return Event.Error { n }; }
        if h.player == 0 {
            if handshake(s, from, h, now) {
                return Event.Request { from, s.io.incoming[wire::HEADER..n] };
            }
            continue;
        }
        let i = slot(h.player);
        if i >= s.peers.len || !channel::matches(s.peers[i], from, h) {
            s.io.stats.ignored++;
            continue;
        }
        let result = channel::input(s.io, s.peers[i], s.config.policy, now, h, n);
        match result {
            Ignore => {
                s.io.stats.ignored++;
            },
            Control => {},
            Update => {
                return Event.Update { h.player, h.sequence, h.tick, s.io.incoming[wire::HEADER..n] };
            },
            Message => {
                return message(s, h.player);
            },
            Closed => {
                remove(s, h.player, 0);
                return Event.Left { h.player, wire::QUIT };
            },
        }
    }
    s.catch_up_reads = 0;
    if timing::due(s.timer, now) { return dispatch_tick(s); }
    return Event.Idle;
}

fn wait_us(s: const Server&) -> i64 {
    if !s.running || s.drain != 0 || s.request >= 0 { return 0; }
    let now = now_us();
    return max(0, min(s.service_us - now, timing::wait_us(s.timer, now)));
}

fn next(s: Server&) -> Event {
    loop {
        let event = poll(s);
        if event != Event.Idle { return event; }
        let status = udp::wait_us(s.io.socket, wait_us(s));
        if status == 2 {
            s.running = false;
            return Event.Stopped;
        }
        if status < 0 && status != -4 { return Event.Error { status }; }
    }
}
