// State replication over the latest-only stream. Always reference an
// acknowledged, complete baseline. Missing references trigger a keyframe.
namespace delta;

import std;
import binary;
import server.wire;
import server.lockstep;

const HEADER: i64 = 24;
const MAX_SIZE: i64 = 1048576;

fn newer(n: u32, base: u32) -> bool {
    let d = n - base;
    return d > 0 && d < 0x80000000;
}

fn valid_header(packet: const u8[:]) -> bool {
    return packet.len >= HEADER &&
        packet[0] == 'G' &&
        packet[1] == 'D' &&
        packet[2] == 1 &&
        packet[3] <= 1;
}

// The compressed representation has one changed bit per byte followed by
// the changed bytes in order. Fall back to raw bytes before it expands.
fn encode(out: u8[:], number: u32, state: const u8[:], base_number: u32 = 0, base: const u8[:] = []) -> i64 {
    let n = state.len;
    if n < 1 || n > MAX_SIZE { return 0; }
    let mask = (n + 7) / 8;
    var compressed = n == base.len && newer(number, base_number) && mask < n;
    // A caller can provide only enough room for a compressed packet.
    // Preflight that case so failure leaves every destination byte intact.
    if out.len < HEADER + n {
        if !compressed || out.len < HEADER + mask { return 0; }
        var needed = HEADER + mask;
        for value, i in state {
            if base[i] != value {
                needed++;
                if needed > out.len { return 0; }
            }
        }
    }
    // The usual destination can always hold the raw image. Compute both
    // FNV-1a checksums while collecting differences in a single pass.
    var digest: u32 = 2166136261;
    var previous: u32 = 2166136261;
    var dest = HEADER + mask;
    if compressed {
        for &b in out[HEADER..dest] { b = 0; }
        for value, i in state {
            let old = base[i];
            digest = (digest ^ value) * 16777619;
            previous = (previous ^ old) * 16777619;
            if old == value { continue; }
            // A tie must use the raw image. Stop before emitting this byte.
            if dest + 1 == HEADER + n {
                compressed = false;
                break;
            }
            out[HEADER + i / 8] |= (1 << (i % 8)) as u8;
            out[dest] = value;
            dest++;
        }
    }
    if !compressed {
        dest = HEADER + n;
        out[HEADER..dest].copy_from(state);
        digest = lockstep::checksum(state);
        previous = 0;
    }
    out[0] = 'G';
    out[1] = 'D';
    out[2] = 1;
    out[3] = if compressed { 1 } else { 0 };
    wire::put32(out, 4, number);
    wire::put32(out, 8, if compressed { base_number } else { 0 });
    wire::put32(out, 12, n as u32);
    wire::put32(out, 16, previous);
    wire::put32(out, 20, digest);
    return dest;
}

// Decode only into scratch storage distinct from base and packet. A zero
// result invalidates the scratch contents. Never apply partial results.
fn decode(scratch: u8[:], packet: const u8[:], base_number: u32 = 0, base: const u8[:] = []) -> i64 {
    if !valid_header(packet) { return 0; }
    let n: i64 = binary::u32le(packet, 12);
    if n < 1 || n > MAX_SIZE || n > scratch.len { return 0; }
    let source = binary::u32le(packet, 8);
    let digest = binary::u32le(packet, 16);
    if packet[3] == 0 {
        if packet.len != HEADER + n || source != 0 || digest != 0 { return 0; }
        scratch[..n].copy_from(packet[HEADER..]);
    } else {
        if base.len != n ||
            source != base_number ||
            !newer(binary::u32le(packet, 4), source) ||
            lockstep::checksum(base) != digest { return 0; }
        let mask = (n + 7) / 8;
        var pos = HEADER + mask;
        if packet.len < pos || packet.len >= HEADER + n { return 0; }
        if n % 8 != 0 && packet[pos - 1] >> (n % 8) != 0 { return 0; }
        for i in n {
            if packet[HEADER + i / 8] & (1 << (i % 8)) != 0 {
                if pos >= packet.len { return 0; }
                scratch[i] = packet[pos];
                pos++;
            } else {
                scratch[i] = base[i];
            }
        }
        if pos != packet.len { return 0; }
    }
    if lockstep::checksum(scratch[..n]) != binary::u32le(packet, 20) { return 0; }
    return n;
}

