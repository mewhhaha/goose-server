import server.channel;

fn receive_errors() {
    var io = channel::Transport {};
    assert(channel::read_error(io, -11) == -11);
    assert(channel::read_error(io, -4) == -4);
    assert(io.stats.receive_errors == 0);
    assert(channel::read_error(io, -90) == 0);
    assert(channel::read_error(io, -101) == 0);
    assert(channel::read_error(io, -105) == 0);
    assert(channel::read_error(io, -111) == 0);
    assert(channel::read_error(io, -113) == 0);
    assert(io.stats.receive_errors == 5);
    var h = wire::Header {};
    var from = udp::Address {};
    assert(channel::read(io, from, h) == -9);
    assert(io.stats.receive_errors == 6 && io.stats.packets_in == 0);
}

fn streams() {
    var s = channel::Stream {};
    assert(channel::loss_percent(s) == 0.0);
    assert(channel::advance(s, 0xffffffff));
    assert(channel::advance(s, 1));
    assert(s.span == 3 && s.delivered == 2);
    assert(channel::loss_percent(s) > 33.3 && channel::loss_percent(s) < 33.4);
    assert(!channel::advance(s, 0));
    assert(!channel::advance(s, 0));
    assert(!channel::advance(s, 0x80000001));
    assert(s.stale == 3 && s.newest == 1 && channel::loss_percent(s) == 0.0);
    assert(channel::advance(s, 65));
    assert(s.span == 64 && s.mask == 1);
    assert(!channel::advance(s, 2));
    assert(s.mask == 0x8000000000000001);
    for seq in 66..130 {
        assert(channel::advance(s, seq as u32));
    }
    assert(channel::loss_percent(s) == 0.0);
    assert(channel::advance(s, s.newest + 0x7fffffff));
    assert(channel::loss_percent(s) == 98.4375);
}

fn limits() {
    assert(channel::valid(channel::Policy {}));
    assert(!channel::valid(channel::Policy { ping_us: 0, .. }));
    assert(!channel::valid(channel::Policy { timeout_us: 1499999, .. }));
    assert(!channel::valid(channel::Policy { packets_per_second: -1, .. }));
    assert(!channel::valid(channel::Policy { bytes_per_second: 1199, .. }));
    // Many rejections must not lose partial refill or grant extra credit.
    var b = channel::Budget {};
    assert(channel::take(b, 5, 2, 3, 2));
    for i in 33334 {
        assert(!channel::take(b, 5 + 10 * i, 1, 3, 2));
    }
    assert(channel::take(b, 333339, 1, 3, 2));
    assert(!channel::take(b, 0, 1, 3, 2));
    assert(channel::take(b, 9000000000000000000, 2, 3, 2));
    assert(!channel::take(b, 9000000000000000000, 1, 3, 2));
}

