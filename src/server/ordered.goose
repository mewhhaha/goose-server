// One selective-repeat channel per direction. Each ACK covers just one
// sequence number. Only the missing messages are sent again.
namespace ordered;

import std;

const WINDOW: i64 = 16;
const MAX_SIZE: i64 = 512;
const MAX_ATTEMPTS: i64 = 8;
const MAX_RETRY_US: i64 = 2000000;

// Keep the frequently scanned deadlines together, away from payload bytes.
struct Flight {
    seq: u32 = 0,
    attempts: i32 = -1, // -1 free, 0 queued, positive awaiting ACK
    deadline_us: i64 = 0,
}

struct Sender {
    next: u32 = 0,
    count: i64 = 0,
    flights: Flight[WINDOW] = [Flight {}; WINDOW],
    data: u8[..MAX_SIZE][WINDOW] = [[]; WINDOW],
}

struct Receiver {
    next: u32 = 0,
    data: u8[..MAX_SIZE][WINDOW] = [[]; WINDOW],
}

fn index(seq: u32) -> i64 {
    // The slot mapping must repeat every WINDOW numbers across u32 wrap.
    const assert(WINDOW & (WINDOW - 1)) == 0, "WINDOW must be a power of two";
    return seq & (WINDOW - 1);
}

// The next slot cannot be reused until its old message was acknowledged.
// This bounds the span even if later ACKs have reduced the pending count.
fn enqueue(tx: Sender&, data: const u8[:]) -> bool {
    if data.len == 0 || data.len > MAX_SIZE { return false; }
    let slot = index(tx.next);
    if tx.flights[slot].attempts >= 0 { return false; }
    tx.data[slot].append(data);
    tx.flights[slot] = Flight { seq: tx.next, attempts: 0, .. };
    tx.next++;
    tx.count++;
    return true;
}

fn pending(tx: const Sender&) -> i64 {
    tx.count
}

fn acknowledge(tx: Sender&, seq: u32) -> bool {
    let slot = index(seq);
    let flight .= tx.flights[slot];
    if flight.attempts <= 0 || flight.seq != seq { return false; }
    flight.attempts = -1;
    tx.data[slot].clear();
    tx.count--;
    return true;
}

// Oldest eligible slot, -1 if none, -2 if a message exhausted its final
// retry interval. On -2 close the channel, since skipping a message would
// leave an unfillable gap at the receiver.
fn due(tx: const Sender&, now_us: i64) -> i64 {
    if tx.count == 0 { return -1; }
    let start = index(tx.next);
    for i in WINDOW {
        let slot = (start + i) & (WINDOW - 1);
        let flight .= tx.flights[slot];
        if flight.attempts < 0 { continue; }
        if flight.attempts == 0 { return slot; }
        if now_us >= flight.deadline_us {
            if flight.attempts >= MAX_ATTEMPTS { return -2; }
            return slot;
        }
    }
    return -1;
}

// These operations take the nonnegative slot returned by due().
fn sequence(tx: const Sender&, slot: i64) -> u32 {
    tx.flights[slot].seq
}

fn attempts(tx: const Sender&, slot: i64) -> i64 {
    tx.flights[slot].attempts
}

fn payload(tx: const Sender&, slot: i64) -> const u8[:] {
    tx.data[slot][..]
}

fn sent(tx: Sender&, slot: i64, now_us: i64, retry_us: i64) {
    let flight .= tx.flights[slot];
    assert(flight.attempts >= 0 && flight.attempts < MAX_ATTEMPTS);
    let base = clamp(retry_us, 1, MAX_RETRY_US);
    let delay = min(base << flight.attempts, MAX_RETRY_US);
    flight.deadline_us = min(now_us, 0x7fffffffffffffff - delay) + delay;
    flight.attempts++;
}

// u32 subtraction wraps. The half-way point is ambiguous and ignored.
// Duplicates may need another ACK but must never overwrite buffered data.
fn seen(rx: const Receiver&, seq: u32) -> bool {
    let ahead = seq - rx.next;
    return ahead > 0x80000000 || (ahead < WINDOW && rx.data[index(seq)].len > 0);
}

// True means send an ACK, even for an already delivered message.
fn receive(rx: Receiver&, seq: u32, data: const u8[:]) -> bool {
    if data.len == 0 || data.len > MAX_SIZE { return false; }
    if seen(rx, seq) { return true; }
    if seq - rx.next >= WINDOW { return false; }
    rx.data[index(seq)].append(data);
    return true;
}

fn ready(rx: const Receiver&) -> bool {
    rx.data[index(rx.next)].len > 0
}

// A short output buffer never consumes a message. Supply MAX_SIZE bytes.
fn pop(rx: Receiver&, out: u8[:]) -> i64 {
    let data .= rx.data[index(rx.next)];
    let n = data.len;
    if n == 0 || n > out.len { return 0; }
    out[..n].copy_from(data[..]);
    data.clear();
    rx.next++;
    return n;
}
