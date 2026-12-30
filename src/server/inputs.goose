// Fixed-rate action input. A packet repeats two prior moves so one or two
// lost updates can be reconstructed without waiting for a round trip.
namespace inputs;

import std;
import binary;
import server.wire;

const VERSION: u8 = 1;
const MOVE_SIZE: i64 = 8;
const COPIES: i64 = 3;
const HEADER: i64 = 16;
const MAX_PACKET: i64 = HEADER + COPIES * MOVE_SIZE;
const CAPACITY: i64 = 8;
const HOLD_TICKS: i64 = 2;

struct Move {
    dx: i64 = 0,
    dy: i64 = 0,
    jump: bool = false,
    fire: bool = false,
    aim_x: i64 = 1,
    aim_y: i64 = 0,
    aim_z: i64 = 0,
}

fn valid(m: Move) -> bool {
    return m.dx >= -1 &&
        m.dx <= 1 &&
        m.dy >= -1 &&
        m.dy <= 1 &&
        m.aim_x >= -32767 &&
        m.aim_x <= 32767 &&
        m.aim_y >= -32767 &&
        m.aim_y <= 32767 &&
        m.aim_z >= -32767 &&
        m.aim_z <= 32767 &&
        (m.aim_x != 0 || m.aim_y != 0 || m.aim_z != 0);
}

// X and Y are two-bit values offset by one. Only the low two button bits
// are defined. The aim vector consists of three little-endian i16s.
fn encode_move(out: u8[:], m: Move) -> bool {
    if out.len < MOVE_SIZE || !valid(m) { return false; }
    out[0] = ((m.dx + 1) | ((m.dy + 1) << 2)) as u8;
    out[1] = 0;
    if m.jump { out[1] |= 1; }
    if m.fire { out[1] |= 2; }
    let aim: i64[3] = [m.aim_x, m.aim_y, m.aim_z];
    for component, i in aim {
        out[2 + 2 * i] = component as! u8;
        out[3 + 2 * i] = (component >> 8) as! u8;
    }
    return true;
}

fn decode_move(data: const u8[:]) -> Move, bool {
    if data.len != MOVE_SIZE || data[0] > 15 || data[1] > 3 { return Move {}, false; }
    let axes: i64 = data[0];
    let m = Move {
        dx: (axes & 3) - 1,
        dy: (axes >> 2) - 1,
        jump: (data[1] & 1) != 0,
        fire: (data[1] & 2) != 0,
        aim_x: binary::u16le(data, 2) as! i16,
        aim_y: binary::u16le(data, 4) as! i16,
        aim_z: binary::u16le(data, 6) as! i16,
    };
    if !valid(m) { return Move {}, false; }
    return m, true;
}

struct Sender {
    newest: u32 = 0,
    count: i64 = 0,
    data: u8[MOVE_SIZE][COPIES] = [[0; MOVE_SIZE]; COPIES],
}

// Push once per client simulation tick. The first sequence is 1, and
// zero is valid after wrap. Invalid local moves leave the sender unchanged.
fn push(tx: Sender&, m: Move) -> u32 {
    var bytes: u8[MOVE_SIZE] = [0; MOVE_SIZE];
    if !encode_move(bytes[..], m) { return tx.newest; }
    if tx.count == COPIES {
        for i in COPIES - 1 { tx.data[i] = tx.data[i + 1]; }
    } else {
        tx.count++;
    }
    tx.data[tx.count - 1] = bytes;
    tx.newest++;
    return tx.newest;
}

// GI, version, count, newest sequence, last installed snapshot (-1 for
// none), then oldest to newest moves. Failed encoding writes nothing.
fn encode(tx: const Sender&, out: u8[:], snapshot_ack: i64 = -1) -> i64 {
    if tx.count < 1 || tx.count > COPIES || snapshot_ack < -1 { return 0; }
    let n = HEADER + tx.count * MOVE_SIZE;
    if n > out.len { return 0; }
    out[0] = 'G';
    out[1] = 'I';
    out[2] = VERSION;
    out[3] = tx.count as u8;
    wire::put32(out, 4, tx.newest);
    wire::put32(out, 8, snapshot_ack as! u32);
    wire::put32(out, 12, (snapshot_ack >> 32) as! u32);
    for i in tx.count {
        let at = HEADER + i * MOVE_SIZE;
        out[at..at + MOVE_SIZE].copy_from(tx.data[i][..]);
    }
    return n;
}

struct Entry {
    used: bool = false,
    sequence: u32 = 0,
    move: Move = Move {},
}

