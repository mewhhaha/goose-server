// Optional nonblocking Goose client. poll() is suitable for a frame loop.
// wait() sleeps only until the next network deadline or caller's time limit.
namespace client;

import std;
import os;
import binary;
import server.udp;
import server.wire;
import server.channel;
import server.ordered;
import server.prediction;
import server.timing;

enum Phase {
    Closed,
    Hello,
    Joining,
    Playing
}

enum Event {
    Idle,
    Connected { player: u32, hz: i64, tick: u32 },
    Update { sequence: u32, tick: u32, data: const u8[:] },
    Message { data: const u8[:] },
    Disconnected { reason: u32 },
    Error { code: i64 },
}

root struct Client {
    io: channel::Transport = channel::Transport {},
    policy: channel::Policy = channel::Policy {},
    phase: Phase = Phase.Closed,
    peer: channel::Peer = channel::Peer {},
    ticket: u8[..wire::MAX_TICKET] = [],
    hello: wire::Header = wire::Header {},
    deadline_us: i64 = 0,
    service_us: i64 = 0,
    retry: i64 = 0,
    tick_hz: i64 = 0,
    playback: timing::Playback = timing::Playback {},
}

fn now_us() -> i64 {
    clock_ns() / 1000
}

fn connected(c: const Client&) -> bool {
    c.phase == Phase.Playing
}

fn quality(c: const Client&) -> channel::Quality {
    channel::quality(c.peer)
}

fn stats(c: const Client&) -> channel::Stats {
    c.io.stats
}

fn render_tick(c: Client&, snapshot_hz: i64) -> f64 {
    if !connected(c) { return -1.0; }
    let delay = timing::interpolation_us(c.peer.latency, snapshot_hz);
    return timing::render_tick(c.playback, now_us(), c.tick_hz, delay);
}

fn close(c: Client&) {
    if connected(c) {
        let h = channel::packet(c.peer, wire::BYE, wire::QUIT);
        let _ = channel::write(c.io, c.peer.address, h);
    }
    udp::close(c.io.socket);
    c.phase = Phase.Closed;
    c.peer.player = 0;
    c.ticket.clear();
}

// HELLO retries also recover a JOIN whose challenge expired in transit.
fn request(c: Client&, now: i64) {
    if c.phase == Phase.Joining && c.retry % 4 != 0 {
        var join = c.hello;
        join.kind = wire::JOIN;
        join.token = c.peer.token;
        let _ = channel::write(c.io, c.peer.address, join, c.ticket[..]);
    } else {
        let _ = channel::write(c.io, c.peer.address, c.hello);
    }
    c.retry++;
    c.service_us = now + 250000;
}

// A zero return starts a connection. Wait for Connected before sending.
// Ticket bytes are visible on the wire. Use only a protected transport.
fn connect(
    c: Client&,
    to: udp::Address,
    ticket: const u8[:] = [],
    policy: channel::Policy = channel::Policy {}
) -> i64 {
    if c.phase != Phase.Closed { return -16; }
    if to.port == 0 ||
        udp::unspecified(to) ||
        ticket.len > wire::MAX_TICKET ||
        !channel::valid(policy) { return -22; }
    if udp::mapped(to) && to.scope != 0 { return -22; }
    var nonce: u8[8] = [0; 8];
    if clock_ns() <= 0 || !random_bytes(nonce[..]) || binary::u64le(nonce[..], 0) == 0 { return -5; }
    let local = if udp::mapped(to) { udp::ipv4(0, 0, 0, 0, 0) } else { udp::any(0) };
    let rc = udp::open(c.io.socket, local);
    if rc < 0 { return rc; }
    c.hello = wire::Header {
        kind: wire::HELLO,
        sequence: binary::u32le(nonce[..], 0),
        tick: binary::u32le(nonce[..], 4),
        ..
    };
    c.io.stats = channel::Stats {};
    c.ticket.append(ticket);
    c.peer = channel::Peer { address: to, .. };
    c.policy = policy;
    c.phase = Phase.Hello;
    c.retry = 0;
    c.tick_hz = 0;
    c.playback = timing::Playback {};
    let now = now_us();
    c.deadline_us = now + max(policy.timeout_us, 3000000);
    request(c, now);
    return 0;
}

fn update(c: Client&, data: const u8[:], tick: u32 = 0) -> bool {
    return connected(c) && channel::update(c.io, c.peer, c.policy, now_us(), tick, data);
}

