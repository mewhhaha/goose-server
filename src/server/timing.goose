// All clocks are monotonic microseconds supplied by the caller. The same
// functions work for live games, a replay or a deterministic test.
namespace timing;

import std;

const SECOND_US: i64 = 1000000;
const MAX_I64: i64 = 0x7fffffffffffffff;

// Treat these fields as read-only. tick includes skipped ticks, so the
// number of simulation steps actually taken is tick - skipped.
struct Ticker {
    hz: i64 = 60,
    max_catch_up: i64 = 4,
    origin_us: i64 = 0,
    tick: i64 = 0,
    previous_tick: i64 = 0,
    skipped: i64 = 0,
    late_us: i64 = 0,
    max_late_us: i64 = 0,
    preserve_ticks: bool = false,
    behind: i64 = 0,
    max_behind: i64 = 0,
    catch_up_steps: i64 = 0,
}

// Microsecond clocks can distinguish at most a million ticks per second.
fn ticker(hz: i64, max_catch_up: i64, now_us: i64, preserve_ticks: bool = false) -> Ticker {
    return Ticker {
        hz: clamp(hz, 1, SECOND_US),
        max_catch_up: max(max_catch_up, 1),
        origin_us: max(now_us, 0),
        preserve_ticks: preserve_ticks,
        ..
    };
}

// Count all elapsed tick boundaries, independently of simulation progress.
fn target_tick(t: const Ticker&, now_us: i64) -> i64 {
    if now_us <= t.origin_us { return 0; }
    let elapsed = now_us - t.origin_us;
    // floor(elapsed * hz / 1e6), without multiplying the entire elapsed
    // time. This also keeps fractional ticks on phase at rates like 60 Hz.
    return elapsed / SECOND_US * t.hz + elapsed % SECOND_US * t.hz / SECOND_US;
}

// Absolute start time of the current tick. It cannot exceed the clock
// reading that made the step due, even near the signed timestamp limit.
fn scheduled_us(t: const Ticker&) -> i64 {
    let seconds = t.tick / t.hz;
    let fraction = (t.tick % t.hz * SECOND_US + t.hz - 1) / t.hz;
    return t.origin_us + seconds * SECOND_US + fraction;
}

// Each successful call yields exactly one step. The default policy drops
// the oldest excess steps. With preservation enabled, leave remaining
// steps due on the original timeline. No queue of pending events is needed.
fn due(t: Ticker&, now_us: i64) -> bool {
    let target = target_tick(t, now_us);
    if target <= t.tick { return false; }
    let drop = if t.preserve_ticks { 0 } else {
        max(0, target - t.tick - t.max_catch_up)
    };
    t.previous_tick = t.tick;
    t.skipped += drop;
    t.tick += drop + 1;
    t.behind = target - t.tick;
    t.max_behind = max(t.max_behind, t.behind);
    if t.behind > 0 { t.catch_up_steps++; }
    t.late_us = now_us - scheduled_us(t);
    t.max_late_us = max(t.max_late_us, t.late_us);
    return true;
}

// Does this tick cross a snapshot boundary? This works at non-divisor
// rates such as 24 snapshots per 60 simulation steps, with no second timer.
fn at_rate(t: const Ticker&, rate: i64) -> bool {
    if rate <= 0 || t.tick == 0 { return false; }
    if rate >= t.hz { return true; }
    // If a stall skipped a boundary emit just one current snapshot.
    let before = t.previous_tick / t.hz * rate + t.previous_tick % t.hz * rate / t.hz;
    let after = t.tick / t.hz * rate + t.tick % t.hz * rate / t.hz;
    return after != before;
}

// Time until ceil((tick + 1) * 1e6 / hz), relative to the origin. Form
// only the previous whole second as an absolute timestamp, so a deadline
// just beyond the clock's range can still yield a small, positive wait.
fn wait_us(t: const Ticker&, now_us: i64) -> i64 {
    let base = t.origin_us + t.tick / t.hz * SECOND_US;
    let offset = ((t.tick % t.hz + 1) * SECOND_US + t.hz - 1) / t.hz;
    let delta = base - max(now_us, 0);
    return max(0, min(delta, MAX_I64 - offset) + offset);
}

