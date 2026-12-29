// One real UDP socket per player, synchronized in bursts. A separate
// process is essential: the server and driver never share a clock sample.
import std;
import os;
import binary;
import linux;
import server.channel;

struct Bot {
    io: channel::Transport = channel::Transport {},
    session: wire::Header = wire::Header {},
    next_input: i64 = 0,
}

root struct Driver {
    target: udp::Address = udp::Address {},
    players: Bot[>..] = [],
    polls: i32[512] = [0; 512],
    sent_ns: i64[>..] = [],
    histogram: u32[>..] = [],
    payload: u8[1168] = [0; 1168],
    size: i64 = 0,
    snapshots: bool = false,
    replies: i64 = 0,
    coalesced: i64 = 0,
    covered: i64 = 0,
    slowest_us: i64 = 0,
    late_frames: i64 = 0,
}

fn number(text: u8[:], lo: i64, hi: i64) -> i64 {
    let n, ok = parse_int(text);
    if !ok || n < lo || n > hi { abort("invalid load parameter"); }
    return n;
}

fn read(bot: Bot&, target: udp::Address, kind: u8) -> wire::Header {
    assert(udp::wait_us(bot.io.socket, 2000000) == 1);
    var from = udp::Address {};
    var h = wire::Header {};
    assert(channel::read(bot.io, from, h) == wire::HEADER);
    assert(udp::equal(from, target) && h.kind == kind);
    return h;
}

fn connect(d: Driver&, n: i64) {
    let local = udp::loopback(0);
    for i in n {
        d.players.push(Bot {});
        let bot .= d.players[i];
        assert(udp::open(bot.io.socket, local) == 0);
        let hello = wire::Header { kind: wire::HELLO, sequence: (i + 1) as u32, .. };
        assert(channel::write(bot.io, d.target, hello));
        var challenge = read(bot, d.target, wire::CHALLENGE);
        assert(challenge.sequence == hello.sequence);
        challenge.kind = wire::JOIN;
        assert(channel::write(bot.io, d.target, challenge, "play"));
        let welcome = read(bot, d.target, wire::WELCOME);
        assert(wire::same_token(challenge.token, welcome.token));
        bot.session = wire::Header {
            kind: wire::UPDATE,
            player: welcome.player,
            token: welcome.token,
            ..
        };
        d.polls[2 * i] = bot.io.socket.fd;
        d.polls[2 * i + 1] = 1; // POLLIN
    }
}

// Record times in a preallocated histogram. No sorting, resizing or
// console output while the benchmark is in flight.
fn receive(d: Driver&, i: i64) {
    let bot .= d.players[i];
    var from = udp::Address {};
    var h = wire::Header {};
    let n = channel::read(bot.io, from, h);
    let arrived = clock_ns();
    assert(n > 0 && udp::equal(from, d.target));
    assert(h.player == bot.session.player && wire::same_token(h.token, bot.session.token));
    if h.kind == wire::PING {
        h.kind = wire::PONG;
        assert(channel::write(bot.io, d.target, h));
        return;
    }
    assert(h.kind == wire::UPDATE);
    d.replies++;
    if !d.snapshots {
        assert(n == wire::HEADER + d.size);
        let frame = binary::u32le(bot.io.incoming[..], wire::HEADER);
        record(d, i, frame, arrived);
        return;
    }
    assert(n == wire::HEADER + 4 * d.players.len);
    let offset = wire::HEADER + 4 * (h.player & 255);
    let frame = binary::u32le(bot.io.incoming[..], offset);
    if frame == 0xffffffff || frame < bot.next_input { return; }
    // A snapshot answers all pending inputs up to this sequence, including
    // earlier ones superseded by newer information in the same interval.
    let first = bot.next_input;
    bot.next_input = frame + 1;
    d.coalesced += frame - first;
    for seq in first..bot.next_input { record(d, i, seq, arrived); }
}

fn record(d: Driver&, i: i64, frame: i64, arrived: i64) {
    let at = frame * d.players.len + i;
    assert(at < d.sent_ns.len && d.sent_ns[at] > 0);
    let elapsed = (arrived - d.sent_ns[at] + 500) / 1000;
    d.sent_ns[at] = 0;
    d.histogram[min(elapsed, d.histogram.len - 1)]++;
    d.slowest_us = max(d.slowest_us, elapsed);
    d.covered++;
}

fn drain(d: Driver&, deadline: i64, final: bool = false) {
    loop {
        let ns = deadline - clock_ns();
        if ns <= 0 || (final && d.covered == d.sent_ns.len) { return; }
        // The lower-level host accepts up to 1024 pollfd pairs. The
        // convenience wait_us() mask is limited to sixteen.
        let ready = linux::linux_poll_us(d.polls[..2 * d.players.len], (ns + 999) / 1000);
        if ready == -4 { continue; }
        assert(ready >= 0);
        if ready == 0 { return; }
        for i in d.players.len {
            if d.polls[2 * i + 1] >> 16 != 0 { receive(d, i); }
        }
    }
}

fn percentile(d: const Driver&, percent: i64) -> i64 {
    let goal = (d.covered * percent + 99) / 100;
    var seen: i64 = 0;
    for n, us in d.histogram {
        seen += n;
        if seen >= goal { return us; }
    }
    return 0;
}

fn main() {
    let argv = args();
    if argv.len != 7 { abort("use bench.sh"); }
    let port = number(argv[1], 1, 65535) as u16;
    let players = number(argv[2], 1, 256);
    let hz = number(argv[3], 1, 240);
    let frames = number(argv[4], 1, 3600) * hz;
    let size = number(argv[5], 4, wire::MAX_UPDATE);
    if players * frames > 2000000 { abort("too many samples"); }
    var d = Driver {};
    d.target = udp::loopback(port);
    d.size = size;
    d.snapshots = number(argv[6], 0, 60) > 0;
    d.sent_ns.resize(players * frames, 0);
    d.histogram.resize(1000001, 0);
    connect(d, players);

    let start = clock_ns();
    var shift: i64 = 0;
    for frame in frames {
        var deadline = start + (frame + 1) * 1000000000 / hz + shift;
        let now = clock_ns();
        if now >= deadline {
            // Report lost scheduling opportunities. Sending several waves
            // immediately would turn a driver stall into artificial load.
            let late = (now - deadline) * hz / 1000000000 + 1;
            d.late_frames += late;
            let gap = (late * 1000000000 + hz - 1) / hz;
            shift += gap;
            deadline += gap;
        }
        wire::put32(d.payload[..], 0, frame as u32);
        for &bot, i in d.players {
            bot.session.sequence = frame as u32;
            d.sent_ns[frame * players + i] = clock_ns();
            assert(channel::write(bot.io, d.target, bot.session, d.payload[..size]));
        }
        drain(d, deadline);
    }
    let elapsed_us = (clock_ns() - start) / 1000;
    drain(d, clock_ns() + 1000000000, true);
    for &bot in d.players { udp::close(bot.io.socket); }
    assert(d.covered > 0);
    print(
        "sent=",
        d.sent_ns.len,
        " received=",
        d.replies,
        " covered=",
        d.covered,
        " coalesced=",
        d.coalesced,
        " missing=",
        d.sent_ns.len - d.covered,
        " late_driver_frames=",
        d.late_frames,
        " elapsed_us=",
        elapsed_us,
        " p50=",
        percentile(d, 50),
        " p95=",
        percentile(d, 95),
        " p99=",
        percentile(d, 99),
        " max=",
        d.slowest_us
    );
}
