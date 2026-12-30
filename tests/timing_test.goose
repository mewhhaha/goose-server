import server.timing;

const LIMIT: i64 = 0x7fffffffffffffff;

// Use a direct formula for short runs, with the origin well past the
// precision limit of an f64 microsecond timestamp.
fn check_deadlines(hz: i64, frames: i64) {
    let start: i64 = 9000000000000000000;
    var t = timing::ticker(hz, 4, start);
    assert(timing::scheduled_us(t) == start);
    var now = start;
    for i in frames {
        let next = start + ((i + 1) * 1000000 + hz - 1) / hz;
        assert(timing::wait_us(t, now) == next - now);
        assert(timing::wait_us(t, next - 1) == 1);
        assert(!timing::due(t, next - 1));
        assert(timing::wait_us(t, next) == 0);
        assert(timing::due(t, next));
        assert(timing::scheduled_us(t) == next);
        assert(!timing::due(t, next));
        assert(t.tick == i + 1 && t.skipped == 0);
        now = next;
    }
}

fn check_stalls() {
    var t = timing::ticker(60, 3, 10);
    assert(!timing::due(t, 9));
    assert(timing::wait_us(t, 9) == 16668);
    assert(timing::due(t, 16677));
    // Tick 1 has run. After a stall the next three steps are 58, 59, 60.
    for i in 3 {
        assert(timing::wait_us(t, 1000010) == 0);
        assert(timing::due(t, 1000010));
        assert(t.tick == 58 + i && t.skipped == 56);
    }
    assert(!timing::due(t, 1000010));
    assert(!timing::due(t, 900010));
    assert(timing::wait_us(t, 1000010) == 16667);
    // Many skipped days still land exactly on a second boundary.
    let seconds: i64 = 300 * 86400;
    let now = 10 + seconds * 1000000;
    var count: i64 = 0;
    while timing::due(t, now) { count += 1; }
    assert(count == 3 && t.tick == seconds * 60 && t.tick - t.skipped == 7);
    assert(timing::wait_us(t, now) == 16667);
}

fn check_preservation() {
    let start: i64 = 9000000000000000000;
    var t = timing::ticker(60, 4, start, true);
    assert(timing::target_tick(t, start - 1) == 0);
    // The host stalls twice, including another pause midway through recovery.
    var sent: i64 = 0;
    for i in 150 {
        let now = if i < 10 { start + 2000000 } else { start + 2500000 };
        assert(timing::wait_us(t, now) == 0);
        assert(timing::due(t, now));
        assert(t.tick == i + 1 && t.skipped == 0 && t.previous_tick == i);
        assert(timing::scheduled_us(t) + t.late_us == now);
        assert(t.behind == timing::target_tick(t, now) - t.tick);
        if timing::at_rate(t, 24) { sent++; }
    }
    assert(sent == 60 && t.max_behind == 139 && t.behind == 0);
    assert(t.catch_up_steps == 149 && !timing::due(t, start + 2500000));
    assert(timing::wait_us(t, start + 2500000) == 16667);
    assert(timing::due(t, start + 2516667) && t.tick == 151);
}

fn check_limits() {
    var t = timing::ticker(0, -1, -22);
    assert(t.hz == 1 && t.max_catch_up == 1);
    assert(timing::wait_us(t, 0) == 1000000);
    assert(timing::due(t, 2000000) && t.tick == 2 && t.skipped == 1);
    t = timing::ticker(LIMIT, 1, 0);
    assert(t.hz == 1000000);
    assert(timing::due(t, LIMIT));
    assert(t.tick == LIMIT && t.skipped == LIMIT - 1);
    assert(timing::scheduled_us(t) == LIMIT);
    assert(!timing::due(t, LIMIT));
    assert(timing::wait_us(t, LIMIT) == 1);
    assert(timing::wait_us(t, 0) == LIMIT);
    t = timing::ticker(60, 1, LIMIT - 16667);
    assert(timing::due(t, LIMIT) && t.tick == 1);
    assert(timing::wait_us(t, LIMIT) == 16667);
}

