// The same connected protocol runs on both ends. Control packets are at most
// one header in reply to one incoming datagram. The byte budget covers all
// application data, including retransmissions.
namespace channel;

import std;
import server.udp;
import server.timing;
import server.wire;
import server.ordered;

struct Policy {
    ping_us: i64 = 500000,
    timeout_us: i64 = 10000000,
    packets_per_second: i64 = 240,
    bytes_per_second: i64 = 65536,
}

fn valid(p: Policy) -> bool {
    if p.ping_us < 50000 || p.ping_us > 60000000 { return false; }
    if p.timeout_us < 3 * p.ping_us || p.timeout_us > 3600000000 { return false; }
    if p.packets_per_second < 1 || p.packets_per_second > 1000000 { return false; }
    return p.bytes_per_second >= wire::MTU && p.bytes_per_second <= 100000000;
}

struct Stats {
    packets_in: i64 = 0,
    bytes_in: i64 = 0,
    packets_out: i64 = 0,
    bytes_out: i64 = 0,
    malformed: i64 = 0,
    ignored: i64 = 0,
    limited: i64 = 0,
    receive_errors: i64 = 0,
    send_errors: i64 = 0,
    dropped_updates: i64 = 0,
    retries: i64 = 0,
    timeouts: i64 = 0,
    accepted: i64 = 0,
    refused: i64 = 0,
}

struct Transport {
    socket: udp::Socket = udp::Socket {},
    stats: Stats = Stats {},
    incoming: u8[wire::MTU] = [0; wire::MTU],
    outgoing: u8[wire::MTU] = [0; wire::MTU],
}

// Linux may report a delivery failure from an earlier send on the next
// receive. Do not tear down the whole match for a single unreachable peer.
// Count it and consume one receive turn. Broken descriptors still surface.
fn read_error(io: Transport&, code: i64) -> i64 {
    if code == -4 || code == -11 { return code; } // EINTR, EAGAIN
    io.stats.receive_errors++;
    // EMSGSIZE, network/connection errors through ENOBUFS, and
    // ETIMEDOUT, ECONNREFUSED, EHOSTDOWN, EHOSTUNREACH.
    if code == -90 || (code <= -100 && code >= -105) || (code <= -110 && code >= -113) {
        return 0;
    }
    return code;
}

// A positive result is a validated packet length. Zero means discard it.
fn read(io: Transport&, from: udp::Address&, h: wire::Header&) -> i64 {
    let n = udp::receive(io.socket, io.incoming[..], from);
    if n < 0 { return read_error(io, n); }
    io.stats.packets_in++;
    io.stats.bytes_in += n;
    if n > wire::MTU || !wire::decode(io.incoming[..n], h) {
        io.stats.malformed++;
        return 0;
    }
    return n;
}

fn write(io: Transport&, to: const udp::Address&, h: const wire::Header&, data: const u8[:] = []) -> bool {
    let n = wire::encode(io.outgoing[..], h, data);
    if n == 0 { return false; }
    if udp::send(io.socket, to, io.outgoing[..n]) != n {
        io.stats.send_errors++;
        return false;
    }
    io.stats.packets_out++;
    io.stats.bytes_out += n;
    return true;
}

// Store millionths of a token so that sub-millisecond polls never discard
// fractional credit. A long pause cannot accumulate more than one burst.
struct Budget {
    credit: i64 = -1,
    last_us: i64 = 0
}

fn take(
    b: Budget&,
    now_us: i64,
    amount: i64,
    rate: i64,
    burst: i64,
    reserve: i64 = 0
) -> bool {
    let cap = burst * 1000000;
    if b.credit < 0 {
        b.credit = cap;
        b.last_us = now_us;
    } else if now_us > b.last_us {
        b.credit = min(cap, b.credit + min(now_us - b.last_us, 60000000) * rate);
        b.last_us = now_us;
    }
    if b.credit < (amount + reserve) * 1000000 { return false; }
    b.credit -= amount * 1000000;
    return true;
}

// A 64-packet rolling estimate. Late packets repair the estimate but never
// replace newer game input. Serial differences wrap at 2^32.
struct Stream {
    newest: u32 = 0,
    mask: u64 = 0,
    span: i64 = 0,
    delivered: i64 = 0,
    stale: i64 = 0,
}