struct Latency {
    rtt_us: i64 = 0,
    jitter_us: i64 = 0,
    samples: i64 = 0,
}

// Use a single unambiguous round trip measured on the server's clock.
// Ignore negative samples and keep a valid zero for local transports.
// Smooth RTT at 1/8 and absolute deviation from the old RTT at 1/4.
fn observe(l: Latency&, sample_us: i64) {
    if sample_us < 0 { return; }
    if l.samples == 0 {
        l.rtt_us = sample_us;
        l.jitter_us = 0;
    } else {
        let delta = sample_us - l.rtt_us;
        l.jitter_us += (abs(delta) - l.jitter_us) / 4;
        l.rtt_us += delta / 8;
    }
    if l.samples < MAX_I64 { l.samples += 1; }
}

// Suggested first retry. Leave at least 10 ms for scheduling on a steady
// link. Cap before multiplying so an unusually long sample cannot overflow.
fn retry_us(l: const Latency&) -> i64 {
    if l.samples == 0 { return 250000; }
    let margin = max(10000, 4 * min(l.jitter_us, 500000));
    return clamp(min(l.rtt_us, 2000000) + margin, 50000, 2000000);
}

// Render remote objects two snapshot intervals behind the latest server
// time. One lost snapshot still leaves a pair of samples to interpolate.
// Add twice the measured deviation, with at most 100 ms of extra delay.
fn interpolation_us(l: const Latency&, snapshot_hz: i64) -> i64 {
    let hz = clamp(snapshot_hz, 1, SECOND_US);
    return (2 * SECOND_US + hz - 1) / hz + 2 * min(l.jitter_us, 50000);
}

// A local presentation timeline for remote objects. Store snapshots using
// latest_tick as the history key so that u32 wire rollover is transparent.
struct Playback {
    latest_tick: i64 = -1,
    arrival_us: i64 = 0,
    position: f64 = -1.0,
}

fn synchronize(p: Playback&, tick: u32, now_us: i64) {
    if p.latest_tick < 0 {
        p.latest_tick = tick;
    } else {
        let delta = tick - (p.latest_tick as! u32);
        if delta == 0 || delta >= 0x80000000 || now_us < p.arrival_us { return; }
        p.latest_tick += delta;
    }
    p.arrival_us = now_us;
}

// Count forward from the last arrival, staying a jitter buffer behind it.
// When packets arrive late, pause instead of running past known history
// or playing old frames backwards. No clock synchronization is required.
fn render_tick(p: Playback&, now_us: i64, tick_hz: i64, delay_us: i64) -> f64 {
    if p.latest_tick < 0 { return -1.0; }
    let age = max(0, now_us - p.arrival_us);
    let behind = max(0, delay_us - age);
    let target = p.latest_tick - behind * (clamp(tick_hz, 1, SECOND_US) / 1000000.0);
    p.position = max(p.position, max(0.0, target));
    return p.position;
}

// Estimate the tick the player saw when sending an input. Use a server-
// chosen interpolation allowance and bound max_ticks by available history
// and game policy. Round to the nearest tick, with ties going further back.
fn rewind_ticks(l: const Latency&, hz: i64, interpolation_us: i64, max_ticks: i64) -> i64 {
    if max_ticks <= 0 { return 0; }
    let rate = clamp(hz, 1, SECOND_US);
    let delay = max(interpolation_us, 0);
    // Keep the remaining half-microsecond of an odd RTT until rounding.
    // Split whole seconds before multiplication as in due().
    let seconds = l.rtt_us / (2 * SECOND_US) + delay / SECOND_US;
    if seconds > max_ticks / rate { return max_ticks; }
    let whole = seconds * rate;
    let halves = l.rtt_us % (2 * SECOND_US) + 2 * (delay % SECOND_US);
    let extra = (halves * rate + SECOND_US) / (2 * SECOND_US);
    return whole + min(extra, max_ticks - whole);
}
