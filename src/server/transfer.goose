// Bounded checkpoint transfer. Use only the ordered channel. Never split a
// snapshot across multiple UPDATEs, which can supersede each other.
namespace transfer;

import server;
import server.lockstep;
import binary;
import std;

const HEADER: i64 = 20;
const BLOCK: i64 = ordered::MAX_SIZE - HEADER;
const LIMIT: i64 = 16777216;

struct Stream {
    id: u32 = 0,
    size: i64 = 0,
    offset: i64 = 0,
    checksum: u32 = 0,
}

fn begin(id: u32, data: const u8[:]) -> Stream {
    if id == 0 || data.len == 0 || data.len > LIMIT { return Stream {}; }
    return Stream { id: id, size: data.len, checksum: lockstep::checksum(data), .. };
}

fn done(s: const Stream&) -> bool {
    return s.id != 0 && s.offset == s.size;
}

// Pass the same immutable bytes every time. Only advance after enqueue
// succeeds, preserving the cursor on backpressure.
fn encode(s: const Stream&, data: const u8[:], out: u8[:]) -> i64 {
    if s.id == 0 || s.size != data.len || s.offset < 0 || s.offset >= s.size { return 0; }
    let n = min(BLOCK, s.size - s.offset);
    if out.len < HEADER + n { return 0; }
    out[0] = 'G';
    out[1] = 'C';
    out[2] = 1;
    out[3] = 0;
    wire::put32(out, 4, s.id);
    wire::put32(out, 8, s.size as u32);
    wire::put32(out, 12, s.offset as u32);
    wire::put32(out, 16, s.checksum);
    out[HEADER..HEADER + n].copy_from(data[s.offset..s.offset + n]);
    return HEADER + n;
}

fn advance(s: Stream&) {
    s.offset = min(s.size, s.offset + BLOCK);
}

// At most limit messages per service pass. A full window returns the number
// queued so far. Retry next tick. Negative means invalid or no longer active.
fn pump(s: Stream&, game: server::Server&, player: u32, data: const u8[:], limit: i64 = 4) -> i64 {
    if !game.active(player) || s.id == 0 || data.len != s.size || limit < 1 { return -1; }
    var buf: u8[ordered::MAX_SIZE] = [0; ordered::MAX_SIZE];
    var sent: i64 = 0;
    while !done(s) && sent < min(limit, ordered::WINDOW) {
        let n = encode(s, data, buf[..]);
        if n == 0 { return -1; }
        if !game.reliable(player, buf[..n]) { break; }
        advance(s);
        sent++;
    }
    return sent;
}

enum Result {
    Invalid,
    Partial,
    Complete
}

fn fragment(data: const u8[:]) -> bool {
    return data.len > HEADER &&
        data.len <= ordered::MAX_SIZE &&
        data[0] == 'G' &&
        data[1] == 'C' &&
        data[2] == 1 &&
        data[3] == 0;
}

// Reset Stream before receiving the next independent checkpoint. Only
// install the scratch storage when Complete and after game-level validation.
fn receive(s: Stream&, data: const u8[:], storage: u8[:]) -> Result {
    if !fragment(data) { return Result.Invalid; }
    let id = binary::u32le(data, 4);
    let size: i64 = binary::u32le(data, 8);
    let offset: i64 = binary::u32le(data, 12);
    let checksum = binary::u32le(data, 16);
    if id == 0 ||
        size == 0 ||
        size > min(LIMIT, storage.len) ||
        offset != s.offset ||
        offset >= size ||
        data.len != HEADER + min(BLOCK, size - offset) { return Result.Invalid; }
    if s.id == 0 {
        s = Stream { id: id, size: size, checksum: checksum, .. };
    } else if s.id != id || s.size != size || s.checksum != checksum { return Result.Invalid; }
    storage[offset..offset + data.len - HEADER].copy_from(data[HEADER..]);
    advance(s);
    if !done(s) { return Result.Partial; }
    if lockstep::checksum(storage[..size]) != checksum {
        s = Stream {};
        return Result.Invalid;
    }
    return Result.Complete;
}
