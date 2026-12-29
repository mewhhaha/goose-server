// Fixed memory timing measurements. Record on the hot path, take a sorted
// copy only when polling for a report. Units are chosen by the caller.
namespace metrics;

import std;

struct Series {
    samples: i64[:],
    next: i64 = 0,
    count: i64 = 0,
    maximum: i64 = 0,
    over: i64 = 0,
}

struct Summary {
    size: i64 = 0,
    p50: i64 = 0,
    p95: i64 = 0,
    p99: i64 = 0,
}

fn track(storage: i64[:]) -> Series {
    return Series { samples: storage, .. };
}

// Set a positive budget to count samples that took longer than expected.
// maximum and over cover the entire lifetime, including evicted samples.
fn record(s: Series&, value: i64, budget: i64 = 0) -> bool {
    if value < 0 || s.samples.len == 0 { return false; }
    s.samples[s.next] = value;
    s.next = (s.next + 1) % s.samples.len;
    s.count++;
    s.maximum = max(s.maximum, value);
    if budget > 0 && value > budget { s.over++; }
    return true;
}

// Nearest-rank percentiles of the most recent window. Pass separate scratch
// storage. An empty result means no data or insufficient capacity.
fn summary(s: const Series&, scratch: i64[:]) -> Summary {
    let n = min(s.count, s.samples.len);
    if n == 0 || scratch.len < n { return Summary {}; }
    let a = scratch[..n];
    a.copy_from(s.samples[..n]);
    sort(a);
    return Summary { n, a[(50 * n - 1) / 100], a[(95 * n - 1) / 100], a[(99 * n - 1) / 100] };
}

// Measure local input-to-confirmation delay on one monotonic clock. The
// server can confirm several covered inputs with a single echoed sequence.
// A confirmation means retired, including a hole the authority skipped.
struct Stamp {
    sequence: u32 = 0,
    sent_us: i64 = 0,
}

struct Feedback {
    pending: Stamp[:],
    first: i64 = 0,
    len: i64 = 0,
    evicted: i64 = 0,
}

fn feedback(storage: Stamp[:]) -> Feedback {
    return Feedback { pending: storage, .. };
}

fn reset(f: Feedback&) {
    f.first = 0;
    f.len = 0;
}

fn sent(f: Feedback&, sequence: u32, now_us: i64) -> bool {
    if f.pending.len == 0 || now_us < 0 { return false; }
    if f.len > 0 {
        let last .= f.pending[(f.first + f.len - 1) % f.pending.len];
        let step = sequence - last.sequence;
        if step == 0 || step >= 0x80000000 || now_us < last.sent_us { return false; }
    }
    if f.len == f.pending.len {
        f.first = (f.first + 1) % f.pending.len;
        f.len--;
        f.evicted++;
    }
    f.pending[(f.first + f.len) % f.pending.len] = Stamp { sequence, now_us };
    f.len++;
    return true;
}

fn confirmed(f: Feedback&, sequence: u32, now_us: i64, s: Series&) -> i64 {
    if s.samples.len == 0 { return 0; }
    for i in f.len {
        let stamp .= f.pending[(f.first + i) % f.pending.len];
        let gap = sequence - stamp.sequence;
        if gap >= 0x80000000 { return 0; }
        if gap != 0 { continue; }
        if now_us < stamp.sent_us { return 0; }
        for _n in i + 1 {
            let item .= f.pending[f.first];
            let _ = record(s, now_us - item.sent_us);
            f.first = (f.first + 1) % f.pending.len;
        }
        f.len -= i + 1;
        return i + 1;
    }
    return 0;
}
