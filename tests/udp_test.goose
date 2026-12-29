import std;
import os;
import server.udp;

fn loopback6(port: u16) -> udp::Address {
    var a = udp::Address { port: port };
    a.ip[15] = 1;
    return a;
}

fn addresses() {
    let v4 = udp::ipv4(192, 0, 2, 45, 0x1234);
    var raw: u8[28] = [255; 28];
    assert(udp::encode(v4, true, raw) == 16);
    assert(raw[..8] == "\x02\x00\x12\x34\xc0\x00\x02\x2d");
    var a = udp::Address {};
    assert(udp::decode(raw, 16, a) && udp::equal(a, v4));
    assert(!udp::decode(raw, 28, a));
    a.port += 1;
    assert(!udp::equal(a, v4));
    a = udp::ipv4(192, 0, 2, 46, v4.port);
    assert(!udp::equal(a, v4));

    var v6 = loopback6(443);
    v6.scope = 0x01020304;
    assert(udp::encode(v6, false, raw) == 28);
    assert(raw[4..8] == "\x00\x00\x00\x00");
    assert(raw[24..] == "\x04\x03\x02\x01");
    assert(udp::decode(raw, 28, a) && udp::equal(a, v6));
    a.scope = 0;
    assert(!udp::equal(a, v6));
}

fn lifecycle() {
    var a = udp::Socket {};
    var b = udp::Socket {};
    let here = udp::loopback(0);
    var peer = udp::Address {};
    var buf: u8[4] = [0; 4];
    assert(udp::local_port(a) == 0);
    assert(udp::wait_us(a, 0) == -9);
    assert(udp::receive(a, buf[..], peer) == -9);
    assert(udp::send(a, here, "x") == -9);
    assert(udp::watch_stop(a) == -9);
    udp::close(a);
    assert(udp::open(a, here) == 0);
    let port = udp::local_port(a);
    assert(port != 0 && udp::open(a, here) == -16 && udp::local_port(a) == port);
    let taken = udp::loopback(port);
    assert(udp::open(b, taken) == -98); // EADDRINUSE
    assert(udp::local_port(b) == 0);
    var scoped = here;
    scoped.scope = 1;
    assert(udp::open(b, scoped) == -22);
    assert(udp::open(b, here) == 0);
    assert(udp::send(a, here, "x") == -22);
    let v6 = loopback6(port);
    assert(udp::send(a, v6, "x") == -97);
    assert(udp::watch_stop(a) == 0 && udp::watch_stop(a) == 0);
    assert(udp::watch_stop(b) == -16);
    assert(udp::wait_us(a, 0) == 0);
    assert(udp::wait_us(a, 500) == 0);
    assert(udp::receive(a, buf[..], peer) == -11);
    udp::close(a);
    udp::close(a);
    assert(udp::local_port(a) == 0);
    assert(udp::watch_stop(b) == 0);
    assert(udp::open(a, taken) == 0);
    udp::close(a);
    udp::close(b);
}

fn exchange(s: udp::Socket, ipv6: bool) {
    var c = udp::Socket {};
    let here = if ipv6 { loopback6(0) } else { udp::loopback(0) };
    assert(udp::open(c, here) == 0);
    defer {
        udp::close(c);
    }
    var server = here;
    var client = here;
    server.port = udp::local_port(s);
    client.port = udp::local_port(c);
    var buf: u8[5] = [0; 5];
    var peer = udp::Address {};
    assert(udp::send(c, server, "123456789") == 9);
    assert(udp::wait_us(s, 1000000) == 1);
    let n = udp::receive(s, buf[..], peer);
    assert(n == 9 && buf[..] == "12345");
    assert(udp::equal(peer, client));
    assert(udp::receive(s, buf[..], peer) == -11);
    assert(udp::send(s, client, "abcde") == 5);
    assert(udp::wait_us(c, 1000000) == 1);
    assert(udp::receive(c, buf[..], peer) == 5);
    assert(udp::equal(peer, server) && buf[..] == "abcde");
    assert(udp::send(c, server, "") == 0);
    assert(udp::wait_us(s, 1000000) == 1);
    assert(udp::receive(s, buf[..], peer) == 0 && udp::equal(peer, client));
    assert(udp::send(c, server, "x") == 1);
    assert(udp::wait_us(s, 1000000) == 1);
    assert(udp::receive(s, buf[..0], peer) == 1 && udp::equal(peer, client));
}

// Subprocess test. Send SIGINT or SIGTERM after the ready line.
// A zero-time poll must keep seeing the stop even when a packet is queued.
fn stop_test() {
    var s = udp::Socket {};
    let here = udp::loopback(0);
    assert(udp::open(s, here) == 0);
    assert(udp::watch_stop(s) == 0);
    print("ready");
    flush_stdout();
    assert(udp::wait_us(s, 5000000) == 2);
    let destination = udp::loopback(udp::local_port(s));
    assert(udp::send(s, destination, "ping") == 4);
    assert(udp::wait_us(s, 0) == 2);
    udp::close(s);
    print("closed");
}

fn main() {
    let argv = args();
    if argv.len == 2 && argv[1] == "--wait-stop" {
        stop_test();
        return;
    }
    addresses();
    lifecycle();

    var s = udp::Socket {};
    let here = udp::loopback(0);
    assert(udp::open(s, here) == 0);
    exchange(s, false);
    udp::close(s);

    let all = udp::any(0);
    assert(udp::open(s, all) == 0);
    exchange(s, false);
    exchange(s, true);
    udp::close(s);
    print("udp tests passed");
}
