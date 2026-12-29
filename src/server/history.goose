// One ring per entity. Allocate the Sample array once, keep it alive as
// long as its History, and give each history its own slice.
namespace history;

struct Sample<T> {
    tick: i64 = 0,
    state: T = default<T>(),
}

// A history borrows its storage. Pass it by reference and do not copy it
// into a second writer. Only the most recent slots.len samples survive.
struct History<T> {
    slots: Sample<T>[:] = default<Sample<T>[:]>(),
    first: i64 = 0,
    len: i64 = 0,
}

fn track<T>(slots: Sample<T>[:]) -> History<T> {
    return History<T> { slots: slots, .. };
}

// Call on respawn or slot reuse. The old bytes remain in storage but are
// immediately invisible to queries, even if the new player starts at tick 0.
fn reset<T>(h: History<T>&) {
    h.first = 0;
    h.len = 0;
}

// Convert a chronological index to the wrapped array index.
fn slot<T>(h: const History<T>&, ordinal: i64) -> i64 {
    let i = h.first + ordinal;
    return if i >= h.slots.len { i - h.slots.len } else { i };
}

// O(1). Record fixed-size game state by value. Fields that are slices or
// references still point at their original data, so use plain values for
// snapshots. A second write to the newest tick replaces it in place.
fn record<T>(h: History<T>&, tick: i64, state: T) -> bool {
    if tick < 0 || h.slots.len == 0 { return false; }
    if h.len > 0 {
        let last = slot(h, h.len - 1);
        if tick < h.slots[last].tick { return false; }
        if tick == h.slots[last].tick {
            h.slots[last].state = state;
            return true;
        }
    }
    var dest = h.len;
    if h.len == h.slots.len {
        dest = h.first;
        h.first += 1;
        if h.first == h.len { h.first = 0; }
    } else {
        h.len += 1;
    }
    h.slots[dest] = Sample<T> { tick: tick, state: state };
    return true;
}

// Binary search the ordered samples without unwrapping the ring. Refuse
// queries before the oldest or after the newest tick, including after a
// clock jump. Never substitute a different player's or a future sample.
fn floor_index<T>(h: const History<T>&, tick: i64) -> i64 {
    if h.len == 0 || tick < h.slots[h.first].tick { return -1; }
    if tick > h.slots[slot(h, h.len - 1)].tick { return -1; }
    var lo: i64 = 0;
    var hi = h.len;
    while hi - lo > 1 {
        let mid = lo + (hi - lo) / 2;
        if h.slots[slot(h, mid)].tick <= tick { lo = mid; }
        else { hi = mid; }
    }
    return lo;
}

// Look up an exact tick, or allow a sample at most max_age ticks earlier
// within the recorded range. All query results borrow the ring and expire
// at the next record or reset. Copy sample.state if it must live longer.
fn lookup<T>(h: const History<T>&, tick: i64, max_age: i64 = 0) -> const Sample<T>? {
    let i = floor_index(h, tick);
    if i < 0 { return null; }
    let at = slot(h, i);
    if tick - h.slots[at].tick > max_age { return null; }
    return h.slots[at];
}

// For rendering at tick + a fraction in [0, 1), return the sample at or
// before tick and the next strictly later sample. No pair exists at the
// newest tick or across a gap larger than max_gap ticks. Set max_gap to
// the expected snapshot spacing to avoid interpolating through stalls.
fn bracket<T>(h: const History<T>&, tick: i64, max_gap: i64 = 1) -> const Sample<T>?, const Sample<T>? {
    let i = floor_index(h, tick);
    if i < 0 || i + 1 >= h.len { return null, null; }
    let a = slot(h, i);
    let b = slot(h, i + 1);
    if h.slots[b].tick - h.slots[a].tick > max_gap { return null, null; }
    return h.slots[a], h.slots[b];
}
