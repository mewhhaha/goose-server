// Bounded client-side prediction. Save the command sent with each successful
// input, then confirm the sequence the server says it simulated. Rebuild the
// local view by applying the remaining commands to its authoritative state.
namespace prediction;

struct Input<T> {
    sequence: u32 = 0,
    command: T = default<T>(),
}

// Supply storage once per locally controlled player. Commands should be
// plain values. As with history, slices would borrow their original bytes.
struct Queue<T> {
    slots: Input<T>[:],
    first: i64 = 0,
    len: i64 = 0,
}

fn track<T>(slots: Input<T>[:]) -> Queue<T> {
    return Queue<T> { slots: slots, .. };
}

fn reset<T>(q: Queue<T>&) {
    q.len = 0;
    q.first = 0;
}

fn slot<T>(q: const Queue<T>&, i: i64) -> i64 {
    let at = q.first + i;
    return if at < q.slots.len { at } else { at - q.slots.len };
}

// The returned item borrows the queue. Read in chronological order.
fn pending<T>(q: const Queue<T>&, i: i64) -> const Input<T>? {
    if i < 0 || i >= q.len { return null; }
    return q.slots[slot(q, i)];
}

// A full queue is explicit. Never silently lose an unconfirmed prediction.
// Gaps are allowed because some updates may not have reached the socket.
fn save<T>(q: Queue<T>&, sequence: u32, command: T) -> bool {
    if q.len == q.slots.len { return false; }
    if q.len > 0 {
        let latest = q.slots[slot(q, q.len - 1)].sequence;
        let delta = sequence - latest;
        if delta == 0 || delta >= 0x80000000 { return false; }
        if sequence - q.slots[q.first].sequence >= 0x80000000 { return false; }
    }
    q.slots[slot(q, q.len)] = Input<T> { sequence, command };
    q.len++;
    return true;
}

// The authoritative snapshot supersedes this input and all earlier ones,
// including lost inputs. Duplicate, stale and unknown confirmations do
// nothing. Return the number removed so a game can track the backlog.
fn confirm<T>(q: Queue<T>&, sequence: u32) -> i64 {
    for i in q.len {
        if q.slots[slot(q, i)].sequence != sequence { continue; }
        q.first = slot(q, i + 1);
        q.len -= i + 1;
        return i + 1;
    }
    return 0;
}
