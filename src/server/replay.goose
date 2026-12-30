// Append-only turns after one checkpoint. A caller-owned byte slice sets
// the maximum size. Rotate to a new checkpoint before that slice fills.
namespace replay;

import std;
import binary;
import server.lockstep;
import server.wire;

const VERSION: u8 = 1;
const HEADER: i64 = 36;
const MAX_CHECKPOINT: i64 = 16 * 1024 * 1024;
const MAX_BYTES: i64 = 0xffffffff;

struct Journal {
    storage: u8[:],
    len: i64 = 0,
    start: lockstep::Cursor = lockstep::Cursor {},
    cursor: lockstep::Cursor = lockstep::Cursor {},
}

fn bytes(j: const Journal&) -> const u8[:] {
    return j.storage[..j.len];
}

// Update only the header on append. The checkpoint and individual turn
// records have independent checksums, so no rescan of older turns is needed.
fn seal(j: Journal&) {
    wire::put32(j.storage, 24, (j.cursor.turn - j.start.turn) as u32);
    wire::put32(j.storage, 28, j.len as u32);
    wire::put32(j.storage, 32, lockstep::checksum(j.storage[..32]));
}

// game identifies the simulation and its data format. Use a new value when
// the meaning of an order, initial state or simulation rule changes.
fn begin(
    storage: u8[:],
    game: u32,
    players: i64,
    completed_turn: i64,
    checkpoint: const u8[:]
) -> Journal, bool {
    if players < 1 ||
        players > lockstep::MAX_TURN_PLAYERS ||
        completed_turn < 0 ||
        checkpoint.len == 0 ||
        checkpoint.len > MAX_CHECKPOINT ||
        storage.len < HEADER + checkpoint.len {
        return Journal { storage: storage[..0], .. }, false;
    }
    let initial = lockstep::Cursor { players, completed_turn, lockstep::checksum(checkpoint) };
    var j = Journal { storage, HEADER + checkpoint.len, initial, initial };
    storage[HEADER..j.len].move_from(checkpoint);
    storage[0] = 'G';
    storage[1] = 'R';
    storage[2] = VERSION;
    storage[3] = players as u8;
    wire::put32(storage, 4, game);
    lockstep::put_turn(storage, 8, completed_turn);
    wire::put32(storage, 16, checkpoint.len as u32);
    wire::put32(storage, 20, initial.checksum);
    seal(j);
    return j, true;
}

// A failed append leaves even the previous header intact. The game can
// save the segment and try the same turn after rotating to a new checkpoint.
fn append(j: Journal&, t: const lockstep::Turn&) -> bool {
    let limit = min(MAX_BYTES, j.storage.len);
    if j.len < HEADER || j.len > limit - 2 || !lockstep::follows(j.cursor, t) { return false; }
    let at = j.len;
    // Encode checks every command and the destination size before writing.
    let n = lockstep::encode(j.storage[at + 2..limit], t);
    if n == 0 { return false; }
    j.storage[at] = n as! u8;
    j.storage[at + 1] = (n >> 8) as u8;
    j.len += 2 + n;
    j.cursor.turn = t.number;
    j.cursor.checksum = t.after;
    seal(j);
    return true;
}

// The reader borrows immutable bytes. start identifies the checkpoint,
// end identifies the state after the final recorded turn, and cursor is
// the position in the file. Verify simulation separately on a local cursor.
struct Reader {
    checkpoint: const u8[:],
    records: const u8[:],
    start: lockstep::Cursor = lockstep::Cursor {},
    end: lockstep::Cursor = lockstep::Cursor {},
    cursor: lockstep::Cursor = lockstep::Cursor {},
    at: i64 = 0,
}

// False at the end. A failed read does not advance or modify out.
fn next(r: Reader&, out: lockstep::Turn&) -> bool {
    if !binary::range_ok(r.records, r.at, 2) { return false; }
    let size: i64 = binary::u16le(r.records, r.at);
    let at = r.at + 2;
    if size > r.records.len - at { return false; }
    var t = lockstep::Turn {};
    if !lockstep::decode(r.records[at..at + size], t) || !lockstep::follows(r.cursor, t) {
        return false;
    }
    r.at = at + size;
    r.cursor.turn = t.number;
    r.cursor.checksum = t.after;
    out = t;
    return true;
}

// Validate the complete segment before exposing the first turn. This also
// detects a file cut off exactly at a valid record boundary.
fn open(data: const u8[:], game: u32) -> Reader, bool {
    let bad = Reader { checkpoint: data[..0], records: data[..0], .. };
    if data.len < HEADER || data.len > MAX_BYTES { return bad, false; }
    if data[0] != 'G' ||
        data[1] != 'R' ||
        data[2] != VERSION ||
        binary::u32le(data, 4) != game ||
        binary::u32le(data, 28) != data.len ||
        binary::u32le(data, 32) != lockstep::checksum(data[..32]) {
        return bad, false;
    }
    let players: i64 = data[3];
    let completed = binary::u64le(data, 8) as! i64;
    let size: i64 = binary::u32le(data, 16);
    let count: i64 = binary::u32le(data, 24);
    if players < 1 ||
        players > lockstep::MAX_TURN_PLAYERS ||
        completed < 0 ||
        size == 0 ||
        size > MAX_CHECKPOINT ||
        size > data.len - HEADER {
        return bad, false;
    }
    let checkpoint = data[HEADER..HEADER + size];
    let records = data[HEADER + size..];
    let minimum = 2 + lockstep::BATCH_HEADER + players + lockstep::TRAILER;
    if count > records.len / minimum { return bad, false; }
    let initial = lockstep::Cursor { players, completed, binary::u32le(data, 20) };
    if lockstep::checksum(checkpoint) != initial.checksum { return bad, false; }
    var r = Reader { checkpoint: checkpoint, records: records, start: initial, cursor: initial, .. };
    var t = lockstep::Turn {};
    for _i in count {
        if !next(r, t) { return bad, false; }
    }
    if r.at != records.len { return bad, false; }
    r.end = r.cursor;
    r.cursor = initial;
    r.at = 0;
    return r, true;
}

// Resume from an already verified local state. Even at an in-range turn,
// reject a checksum mismatch. No simulation or state restoration is implicit.
fn seek(r: Reader&, local: const lockstep::Cursor&) -> bool {
    if r.start.players < 1 ||
        local.players != r.start.players ||
        local.turn < r.start.turn ||
        local.turn > r.end.turn { return false; }
    var candidate = r;
    if local.turn < candidate.cursor.turn {
        candidate.cursor = r.start;
        candidate.at = 0;
    }
    var t = lockstep::Turn {};
    for _i in local.turn - candidate.cursor.turn {
        if !next(candidate, t) { return false; }
    }
    if candidate.cursor != local { return false; }
    r.cursor = candidate.cursor;
    r.at = candidate.at;
    return true;
}

// Continue appending to a saved prefix after validation. The surrounding
// game must also restore and verify the corresponding world before appending.
fn reopen(storage: u8[:], used: i64, game: u32) -> Journal, bool {
    let bad = Journal { storage: storage[..0], .. };
    if used < HEADER || used > storage.len { return bad, false; }
    let r, ok = open(storage[..used], game);
    if !ok { return bad, false; }
    return Journal { storage, used, r.start, r.end }, true;
}
