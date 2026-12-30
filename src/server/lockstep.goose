// Canonical, fixed-size game orders. A turn is a logical simulation step,
// independent of packet arrival order or time on the host's clock.
namespace lockstep;

import std;
import binary;
import server.wire;

// Coordinator rows and ordered batches have a smaller bound than local
// turn records. Snapshot-based games journal more seats without sending
// those records through the reliable message window.
const MAX_PLAYERS: i64 = 16;
const MAX_TURN_PLAYERS: i64 = 64;
const MAX_COMMAND: i64 = 16;
const WINDOW: i64 = 32;
const MAX_TURN: i64 = 0x7fffffffffffffff;
const VERSION: u8 = 1;

// FNV-1a over the game's canonical bytes. This detects accidental divergence
// during play and replay. It cannot authenticate a sender or a save file.
fn checksum(data: const u8[:]) -> u32 {
    var value: u32 = 2166136261;
    for byte in data {
        value ^= byte;
        value *= 16777619;
    }
    return value;
}

struct Command {
    number: i64 = 0,
    sequence: u32 = 0,
    data: u8[..MAX_COMMAND] = [],
}

struct Turn {
    players: i64 = 0,
    number: i64 = 0,
    before: u32 = 0,
    after: u32 = 0,
    commands: Command[MAX_TURN_PLAYERS] = [Command {}; MAX_TURN_PLAYERS],
}

struct Coordinator {
    players: i64 = 0,
    turn: i64 = 0,
    queued: Command[MAX_PLAYERS][WINDOW] = [[Command {}; MAX_PLAYERS]; WINDOW],
}

struct Cursor {
    players: i64 = 0,
    turn: i64 = 0,
    checksum: u32 = 0,
}

// Turn zero describes an initial snapshot. A saved game may start later.
// The caller supplies simulation time. Never derive step order from a clock.
fn start(c: Coordinator&, players: i64, completed_turn: i64 = 0) -> bool {
    if players < 1 || players > MAX_PLAYERS || completed_turn < 0 { return false; }
    c = Coordinator { players: players, turn: completed_turn, .. };
    return true;
}

// The sequence is a revision within one slot and turn. Use a total order,
// even if an endpoint submits different orders under the same revision.
// Highest revision wins, then lexicographically smallest bytes.
fn preferred(sequence: u32, data: const u8[:], old: const Command&) -> bool {
    if old.data.len == 0 { return true; }
    if sequence != old.sequence { return sequence > old.sequence; }
    for i in min(data.len, old.data.len) {
        if data[i] != old.data[i] { return data[i] < old.data[i]; }
    }
    return data.len < old.data.len;
}

// True if this order is now the selected order. A later submission can
// replace it until advance(). Slot comes from the authenticated session.
fn submit(c: Coordinator&, slot: i64, number: i64, sequence: u32, data: const u8[:]) -> bool {
    if slot < 0 || slot >= c.players || c.players > MAX_PLAYERS { return false; }
    if number <= c.turn || number - c.turn > WINDOW { return false; }
    if data.len == 0 || data.len > MAX_COMMAND { return false; }
    let old .= c.queued[number % WINDOW][slot];
    if !preferred(sequence, data, old) { return false; }
    var order = Command { number: number, sequence: sequence, .. };
    order.data.append(data);
    old = order;
    return true;
}

// Append an ordered, deferrable intent such as movement. Preserve the order
// of one seat's reliable stream even if its scheduling lead changes. Each
// call is one distinct intent. Never replace a pending order or reopen a
// committed turn. For actions that require an exact deadline use submit.
// Returns the actual turn, or zero when it cannot fit within both limits.
fn schedule(
    c: Coordinator&,
    slot: i64,
    requested: i64,
    sequence: u32,
    data: const u8[:],
    slack: i64
) -> i64 {
    if slot < 0 ||
        slot >= c.players ||
        c.players > MAX_PLAYERS ||
        c.turn < 0 ||
        c.turn == MAX_TURN ||
        requested < 1 ||
        slack < 0 ||
        slack > WINDOW { return 0; }
    var number = max(c.turn + 1, requested);
    for &row in c.queued {
        let prior .= row[slot];
        if prior.data.len == 0 || prior.number < number { continue; }
        if prior.number == MAX_TURN { return 0; }
        number = prior.number + 1;
    }
    if number - requested > slack || !submit(c, slot, number, sequence, data) { return 0; }
    return number;
}