// Same UPDATE as update(), with its actual wire sequence for prediction.
// Save the command only when sent is true. Sequence zero is valid.
fn input(c: Client&, data: const u8[:], tick: u32 = 0) -> u32, bool {
    let sequence = c.peer.next_update;
    let sent = update(c, data, tick);
    return sequence, sent;
}

fn reliable(c: Client&, data: const u8[:]) -> bool {
    return connected(c) && channel::reliable(c.io, c.peer, c.policy, now_us(), data);
}

fn finish(c: Client&, reason: u32) -> Event {
    c.phase = Phase.Closed;
    close(c);
    return Event.Disconnected { reason };
}

fn handshake(c: Client&, h: const wire::Header&, now: i64) -> Event {
    if h.kind == wire::CHALLENGE && h.sequence == c.hello.sequence && h.tick == c.hello.tick {
        c.peer.token = h.token;
        c.phase = Phase.Joining;
        c.retry = 1;
        request(c, now);
    } else if c.phase == Phase.Joining && wire::same_token(h.token, c.peer.token) {
        if h.kind == wire::REFUSE { return finish(c, h.sequence); }
        if h.kind == wire::WELCOME {
            c.phase = Phase.Playing;
            c.peer.player = h.player;
            c.peer.last_receive_us = now;
            c.peer.next_ping_us = now;
            c.tick_hz = h.sequence;
            timing::synchronize(c.playback, h.tick, now);
            c.service_us = now;
            c.ticket.clear();
            c.io.stats.accepted++;
            return Event.Connected { h.player, c.tick_hz, h.tick };
        }
    }
    return Event.Idle;
}

fn message(c: Client&) -> Event {
    let n = ordered::pop(c.peer.rx, c.io.incoming[..]);
    return Event.Message { c.io.incoming[..n] };
}

// As with server events, data borrows the receive buffer until the next
// poll or wait. Send and reliable use a separate buffer.
fn poll(c: Client&) -> Event {
    if c.phase == Phase.Closed { return Event.Idle; }
    let now = now_us();
    if connected(c) {
        if now >= c.service_us {
            let reason = channel::service(c.io, c.peer, c.policy, now, 0);
            if reason != 0 { return finish(c, reason); }
            c.service_us = now + 10000;
        }
        if ordered::ready(c.peer.rx) { return message(c); }
    } else {
        if now >= c.deadline_us { return finish(c, wire::TIMEOUT); }
        if now >= c.service_us { request(c, now); }
    }
    var from = udp::Address {};
    var h = wire::Header {};
    for _i in 64 {
        let n = channel::read(c.io, from, h);
        if n == -11 { break; }
        if n == 0 || n == -4 { continue; }
        if n < 0 { return Event.Error { n }; }
        if !udp::equal(c.peer.address, from) {
            c.io.stats.ignored++;
            continue;
        }
        if !connected(c) {
            let event = handshake(c, h, now);
            if event != Event.Idle { return event; }
            continue;
        }
        if !channel::matches(c.peer, from, h) {
            c.io.stats.ignored++;
            continue;
        }
        let result = channel::input(c.io, c.peer, c.policy, now, h, n);
        match result {
            Ignore => {
                c.io.stats.ignored++;
            },
            Control => {},
            Update => {
                timing::synchronize(c.playback, h.tick, now);
                return Event.Update { h.sequence, h.tick, c.io.incoming[wire::HEADER..n] };
            },
            Message => {
                return message(c);
            },
            Closed => {
                return finish(c, h.sequence);
            },
        }
    }
    return Event.Idle;
}

fn wait(c: Client&, max_us: i64) -> Event {
    let start = now_us();
    loop {
        let event = poll(c);
        if event != Event.Idle || c.phase == Phase.Closed { return event; }
        let now = now_us();
        if now - start >= max_us { return Event.Idle; }
        var wake = c.service_us;
        if !connected(c) {
            wake = min(wake, c.deadline_us);
        } else if ordered::pending(c.peer.tx) == 0 && !c.peer.blocked {
            // Nothing is due to retransmit. Socket readiness still wakes
            // us immediately for incoming packets.
            let maintenance = min(c.peer.next_ping_us, c.peer.last_receive_us + c.policy.timeout_us);
            wake = max(wake, maintenance);
        }
        let us = min(max_us - (now - start), max(0, wake - now));
        let status = udp::wait_us(c.io.socket, us);
        if status < 0 && status != -4 { return Event.Error { status }; }
    }
}