fn advance(s: Stream&, sequence: u32) -> bool {
    let distance = sequence - s.newest;
    if s.span == 0 {
        s.span = 1;
        s.mask = 1;
    } else if distance > 0 && distance < 0x80000000 {
        s.span = min(64, s.span + distance);
        s.mask = if distance >= 64 { 1 } else { (s.mask << distance) | 1 };
    } else {
        let age = s.newest - sequence;
        if age < s.span { s.mask |= (1 as u64) << age; }
        s.stale++;
        return false;
    }
    s.newest = sequence;
    s.delivered++;
    return true;
}

fn loss_percent(s: const Stream&) -> f64 {
    if s.span == 0 { return 0.0; }
    var absent = s.span;
    var bits = s.mask;
    while bits != 0 {
        bits &= bits - 1;
        absent--;
    }
    return 100.0 * absent / s.span;
}

struct Probe {
    sequence: u32 = 0,
    tick: u32 = 0,
    sent_us: i64 = -1,
}

struct Peer {
    player: u32 = 0,
    address: udp::Address = udp::Address {},
    token: u8[16] = [0; 16],
    last_receive_us: i64 = 0,
    next_ping_us: i64 = 0,
    probe_id: u32 = 0,
    probes: Probe[8] = [Probe {}; 8],
    latency: timing::Latency = timing::Latency {},
    next_update: u32 = 0,
    stream: Stream = Stream {},
    ingress: Budget = Budget {},
    ping_budget: Budget = Budget {},
    egress: Budget = Budget {},
    blocked: bool = false,
    tx: ordered::Sender = ordered::Sender {},
    rx: ordered::Receiver = ordered::Receiver {},
}

struct Quality {
    latency: timing::Latency,
    loss_percent: f64,
    updates: i64,
    stale: i64,
    pending: i64,
}

fn quality(p: const Peer&) -> Quality {
    return Quality {
        p.latency,
        loss_percent(p.stream),
        p.stream.delivered,
        p.stream.stale,
        ordered::pending(p.tx)
    };
}

fn matches(p: const Peer&, from: const udp::Address&, h: const wire::Header&) -> bool {
    return p.player != 0 &&
        p.player == h.player
        && udp::equal(p.address, from) &&
        wire::same_token(p.token, h.token);
}

fn packet(p: const Peer&, kind: u8, sequence: u32, tick: u32 = 0) -> wire::Header {
    return wire::Header { kind, p.player, p.token, sequence, tick };
}

fn budget(p: Peer&, policy: Policy, now_us: i64, n: i64) -> bool {
    let rate = policy.bytes_per_second;
    return take(p.egress, now_us, n + wire::HEADER, rate, max(2 * wire::MTU, rate / 8));
}

// Single and batched sends consume the same credit and sequence numbers.
// Once prepared, even a failed nonblocking send counts as an attempt.
fn begin_update(
    io: Transport&,
    p: Peer&,
    policy: Policy,
    now_us: i64,
    tick: u32,
    size: i64,
    h: wire::Header&
) -> bool {
    if p.player == 0 || size <= 0 || size > wire::MAX_UPDATE { return false; }
    if p.blocked || !budget(p, policy, now_us, size) {
        io.stats.dropped_updates++;
        return false;
    }
    h = packet(p, wire::UPDATE, p.next_update, tick);
    p.next_update++;
    return true;
}

fn update(
    io: Transport&,
    p: Peer&,
    policy: Policy,
    now_us: i64,
    tick: u32,
    data: const u8[:]
) -> bool {
    var h = wire::Header {};
    if !begin_update(io, p, policy, now_us, tick, data.len, h) { return false; }
    return write(io, p.address, h, data);
}

// Never spin on a full socket. Treat a failed nonblocking send as a lost
// attempt and let the normal retry timer recover. If budget runs out, save
// credit for this message before allowing more disposable snapshots.
fn flush(io: Transport&, p: Peer&, policy: Policy, now_us: i64) -> bool {
    p.blocked = false;
    for _i in ordered::WINDOW {
        let slot = ordered::due(p.tx, now_us);
        if slot < 0 { return slot == -1; }
        let body = ordered::payload(p.tx, slot);
        if !budget(p, policy, now_us, body.len) {
            p.blocked = true;
            return true;
        }
        let h = packet(p, wire::MESSAGE, ordered::sequence(p.tx, slot));
        if ordered::attempts(p.tx, slot) != 0 { io.stats.retries++; }
        let _ = write(io, p.address, h, body);
        ordered::sent(p.tx, slot, now_us, timing::retry_us(p.latency));
    }
    return true;
}

