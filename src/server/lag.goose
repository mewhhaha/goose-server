// Reuse the same history for authoritative hit tests and smooth remote
// playback. Change life on spawn, slot reuse or teleport. Zero means absent.
namespace lag;

import math;
import server.fps;
import server.history;

const SLOTS: i64 = 64;

struct Target {
    life: u32 = 0,
    feet: fps::Vec = fps::Vec {},
}

struct Frame {
    targets: Target[SLOTS] = [Target {}; SLOTS],
}

// The caller chooses the bounded rewind tick and authoritative eye origin.
// Never substitute a later frame for missing history. Check both ends of a
// rewind so a shot cannot precede the shooter's spawn or hit a new occupant.
fn trace(
    h: const history::History<Frame>&,
    tick: i64,
    current: const Frame&,
    shooter: i64,
    origin: fps::Vec,
    aim: fps::Vec,
    walls: const fps::Box[:],
    max_mm: f64
) -> i64 {
    if shooter < 0 || shooter >= SLOTS { return -1; }
    let life = current.targets[shooter].life;
    if life == 0 { return -1; }
    let past = history::lookup(h, tick);
    if !past || past.state.targets[shooter].life != life { return -1; }
    var boxes: fps::Box[SLOTS] = default<fps::Box[SLOTS]>();
    var end: i64 = 0;
    for i in SLOTS {
        let target .= past.state.targets[i];
        if i == shooter || target.life == 0 || target.life != current.targets[i].life { continue; }
        boxes[i] = fps::hitbox(target.feet);
        end = i + 1;
    }
    // Keep the original indices for deterministic ties, but avoid tracing
    // unused trailing hitboxes in rooms below capacity.
    if end == 0 { return -1; }
    return fps::trace(origin, aim, walls, boxes[..end], max_mm);
}

// Interpolate render positions only. Round to the nearest millimetre,
// resolving exact ties away from zero for both signs.
fn between(a: i64, b: i64, fraction: f64) -> i64 {
    let start: f64 = a;
    let value = start + (b - start) * fraction;
    let whole = value as! i64;
    let part = value - whole;
    if part >= 0.5 { return whole + 1; }
    if part <= -0.5 { return whole - 1; }
    return whole;
}

// An exact frame needs no neighbor, including at the newest tick. Between
// frames require two matching lives separated by at most max_gap ticks.
fn sample(h: const history::History<Frame>&, tick: f64, slot: i64, max_gap: i64) -> Target {
    if slot < 0 ||
        slot >= SLOTS ||
        max_gap < 0 ||
        !is_finite(tick) ||
        tick < 0.0 ||
        tick >= 9007199254740992.0 { return Target {}; }
    let whole = tick as! i64;
    if tick == whole {
        let exact = history::lookup(h, whole);
        if exact {
            let t = exact.state.targets[slot];
            return if t.life == 0 { Target {} } else { t };
        }
    }
    let left, right = history::bracket(h, whole, max_gap);
    guard left && right else {
        return Target {};
    }
    let a = left.state.targets[slot];
    let b = right.state.targets[slot];
    if a.life == 0 || a.life != b.life { return Target {}; }
    let fraction = (tick - left.tick) / (right.tick - left.tick);
    let pos = fps::Vec {
        between(a.feet.x, b.feet.x, fraction),
        between(a.feet.y, b.feet.y, fraction),
        between(a.feet.z, b.feet.z, fraction)
    };
    return Target { a.life, pos };
}

// A transport clock includes skipped ticks. A replay counts only actual
// simulation turns. Record (tick,turn) for each step, including the current
// one, then translate the bounded view into a replayable turn distance.
// A skipped tick has no authoritative historical pose. Return -1 for it.
fn turn_age(turns: const history::History<i64>&, tick: i64, view: i64, cap: i64) -> i64 {
    if tick < 0 || view > tick || cap < 0 { return -1; }
    let chosen = max(max(0, tick - cap), view);
    let current = history::lookup(turns, tick);
    let past = history::lookup(turns, chosen);
    guard current && past else {
        return -1;
    }
    if past.state < 0 ||
        past.state > current.state ||
        current.state - past.state > tick - chosen { return -1; }
    return current.state - past.state;
}