fn probes() {
    var p = channel::Peer { player: 5, .. };
    let policy = channel::Policy { packets_per_second: 1, .. };
    var io = channel::Transport {};
    for i in 12 {
        let probe = channel::Probe { (i + 1) as u32, 99, 50000 * i };
        channel::remember(p, probe, policy.timeout_us);
    }
    // More outstanding probes than slots. A 600 ms reply is still usable.
    var reply = channel::packet(p, wire::PONG, 1, 98);
    assert(!channel::measure(p, reply, 590000));
    reply.tick = 99;
    assert(channel::input(io, p, policy, 600000, reply, 32) == channel::Result.Control);
    assert(p.latency.rtt_us == 600000 && p.latency.samples == 1);
    assert(channel::input(io, p, policy, 600001, reply, 32) == channel::Result.Ignore);
    assert(p.last_receive_us == 600000 && p.latency.samples == 1);
    for i in 16 {
        let h = channel::packet(p, wire::UPDATE, i as u32);
        assert(channel::input(io, p, policy, 600002, h, 33) == channel::Result.Update);
    }
    let h = channel::packet(p, wire::UPDATE, 16);
    assert(channel::input(io, p, policy, 600002, h, 33) == channel::Result.Ignore);
    assert(io.stats.limited == 1);
    let action = channel::packet(p, wire::MESSAGE, 0);
    assert(channel::input(io, p, policy, 600003, action, 33) == channel::Result.Message);
    assert(ordered::ready(p.rx));
    reply.sequence = 12;
    assert(channel::input(io, p, policy, 650000, reply, 32) == channel::Result.Control);
    assert(p.latency.samples == 2 && p.last_receive_us == 650000);
    assert(ordered::enqueue(p.tx, "accepted"));
    ordered::sent(p.tx, 0, 640000, 50000);
    let ack = channel::packet(p, wire::ACK, 0);
    assert(channel::input(io, p, policy, 650000, ack, 32) == channel::Result.Control);
    assert(ordered::pending(p.tx) == 0);
    let bye = channel::packet(p, wire::BYE, wire::QUIT);
    assert(channel::input(io, p, policy, 650000, bye, 32) == channel::Result.Closed);
    let ping = channel::packet(p, wire::PING, 99);
    for _i in 8 {
        assert(channel::input(io, p, policy, 650001, ping, 32) == channel::Result.Control);
    }
    assert(channel::input(io, p, policy, 650001, ping, 32) == channel::Result.Ignore);
    assert(io.stats.limited == 2);
    assert(channel::service(io, p, policy, 10650000, 0) == wire::TIMEOUT);
}

fn probe_recovery() {
    var p = channel::Peer { player: 12, token: [1; 16], .. };
    var io = channel::Transport {};
    let policy = channel::Policy { ping_us: 50000, timeout_us: 1000000, .. };
    // Seven replies lost, then an 80 ms RTT on a 50 ms probe schedule.
    // Probe nine goes out before the reply to probe eight arrives.
    for i in 9 {
        let probe = channel::Probe { (i + 1) as u32, 7, i * policy.ping_us };
        channel::remember(p, probe, policy.timeout_us);
    }
    let h = channel::packet(p, wire::PONG, 8, 7);
    assert(channel::input(io, p, policy, 430000, h, wire::HEADER) == channel::Result.Control);
    assert(p.latency.samples == 1 && p.latency.rtt_us == 80000);
    assert(channel::service(io, p, policy, 1000000, 7) == 0);
    assert(p.last_receive_us == 430000 && io.stats.timeouts == 0);
}

fn backpressure() {
    var io = channel::Transport {};
    var p = channel::Peer { player: 256, token: [1; 16], .. };
    let policy = channel::Policy { bytes_per_second: 1200, .. };
    let full: u8[1168] = [3; 1168];
    // Use a closed transport to model failed nonblocking writes. Attempts
    // cost budget, but a failed reliable write still gets a retry timer.
    assert(!channel::update(io, p, policy, 0, 0, full[..]));
    assert(!channel::update(io, p, policy, 0, 0, full[..]));
    assert(io.stats.send_errors == 2);
    assert(channel::reliable(io, p, policy, 0, "important"));
    assert(p.blocked);
    assert(!channel::update(io, p, policy, 50000, 0, "x"));
    assert(io.stats.dropped_updates == 1);
    assert(channel::flush(io, p, policy, 50000) && !p.blocked);
    assert(io.stats.send_errors == 3);
    assert(channel::flush(io, p, policy, 299999));
    assert(io.stats.retries == 0);
    assert(channel::flush(io, p, policy, 300000));
    assert(io.stats.retries == 1);
    for i in 6 {
        assert(channel::flush(io, p, policy, 2300000 + i * 2000000));
    }
    p.last_receive_us = 14300000;
    assert(channel::service(io, p, policy, 14300000, 0) == wire::UNDELIVERED);
    assert(io.stats.retries == 7);
}

fn main() {
    receive_errors();
    streams();
    limits();
    probes();
    probe_recovery();
    backpressure();
    print("channel tests passed");
}