// Call on a change of slot ownership. Temporary disconnects can instead
// retain orders already accepted for that player.
fn discard(c: Coordinator&, slot: i64) -> i64 {
    if slot < 0 || slot >= c.players || c.players > MAX_PLAYERS { return 0; }
    var count: i64 = 0;
    for &row in c.queued {
        if row[slot].data.len == 0 { continue; }
        row[slot] = Command {};
        count++;
    }
    return count;
}

// Number of missing orders in the next turn. No next turn returns -1.
fn missing(c: const Coordinator&) -> i64 {
    if c.players < 1 || c.players > MAX_PLAYERS || c.turn == MAX_TURN { return -1; }
    let row .= c.queued[(c.turn + 1) % WINDOW];
    var count: i64 = 0;
    for i in c.players {
        if row[i].data.len == 0 { count++; }
    }
    return count;
}

// Finalize exactly one turn. With require_all, an incomplete turn stays
// open. At the deadline call without require_all to fill gaps with no-ops.
// Set t.after after applying the commands in ascending slot order.
fn advance(c: Coordinator&, t: Turn&, before: u32, require_all: bool = false) -> bool {
    let count = missing(c);
    if count < 0 || (require_all && count > 0) { return false; }
    c.turn++;
    let row .= c.queued[c.turn % WINDOW];
    t = Turn { players: c.players, number: c.turn, before: before, .. };
    t.commands[..c.players].copy_from(row[..c.players]);
    row = [Command {}; MAX_PLAYERS];
    return true;
}

// A GC order has a 16-byte header. The server resolves the sending slot,
// so no player identity travels in an order.
const COMMAND_HEADER: i64 = 16;
const MAX_COMMAND_BYTES: i64 = COMMAND_HEADER + MAX_COMMAND;
const BATCH_HEADER: i64 = 20;
const TRAILER: i64 = 4;
const MAX_BATCH: i64 = BATCH_HEADER + MAX_PLAYERS * (5 + MAX_COMMAND) + TRAILER;
const MAX_TURN_BYTES: i64 = BATCH_HEADER + MAX_TURN_PLAYERS * (5 + MAX_COMMAND) + TRAILER;

fn put_turn(out: u8[:], at: i64, number: i64) {
    wire::put32(out, at, number as! u32);
    wire::put32(out, at + 4, (number >> 32) as! u32);
}

fn encode_command(out: u8[:], number: i64, sequence: u32, data: const u8[:]) -> i64 {
    if number <= 0 || data.len == 0 || data.len > MAX_COMMAND { return 0; }
    let size = COMMAND_HEADER + data.len;
    if out.len < size { return 0; }
    out[0] = 'G';
    out[1] = 'C';
    out[2] = VERSION;
    out[3] = data.len as u8;
    put_turn(out, 4, number);
    wire::put32(out, 12, sequence);
    out[COMMAND_HEADER..size].copy_from(data);
    return size;
}

fn decode_command(data: const u8[:], out: Command&) -> bool {
    if data.len <= COMMAND_HEADER || data.len > MAX_COMMAND_BYTES { return false; }
    if data[0] != 'G' || data[1] != 'C' || data[2] != VERSION { return false; }
    if data[3] != data.len - COMMAND_HEADER { return false; }
    let number = binary::u64le(data, 4) as! i64;
    if number <= 0 { return false; }
    var order = Command { number: number, sequence: binary::u32le(data, 12), .. };
    order.data.append(data[COMMAND_HEADER..]);
    out = order;
    return true;
}

