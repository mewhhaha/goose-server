// Fixed-width, little-endian UDP framing shared by clients and servers.
// Validate the whole datagram before inspecting its body or changing state.
namespace wire;

import binary;
import server.ordered;

const VERSION: u8 = 1;
const HEADER: i64 = 32;
const MTU: i64 = 1200;
const MAX_UPDATE: i64 = MTU - HEADER;
const MAX_TICKET: i64 = 256;

const HELLO: u8 = 1;
const CHALLENGE: u8 = 2;
const JOIN: u8 = 3;
const WELCOME: u8 = 4;
const REFUSE: u8 = 5;
const UPDATE: u8 = 6;
const MESSAGE: u8 = 7;
const ACK: u8 = 8;
const PING: u8 = 9;
const PONG: u8 = 10;
const BYE: u8 = 11;

const QUIT: u32 = 1;
const TIMEOUT: u32 = 2;
const UNDELIVERED: u32 = 3;
const SHUTDOWN: u32 = 4;
const KICKED: u32 = 5;
const FULL: u32 = 6;
const DENIED: u32 = 7;

struct Header {
    kind: u8 = 0,
    player: u32 = 0,
    token: u8[16] = [0; 16],
    sequence: u32 = 0,
    tick: u32 = 0,
}

fn empty_token(token: const u8[16]&) -> bool {
    return (binary::u64le(token[..], 0) | binary::u64le(token[..], 8)) == 0;
}

fn same_token(a: const u8[16]&, b: const u8[16]&) -> bool {
    let lo = binary::u64le(a[..], 0) ^ binary::u64le(b[..], 0);
    let hi = binary::u64le(a[..], 8) ^ binary::u64le(b[..], 8);
    return (lo | hi) == 0;
}

// During the first three steps, sequence and tick carry the client's nonce.
fn valid(h: const Header&, size: i64) -> bool {
    if size < 0 || size > MAX_UPDATE { return false; }
    if (h.kind == HELLO) != empty_token(h.token) { return false; }
    if h.player == 0 {
        if h.kind == REFUSE {
            return size == 0 && h.tick == 0 && (h.sequence == FULL || h.sequence == DENIED);
        }
        if (h.sequence | h.tick) == 0 { return false; }
        if h.kind == JOIN { return size <= MAX_TICKET; }
        return size == 0 && (h.kind == HELLO || h.kind == CHALLENGE);
    }
    if h.kind == UPDATE { return size > 0; }
    if h.kind == MESSAGE {
        return size > 0 && size <= ordered::MAX_SIZE && h.tick == 0;
    }
    if size != 0 { return false; }
    if h.kind == WELCOME {
        return h.sequence >= 1 && h.sequence <= 1000;
    }
    if h.kind == ACK { return h.tick == 0; }
    if h.kind == BYE {
        return h.tick == 0 && h.sequence >= QUIT && h.sequence <= KICKED;
    }
    return h.kind == PING || h.kind == PONG;
}

fn decode(data: const u8[:], out: Header&) -> bool {
    if data.len < HEADER || data.len > MTU { return false; }
    if data[0] != 'G' || data[1] != 'S' || data[2] != VERSION { return false; }
    var h = Header {
        kind: data[3],
        player: binary::u32le(data, 4),
        sequence: binary::u32le(data, 24),
        tick: binary::u32le(data, 28),
        ..
    };
    h.token[..].copy_from(data[8..24]);
    if !valid(h, data.len - HEADER) { return false; }
    out = h;
    return true;
}

fn put32(out: u8[:], at: i64, v: u32) {
    out[at] = v as! u8;
    out[at + 1] = (v >> 8) as! u8;
    out[at + 2] = (v >> 16) as! u8;
    out[at + 3] = (v >> 24) as! u8;
}

// Return 0 without writing anything if the frame will not fit or is invalid.
fn encode(out: u8[:], h: const Header&, data: const u8[:] = []) -> i64 {
    if !valid(h, data.len) || out.len < HEADER + data.len { return 0; }
    out[0] = 'G';
    out[1] = 'S';
    out[2] = VERSION;
    out[3] = h.kind;
    put32(out, 4, h.player);
    out[8..24].copy_from(h.token[..]);
    put32(out, 24, h.sequence);
    put32(out, 28, h.tick);
    out[HEADER..HEADER + data.len].copy_from(data);
    return HEADER + data.len;
}
