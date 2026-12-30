// Nonblocking UDP for the goose-to-wasm Linux host. All negative results
// are Linux errno values. Socket owns its descriptors. Close only the owner.
namespace udp;

import std;
import binary;
import linux;
import server.address;

extern fn server_watch_stop() -> i64;
extern fn server_unwatch_stop(fd: i64);
extern fn server_send_batch(rows: const u8[:], fd: i64) -> i64;

// Linux sockaddr_in and sockaddr_in6 on x64 and arm64. Family and scope
// are little-endian. Port and address are in network byte order.
fn encode(a: const Address&, v4: bool, raw: u8[28]&) -> i64 {
    raw = [0; 28]; // Clear padding and IPv6 flow information on reuse.
    raw[0] = if v4 { 2 } else { 10 };
    raw[2] = (a.port >> 8) as! u8;
    raw[3] = a.port as! u8;
    if v4 {
        raw[4..8].move_from(a.ip[12..]);
        return 16;
    }
    raw[8..24].move_from(a.ip[..]);
    for i in 4 {
        raw[24 + i] = (a.scope >> (i * 8)) as! u8;
    }
    return 28;
}

fn decode(raw: const u8[28]&, size: i64, a: Address&) -> bool {
    let port = binary::u16be(raw[..], 2);
    if size == 16 && raw[0] == 2 && raw[1] == 0 {
        a = ipv4(raw[4], raw[5], raw[6], raw[7], port);
        return true;
    }
    if size != 28 || raw[0] != 10 || raw[1] != 0 { return false; }
    a.ip[..].move_from(raw[8..24]);
    a.port = port;
    a.scope = binary::u32le(raw[..], 24);
    return true;
}

struct Socket {
    fd: i32 = -1,
    stop_fd: i32 = -1,
    port: u16 = 0,
    v4: bool = false,
}

// A port of zero asks the kernel for an available port. Use local_port
// after a successful open. Failure leaves the previous socket untouched.
fn open(s: Socket&, bind_to: const Address&) -> i64 {
    if s.fd >= 0 { return -16; } // EBUSY
    let v4 = mapped(bind_to);
    if v4 && bind_to.scope != 0 { return -22; }
    let fd = linux::socket(if v4 { linux::INET } else { linux::INET6 }, linux::DATAGRAM) as! i32;
    if fd < 0 { return fd; }
    defer {
        if s.fd < 0 { let _ = linux::close(fd); }
    }
    if !v4 {
        let rc = linux::set_option(fd, 41, 26, 0); // IPPROTO_IPV6, IPV6_V6ONLY
        if rc < 0 { return rc; }
    }
    var raw: u8[28] = [0; 28];
    let size = encode(bind_to, v4, raw);
    let rc = linux::bind(fd, raw[..size]);
    if rc < 0 { return rc; }
    let n = linux::local_address(fd, raw[..]);
    if n < 0 { return n; }
    if n != size { return -5; }
    s = Socket { fd: fd, port: binary::u16be(raw[..], 2), v4: v4 };
    return 0;
}

fn local_port(s: Socket) -> u16 {
    s.port
}

// Request room for synchronized input and snapshot bursts. The kernel may
// cap either size at the host's configured maximum.
fn reserve_buffers(s: Socket, bytes: i32 = 1048576) {
    let _ = linux::set_option(s.fd, 1, 8, bytes); // SO_RCVBUF
    let _ = linux::set_option(s.fd, 1, 7, bytes); // SO_SNDBUF
}

// Opt in to process-wide SIGINT/SIGTERM handling. Only one socket may own
// the watcher. Signals stay pending until close, so a stop cannot be missed.
fn watch_stop(s: Socket&) -> i64 {
    if s.fd < 0 { return -9; } // EBADF
    if s.stop_fd >= 0 { return 0; }
    let fd = server_watch_stop();
    if fd < 0 { return fd; }
    s.stop_fd = fd as! i32;
    return 0;
}

fn close(s: Socket&) {
    if s.fd >= 0 { let _ = linux::close(s.fd); }
    if s.stop_fd >= 0 { server_unwatch_stop(s.stop_fd); }
    s = Socket {};
}

// Poll with us == 0, or wait indefinitely with us < 0. Return 0 on timeout,
// 1 for a packet, 2 for shutdown (takes precedence), or a negative errno.
fn wait_us(s: Socket, us: i64) -> i64 {
    if s.fd < 0 { return -9; }
    let fds: i32[2] = [s.fd, s.stop_fd];
    let ready = linux::wait_us(fds[..], linux::READABLE, us);
    if ready < 0 { return ready; }
    if (ready & 2) != 0 { return 2; }
    return ready;
}

// Returns the full datagram length, even when only a prefix fit. Reject
// n > buf.len before slicing. EAGAIN (-11) means no packet is queued.
fn receive(s: Socket, buf: u8[:], from: Address&) -> i64 {
    if s.fd < 0 { return -9; }
    var raw: u8[28] = [0; 28];
    let n, size = linux::receive_from(s.fd, buf, raw[..], 32); // MSG_TRUNC
    if n < 0 { return n; }
    if !decode(raw, size, from) { return -97; } // EAFNOSUPPORT
    return n;
}

fn send(s: Socket, to: const Address&, data: const u8[:]) -> i64 {
    if s.fd < 0 { return -9; }
    if to.port == 0 || (to.scope != 0 && mapped(to)) { return -22; }
    if s.v4 && !mapped(to) { return -97; }
    var raw: u8[28] = [0; 28];
    let size = encode(to, s.v4, raw);
    return linux::send_to(s.fd, raw[..size], data);
}
