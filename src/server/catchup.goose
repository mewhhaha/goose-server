// Per-peer ordered delivery of a checkpoint followed by every simulation
// turn committed during the transfer. Slow readers never stall other seats.
namespace catchup;

import std;
import server;
import server.lockstep;
import server.transfer;

struct Record {
    number: i64 = 0,
    size: i64 = 0,
    bytes: u8[ordered::MAX_SIZE] = [0; ordered::MAX_SIZE],
}

struct Recent {
    records: Record[:],
    cursor: lockstep::Cursor,
}

fn recent(storage: Record[:], cursor: lockstep::Cursor) -> Recent {
    for &record in storage { record.size = 0; }
    return Recent { storage, cursor };
}

fn append(log: Recent&, turn: const lockstep::Turn&) -> bool {
    const assert lockstep::MAX_BATCH < ordered::MAX_SIZE, "reserve an application type byte";
    if log.records.len == 0 ||
        turn.players > lockstep::MAX_PLAYERS ||
        !lockstep::follows(log.cursor, turn) {
        return false;
    }
    let entry .= log.records[turn.number % log.records.len];
    let size = lockstep::encode(entry.bytes[..], turn);
    if size == 0 { return false; }
    entry.number = turn.number;
    entry.size = size;
    log.cursor.turn = turn.number;
    log.cursor.checksum = turn.after;
    return true;
}

struct Link {
    completed: i64 = 0,
    stream: transfer::Stream = transfer::Stream {},
}

// The checkpoint must represent exactly log.cursor. Keep the bytes immutable
// until done(link.stream). Once the first fragment is queued, a new ID
// would interrupt the receiver. Finish this stream before starting another.
fn start(link: Link&, log: const Recent&, checkpoint: const u8[:]) -> bool {
    if log.cursor.players < 1 || log.cursor.players > lockstep::MAX_PLAYERS { return false; }
    if link.stream.offset > 0 && !transfer::done(link.stream) { return false; }
    var id = link.stream.id + 1;
    if id == 0 { id = 1; }
    let stream = transfer::begin(id, checkpoint);
    if stream.id == 0 || log.records.len == 0 || stream.checksum != log.cursor.checksum {
        return false;
    }
    link = Link { log.cursor.turn, stream };
    return true;
}

enum Status {
    Current,
    Pending,
    Rebase,
    Closed
}

// Current means enqueued, not delivered. Pending means retry later. Rebase
// requires start() at a new checkpoint after exhausting retained history.
// A nonpositive message budget never enqueues fragments or turns.
fn pump(
    link: Link&,
    log: const Recent&,
    checkpoint: const u8[:],
    game: server::Server&,
    player: u32,
    limit: i64 = 8
) -> Status {
    if !game.active(player) { return Status.Closed; }
    if link.stream.id == 0 ||
        link.completed > log.cursor.turn ||
        log.cursor.players < 1 ||
        log.cursor.players > lockstep::MAX_PLAYERS ||
        log.records.len == 0 {
        return Status.Rebase;
    }
    var budget = clamp(limit, 0, ordered::WINDOW);
    if !transfer::done(link.stream) {
        if budget == 0 { return Status.Pending; }
        let written = transfer::pump(link.stream, game, player, checkpoint, budget);
        if written < 0 { return Status.Rebase; }
        if !transfer::done(link.stream) { return Status.Pending; }
        budget -= written;
    }
    while link.completed < log.cursor.turn {
        let next = link.completed + 1;
        let record .= log.records[next % log.records.len];
        if record.size == 0 || record.number != next { return Status.Rebase; }
        if budget == 0 || !game.reliable(player, record.bytes[..record.size]) {
            return Status.Pending;
        }
        budget--;
        link.completed = next;
    }
    return Status.Current;
}