struct Entry {
    number: u32 = 0,
    size: i64 = 0,
}

struct Cache {
    entries: Entry[:],
    storage: u8[:],
    stride: i64,
    next: i64 = 0,
    latest: u32 = 0,
    ready: bool = false,
}

fn cache(entries: Entry[:], storage: u8[:]) -> Cache {
    for &e in entries { e = Entry {}; }
    return Cache {
        entries: entries,
        storage: storage,
        stride: storage.len / max(1, entries.len),
        ..
    };
}

fn reset(c: Cache&) {
    for &e in c.entries { e = Entry {}; }
    c.ready = false;
    c.latest = 0;
    c.next = 0;
}

// Returned slices borrow the cache until the next successful insertion.
fn lookup(c: const Cache&, number: u32) -> const u8[:] {
    for &entry, i in c.entries {
        if entry.size > 0 && entry.number == number {
            let at = i * c.stride;
            return c.storage[at..at + entry.size];
        }
    }
    return c.storage[..0];
}

fn remember(c: Cache&, number: u32, state: const u8[:]) -> bool {
    if state.len < 1 || state.len > min(MAX_SIZE, c.stride) || c.entries.len == 0 { return false; }
    if c.ready && !newer(number, c.latest) { return false; }
    let at = c.next * c.stride;
    c.storage[at..at + state.len].copy_from(state);
    c.entries[c.next] = Entry { number, state.len };
    c.next = (c.next + 1) % c.entries.len;
    c.latest = number;
    c.ready = true;
    return true;
}

// The receiver explicitly returns its last decoded number with each input.
// A missing, negative or evicted acknowledgment forces a full snapshot.
fn pack(c: const Cache&, out: u8[:], number: u32, state: const u8[:], ack: i64 = -1) -> i64 {
    if ack < 0 || ack > 0xffffffff {
        return encode(out, number, state);
    }
    return encode(out, number, state, ack as u32, lookup(c, ack as u32));
}

// Decode and publish atomically. Retain all good baselines on failure.
fn receive(c: Cache&, packet: const u8[:], scratch: u8[:]) -> bool {
    if !valid_header(packet) { return false; }
    let number = binary::u32le(packet, 4);
    if c.ready && !newer(number, c.latest) { return false; }
    let base = binary::u32le(packet, 8);
    let n = decode(scratch, packet, base, lookup(c, base));
    if n <= 0 { return false; }
    return remember(c, number, scratch[..n]);
}

// A fan-out pass can reuse a packet for every recipient with the same
// baseline. Supply enough slots for the expected number of distinct acks.
// More variants still work, evicting the oldest packet when necessary.
struct Variant {
    ack: i64 = -1,
    size: i64 = 0,
}

struct Batch {
    slots: Variant[:],
    storage: u8[:],
    number: u32,
    state: const u8[:],
    stride: i64,
    next: i64 = 0,
    encoded: i64 = 0,
}

fn batch(slots: Variant[:], storage: u8[:], number: u32, state: const u8[:]) -> Batch {
    for &entry in slots { entry.size = 0; }
    return Batch {
        slots: slots,
        storage: storage,
        number: number,
        state: state,
        stride: storage.len / max(slots.len, 1),
        ..
    };
}

// Batch, cache and state must all describe the same public world. Never
// share packets across visibility groups. The result is borrowed until the
// next call. Keep state and cache unchanged until the entire pass finishes.
fn packet(b: Batch&, c: const Cache&, ack: i64 = -1) -> const u8[:] {
    if b.slots.len == 0 || b.stride < HEADER + b.state.len { return b.storage[..0]; }
    var key = ack;
    if key < 0 || key > 0xffffffff || lookup(c, key as u32).len != b.state.len { key = -1; }
    for &entry, i in b.slots {
        if entry.size > 0 && entry.ack == key {
            let at = i * b.stride;
            return b.storage[at..at + entry.size];
        }
    }
    let at = b.next * b.stride;
    let size = pack(c, b.storage[at..at + b.stride], b.number, b.state, key);
    if size == 0 { return b.storage[..0]; }
    b.slots[b.next] = Variant { key, size };
    b.next = (b.next + 1) % b.slots.len;
    b.encoded++;
    return b.storage[at..at + size];
}