fn check_latency() {
    var l = timing::Latency {};
    assert(timing::retry_us(l) == 250000);
    assert(timing::interpolation_us(l, 60) == 33334);
    timing::observe(l, -10);
    assert(l.samples == 0);
    timing::observe(l, 80000);
    assert(l.samples == 1 && l.rtt_us == 80000 && l.jitter_us == 0);
    assert(timing::retry_us(l) == 90000);
    timing::observe(l, 120000);
    assert(l.samples == 2 && l.rtt_us == 85000 && l.jitter_us == 10000);
    assert(timing::retry_us(l) == 125000);
    let delay = timing::interpolation_us(l, 20);
    assert(delay == 120000);
    assert(timing::rewind_ticks(l, 60, delay, 30) == 10);
    assert(timing::rewind_ticks(l, 60, delay, 6) == 6);
    assert(timing::rewind_ticks(l, 60, delay, -1) == 0);
    assert(timing::rewind_ticks(l, 60, -1, 12) == 3);
    timing::observe(l, 45000);
    assert(l.samples == 3 && l.rtt_us == 80000 && l.jitter_us == 17500);
    assert(timing::retry_us(l) == 150000);
    for _i in 100 { timing::observe(l, 80000); }
    assert(l.jitter_us < 4 && l.rtt_us == 80000);
    l = timing::Latency {};
    timing::observe(l, 0);
    assert(l.samples == 1 && timing::retry_us(l) == 50000);
    assert(timing::rewind_ticks(l, 20, 24999, 5) == 0);
    assert(timing::rewind_ticks(l, 20, 25000, 5) == 1);
    timing::observe(l, LIMIT);
    assert(timing::retry_us(l) == 2000000);
    assert(timing::interpolation_us(l, 20) == 200000);
    assert(timing::rewind_ticks(l, LIMIT, LIMIT, LIMIT) == LIMIT);
    l = timing::Latency {};
    timing::observe(l, 1);
    assert(timing::rewind_ticks(l, 1000000, 0, 1) == 1);
}

fn cadence() {
    var t = timing::ticker(60, 1, 0);
    assert(!timing::at_rate(t, 24));
    var total = 0;
    for step in 600 {
        assert(timing::due(t, ((step + 1) * 1000000 + 59) / 60));
        if timing::at_rate(t, 24) { total++; }
        assert(timing::at_rate(t, 20) == (t.tick % 3 == 0));
        assert(timing::at_rate(t, 60) && !timing::at_rate(t, 0));
        assert(t.late_us == 0 && t.max_late_us == 0);
    }
    assert(total == 240);
    // Always 1 step past the ideal boundary. A modulo-only check would
    // miss every snapshot under this specific, repeated overload.
    for i in 10 {
        assert(timing::due(t, 10000000 + (i + 1) * 50000 + 18000));
        assert(timing::at_rate(t, 20) && t.tick % 3 == 1);
        assert(t.late_us == 1333 && t.max_late_us == 1333);
    }
}

fn playback() {
    var p = timing::Playback {};
    assert(timing::render_tick(p, 0, 60, 0) == -1.0);
    timing::synchronize(p, 600, 5000000);
    assert(timing::render_tick(p, 5000000, 60, 100000) == 594.0);
    assert(timing::render_tick(p, 5025000, 60, 100000) == 595.5);
    // A jitter spike or a delayed arrival must not move playback backwards.
    timing::synchronize(p, 601, 5030000);
    assert(timing::render_tick(p, 5030000, 60, 150000) == 595.5);
    assert(timing::render_tick(p, 6100000, 60, 100000) == 601.0);
    timing::synchronize(p, 600, 6200000);
    assert(p.latest_tick == 601 && p.arrival_us == 5030000);
    var wrap = timing::Playback {};
    timing::synchronize(wrap, 0xfffffffe, 100);
    timing::synchronize(wrap, 1, 200);
    timing::synchronize(wrap, 0x80000001, 300);
    assert(wrap.latest_tick == 4294967297 && wrap.arrival_us == 200);
}

fn main() {
    cadence();
    playback();
    check_deadlines(1, 5);
    check_deadlines(60, 3600);
    check_deadlines(128, 512);
    check_deadlines(997, 2000);
    check_deadlines(1000000, 100);
    check_stalls();
    check_preservation();
    check_limits();
    check_latency();
    print("timing tests passed");
}