// A GT batch has exactly one entry per slot. The position is the slot id.
// Missing slots use one zero byte. No native struct padding is serialized.
fn encoded_size(t: const Turn&) -> i64 {
    if t.players < 1 || t.players > MAX_TURN_PLAYERS || t.number < 1 { return 0; }
    var n = BATCH_HEADER + t.players + TRAILER;
    for &order, i in t.commands {
        if order.data.len == 0 {
            if order.number != 0 || order.sequence != 0 { return 0; }
        } else {
            if i >= t.players || order.number != t.number { return 0; }
            n += 4 + order.data.len;
        }
    }
    return n;
}

fn encode(out: u8[:], t: const Turn&) -> i64 {
    const assert MAX_TURN_BYTES <= 0xffff, "journal lengths use two bytes";
    let size = encoded_size(t);
    if size == 0 || size > out.len { return 0; }
    out[0] = 'G';
    out[1] = 'T';
    out[2] = VERSION;
    out[3] = t.players as u8;
    put_turn(out, 4, t.number);
    wire::put32(out, 12, t.before);
    wire::put32(out, 16, t.after);
    var at = BATCH_HEADER;
    for i in t.players {
        let order .= t.commands[i];
        let n = order.data.len;
        out[at] = n as u8;
        at++;
        if n == 0 { continue; }
        wire::put32(out, at, order.sequence);
        at += 4;
        out[at..at + n].copy_from(order.data[..]);
        at += n;
    }
    wire::put32(out, at, checksum(out[..at]));
    return size;
}

// A failed decode leaves out untouched. Check every variable-length field
// before slicing, even if the caller supplied a matching checksum.
fn decode(data: const u8[:], out: Turn&) -> bool {
    if data.len < BATCH_HEADER + 1 + TRAILER || data.len > MAX_TURN_BYTES { return false; }
    if data[0] != 'G' || data[1] != 'T' || data[2] != VERSION { return false; }
    let end = data.len - TRAILER;
    if binary::u32le(data, end) != checksum(data[..end]) { return false; }
    let players: i64 = data[3];
    let number = binary::u64le(data, 4) as! i64;
    if players < 1 || players > MAX_TURN_PLAYERS || number < 1 { return false; }
    var t = Turn {
        players: players,
        number: number,
        before: binary::u32le(data, 12),
        after: binary::u32le(data, 16),
        ..
    };
    var at = BATCH_HEADER;
    for i in players {
        if at >= end { return false; }
        let n: i64 = data[at];
        at++;
        if n == 0 { continue; }
        if n > MAX_COMMAND || 4 + n > end - at { return false; }
        let order .= t.commands[i];
        order.number = number;
        order.sequence = binary::u32le(data, at);
        at += 4;
        order.data.append(data[at..at + n]);
        at += n;
    }
    if at != end { return false; }
    out = t;
    return true;
}

// Check continuity only. Pair with encode or decode to validate the
// commands once when writing or reading a record.
fn follows(c: const Cursor&, t: const Turn&) -> bool {
    return c.turn >= 0 &&
        c.turn < MAX_TURN &&
        t.number == c.turn + 1 &&
        t.players == c.players &&
        t.before == c.checksum;
}

// Check the starting state before running any game logic. Commit only
// after comparing the local post-step checksum with the server's.
fn expected(c: const Cursor&, t: const Turn&) -> bool {
    return follows(c, t) && encoded_size(t) > 0;
}

fn verify(c: Cursor&, t: const Turn&, local: u32) -> bool {
    if !expected(c, t) || t.after != local { return false; }
    c.turn = t.number;
    c.checksum = local;
    return true;
}

// For small value-only worlds, run the game's step on a private copy.
// F receives (candidate&, const Turn&) and returns (checksum, success).
// A failure leaves both the world and cursor at the last verified turn.
// Slices and references would alias the original world. Use expected()
// and verify() with your own scratch storage for those games.
fn apply<T, F>(c: Cursor&, t: const Turn&, world: T&) -> bool {
    if !expected(c, t) { return false; }
    var candidate = world;
    let local, ok = F(&candidate, &t);
    if !ok || !verify(c, t, local) { return false; }
    world = candidate;
    return true;
}