fn reliable(io: Transport&, p: Peer&, policy: Policy, now_us: i64, data: const u8[:]) -> bool {
    if p.player == 0 || !ordered::enqueue(p.tx, data) { return false; }
    // The result means queued, never delivered. The service pass reports
    // an exhausted retry window with a disconnect, even on a quiet link.
    let _ = flush(io, p, policy, now_us);
    return true;
}

// Keep slot zero for a possible long round trip. Rotate the other slots
// when all probes are outstanding. After a burst of lost PONGs this lets
// several new probes be in flight, even when RTT exceeds the ping period.
fn remember(p: Peer&, sent: Probe, timeout_us: i64) {
    var oldest: i64 = 1;
    for &probe, i in p.probes {
        if probe.sent_us < 0 || sent.sent_us - probe.sent_us >= timeout_us {
            probe = sent;
            return;
        }
        if i > 0 && probe.sent_us < p.probes[oldest].sent_us { oldest = i; }
    }
    p.probes[oldest] = sent;
}

fn measure(p: Peer&, h: const wire::Header&, now_us: i64) -> bool {
    for &probe in p.probes {
        if probe.sent_us < 0 || probe.sequence != h.sequence || probe.tick != h.tick { continue; }
        timing::observe(p.latency, now_us - probe.sent_us);
        probe.sent_us = -1;
        return true;
    }
    return false;
}

// Zero means the session is healthy. Each peer can have several outstanding
// probes so that RTT longer than the ping interval is still measurable.
fn service(io: Transport&, p: Peer&, policy: Policy, now_us: i64, tick: u32) -> u32 {
    if now_us - p.last_receive_us >= policy.timeout_us {
        io.stats.timeouts++;
        return wire::TIMEOUT;
    }
    if !flush(io, p, policy, now_us) { return wire::UNDELIVERED; }
    if now_us >= p.next_ping_us {
        p.probe_id++;
        let h = packet(p, wire::PING, p.probe_id, tick);
        if write(io, p.address, h) {
            remember(p, Probe { p.probe_id, tick, now_us }, policy.timeout_us);
        }
        p.next_ping_us = now_us + policy.ping_us;
    }
    return 0;
}

enum Result {
    Ignore,
    Control,
    Update,
    Message,
    Closed
}

// Called only after checking the peer id, address and session token. Never
// base RTT on the other endpoint's clock or trust its reported tick.
fn input(
    io: Transport&,
    p: Peer&,
    policy: Policy,
    now_us: i64,
    h: const wire::Header&,
    size: i64
) -> Result {
    // A real ACK or PONG consumes a matching outstanding item exactly
    // once. Preserve that feedback even when updates exhaust the budget.
    if h.kind == wire::BYE { return Result.Closed; }
    if h.kind == wire::ACK {
        if !ordered::acknowledge(p.tx, h.sequence) { return Result.Ignore; }
        p.last_receive_us = now_us;
        return Result.Control;
    }
    if h.kind == wire::PONG {
        if !measure(p, h, now_us) { return Result.Ignore; }
        p.last_receive_us = now_us;
        return Result.Control;
    }
    if h.kind == wire::PING {
        // Bound replies independently. Only a response to our own probe
        // counts as a keepalive.
        if !take(p.ping_budget, now_us, 1, 32, 8) {
            io.stats.limited++;
            return Result.Ignore;
        }
        let pong = packet(p, wire::PONG, h.sequence, h.tick);
        let _ = write(io, p.address, pong);
        return Result.Control;
    }
    if h.kind != wire::UPDATE && h.kind != wire::MESSAGE { return Result.Ignore; }
    // Preserve four credits for actions. A steady stream of snapshots
    // must not use every token just before each reliable retry arrives.
    let rate = policy.packets_per_second;
    let reserve = if h.kind == wire::UPDATE { 4 } else { 0 };
    if !take(p.ingress, now_us, 1, rate, max(16, rate / 4) + 4, reserve) {
        io.stats.limited++;
        return Result.Ignore;
    }
    if h.kind == wire::UPDATE {
        if !advance(p.stream, h.sequence) { return Result.Ignore; }
        p.last_receive_us = now_us;
        return Result.Update;
    }
    let duplicate = ordered::seen(p.rx, h.sequence);
    if !ordered::receive(p.rx, h.sequence, io.incoming[wire::HEADER..size]) {
        return Result.Ignore;
    }
    let ack = packet(p, wire::ACK, h.sequence);
    let _ = write(io, p.address, ack);
    if !duplicate { p.last_receive_us = now_us; }
    if ordered::ready(p.rx) { return Result.Message; }
    return Result.Control;
}