// One per player. Read snapshot_ack after a successful receive. Publish
// processed as an input confirmation only when ready is true.
struct Queue {
    snapshot_ack: i64 = -1,
    processed: u32 = 0,
    ready: bool = false,
    received: bool = false,
    newest: u32 = 0,
    next: u32 = 0,
    delay: i64 = 0,
    missing: i64 = 0,
    last: Move = Move {},
    slots: Entry[CAPACITY] = [Entry {}; CAPACITY],
}

// First accepted copy of a sequence wins. Reject stale or ambiguous serial
// numbers and validate the entire packet before updating any queue state.
fn receive(q: Queue&, data: const u8[:]) -> bool {
    if data.len < HEADER || data.len > MAX_PACKET { return false; }
    if data[0] != 'G' || data[1] != 'I' || data[2] != VERSION { return false; }
    let count: i64 = data[3];
    if count < 1 || count > COPIES || data.len != HEADER + count * MOVE_SIZE { return false; }
    let newest = binary::u32le(data, 4);
    let delta = newest - q.newest;
    if q.received && (delta == 0 || delta >= 0x80000000) { return false; }
    let ack = binary::u64le(data, 8) as! i64;
    if ack < -1 { return false; }
    var decoded: Move[COPIES] = [Move {}; COPIES];
    for i in count {
        let at = HEADER + i * MOVE_SIZE;
        let m, ok = decode_move(data[at..at + MOVE_SIZE]);
        if !ok { return false; }
        decoded[i] = m;
    }

    let first = newest - ((count - 1) as u32);
    if !q.received {
        q.next = first;
        q.delay = COPIES - count;
    } else if newest - q.next >= CAPACITY ||
        delta > count + HOLD_TICKS ||
        q.missing > HOLD_TICKS {
        // A substantial gap or backlog makes delayed actions misleading.
        // Resume at the freshest move. Never replay a burst to catch up.
        q.next = newest;
        q.delay = 0;
        q.slots = [Entry {}; CAPACITY];
    } else if q.delay > 0 {
        let ahead: i64 = newest - q.next;
        q.delay = min(q.delay, max(0, COPIES - 1 - ahead));
    }
    for i in count {
        let sequence = first + (i as u32);
        if sequence - q.next >= CAPACITY { continue; }
        let entry .= q.slots[sequence % CAPACITY];
        if entry.used && entry.sequence == sequence { continue; }
        entry = Entry { true, sequence, decoded[i] };
    }
    q.newest = newest;
    q.received = true;
    q.snapshot_ack = ack;
    return true;
}

// Call exactly once per server tick. Advance at most one buffered command.
// A known hole is retired. During silence never acknowledge unseen future
// sequence numbers. Brief gaps keep the last direction but release buttons.
fn consume(q: Queue&) -> Move {
    if !q.received { return Move {}; }
    if q.delay > 0 {
        q.delay--;
        return Move {};
    }
    if q.newest - q.next < CAPACITY {
        let sequence = q.next;
        q.next++;
        let entry .= q.slots[sequence % CAPACITY];
        if entry.used && entry.sequence == sequence {
            entry.used = false;
            q.ready = true;
            q.processed = sequence;
            q.last = entry.move;
            q.missing = 0;
            return q.last;
        }
        if q.ready { q.processed = sequence; }
    }
    q.missing = min(HOLD_TICKS + 1, q.missing + 1);
    var fallback = q.last;
    fallback.fire = false;
    fallback.jump = false;
    if q.missing > HOLD_TICKS {
        fallback.dx = 0;
        fallback.dy = 0;
    }
    return fallback;
}

// Optionally retire excess queued movement before consuming the next tick.
// Preserve button transitions, including a one-tick fire or jump. This is a
// target backlog, not a hard deadline. Older changes to direction or held
// aim can be missed. Never perform extra simulation steps to drain a queue.
fn trim(q: Queue&, target: i64) -> i64 {
    if !q.received || target < 0 || target >= CAPACITY { return 0; }
    var ahead: i64 = q.newest - q.next;
    if ahead >= CAPACITY { return 0; }
    q.delay = min(q.delay, max(0, target - ahead));
    let held = q.ready && q.missing == 0;
    var n: i64 = 0;
    while ahead > target {
        let entry .= q.slots[q.next % CAPACITY];
        // A missing successor must fall back to the last actual move.
        // Never skip an explicit stop just before a hole.
        let next .= q.slots[(q.next + 1) % CAPACITY];
        if !next.used ||
            next.sequence != q.next + 1 ||
            !entry.used ||
            entry.sequence != q.next ||
            entry.move.fire != (held && q.last.fire) ||
            entry.move.jump != (held && q.last.jump) { break; }
        entry.used = false;
        q.next++;
        n++;
        ahead--;
    }
    return n;
}
