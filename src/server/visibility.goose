// Filter fixed-size replication records before deriving a delta. The public
// header must contain only values the caller permits every recipient to see.
namespace visibility;

import std;
import math;
import server.fps;

// Each boolean covers one fixed-size record. Copy a public header and
// zero every byte of hidden records, including IDs and padding. Source and
// destination must be separate or the exact same slice.
fn project(out: u8[:], state: const u8[:], header: i64, visible: const bool[:]) -> bool {
    if header < 0 || header >= state.len || out.len != state.len || visible.len == 0 {
        return false;
    }
    let bytes = state.len - header;
    if bytes % visible.len != 0 { return false; }
    let stride = bytes / visible.len;
    out[..header].move_from(state[..header]);
    for allow, i in visible {
        let at = header + i * stride;
        if allow {
            out[at..at + stride].move_from(state[at..at + stride]);
        } else {
            for &byte in out[at..at + stride] { byte = 0; }
        }
    }
    return true;
}

const EDGE: i64 = 1 << 50;
const SIDE: i64 = fps::RADIUS - 1;
const CENTER: i64 = fps::HEIGHT / 2;
const ANKLE: i64 = 100;

fn bounded(p: fps::Vec) -> bool {
    return p.x >= -EDGE &&
        p.x <= EDGE &&
        p.y >= -EDGE &&
        p.y <= EDGE &&
        p.z >= -EDGE &&
        p.z <= EDGE;
}

// Parameter t=1 is the endpoint. Contact with solid geometry at either
// endpoint blocks sight, just as a tie blocks a shot in fps::trace.
fn clear_segment(from: fps::Vec, to: fps::Vec, walls: const fps::Box[:]) -> bool {
    if !bounded(from) || !bounded(to) { return false; }
    let d = fps::Vec { to.x - from.x, to.y - from.y, to.z - from.z };
    for &wall in walls {
        let t = fps::entry(from, d, wall);
        if t >= 0.0 && t <= 1.0 { return false; }
    }
    return true;
}

// One bit per wall. A ray whose endpoints are both strictly on the
// same side of any wall plane cannot touch that wall. Equality stays in
// the candidate set to preserve closed-box endpoint and grazing hits.
struct Sides {
    left: u64 = 0,
    right: u64 = 0,
    below: u64 = 0,
    above: u64 = 0,
    under: u64 = 0,
    over: u64 = 0,
}

struct View {
    feet: fps::Vec = fps::Vec {},
    head: Sides = Sides {},
    samples: Sides = Sides {},
    count: i64 = -1,
}

fn classify(walls: const fps::Box[:], lo: fps::Vec, hi: fps::Vec) -> Sides {
    var sides = Sides {};
    if walls.len > 64 { return sides; }
    for &w, i in walls {
        let bit = (1 as u64) << i;
        if hi.x < w.lo.x { sides.left |= bit; }
        if lo.x > w.hi.x { sides.right |= bit; }
        if hi.y < w.lo.y { sides.below |= bit; }
        if lo.y > w.hi.y { sides.above |= bit; }
        if hi.z < w.lo.z { sides.under |= bit; }
        if lo.z > w.hi.z { sides.over |= bit; }
    }
    return sides;
}

// Prepare one view per actor after moving the world. All views and queries
// in a pass must use the same immutable, identically ordered walls. The
// direct test remains available for more than 64 walls and extreme positions.
fn prepare(feet: fps::Vec, walls: const fps::Box[:]) -> View {
    var v = View { feet: feet, count: walls.len, .. };
    if walls.len > 64 || !bounded(feet) { return v; }
    let head = fps::eye(feet);
    // The other six samples share one conservative bounding box.
    let lo = fps::Vec { feet.x - SIDE, feet.y - SIDE, feet.z + min(ANKLE, CENTER) };
    let hi = fps::Vec { feet.x + SIDE, feet.y + SIDE, feet.z + max(ANKLE, CENTER) };
    v.head = classify(walls, head, head);
    v.samples = classify(walls, lo, hi);
    return v;
}

inline fn outside(a: const Sides&, b: const Sides&) -> u64 {
    return (a.left & b.left) |
        (a.right & b.right) |
        (a.below & b.below) |
        (a.above & b.above) |
        (a.under & b.under) |
        (a.over & b.over);
}

const ALL: u64 = 0xffffffffffffffff;

fn clear_candidates(from: fps::Vec, to: fps::Vec, walls: const fps::Box[:], mask: u64) -> bool {
    if mask == ALL || walls.len > 64 {
        return clear_segment(from, to, walls);
    }
    if !bounded(from) || !bounded(to) { return false; }
    if mask == 0 { return true; }
    let d = fps::Vec { to.x - from.x, to.y - from.y, to.z - from.z };
    var bits = mask;
    while bits != 0 {
        let i = ctz(bits);
        if i >= walls.len { return false; }
        let t = fps::entry(from, d, walls[i]);
        if t >= 0.0 && t <= 1.0 { return false; }
        bits &= bits - 1;
    }
    return true;
}

fn test_body(
    eye: fps::Vec,
    feet: fps::Vec,
    walls: const fps::Box[:],
    max_mm: f64,
    head: u64,
    rest: u64
) -> bool {
    if !bounded(eye) || !bounded(feet) || !is_finite(max_mm) || max_mm <= 0.0 { return false; }
    let center = fps::Vec { feet.x, feet.y, feet.z + CENTER };
    let d = fps::Vec { center.x - eye.x, center.y - eye.y, center.z - eye.z };
    if fps::norm(d) > max_mm { return false; }
    if clear_candidates(eye, fps::eye(feet), walls, head) ||
        clear_candidates(eye, center, walls, rest) { return true; }
    let samples: fps::Vec[5] = [
        fps::Vec { feet.x, feet.y, feet.z + ANKLE },
        fps::Vec { feet.x + SIDE, feet.y, center.z },
        fps::Vec { feet.x - SIDE, feet.y, center.z },
        fps::Vec { feet.x, feet.y + SIDE, center.z },
        fps::Vec { feet.x, feet.y - SIDE, center.z },
    ];
    for target in samples {
        if clear_candidates(eye, target, walls, rest) { return true; }
    }
    return false;
}

// Sample a standing body's head, center, lower legs and four sides. This
// is a replication policy for static box maps, separate from the exact hit
// test. Small exposed slivers between samples can be missed.
fn body(eye: fps::Vec, feet: fps::Vec, walls: const fps::Box[:], max_mm: f64) -> bool {
    return test_body(eye, feet, walls, max_mm, ALL, ALL);
}

// Fast equivalent of body(fps::eye(viewer.feet), target.feet, walls, max_mm).
fn sees(viewer: const View&, target: const View&, walls: const fps::Box[:], max_mm: f64) -> bool {
    if viewer.count != walls.len ||
        target.count != walls.len ||
        viewer.feet.z > EDGE - fps::EYE_HEIGHT { return false; }
    let eye = fps::eye(viewer.feet);
    if walls.len > 64 {
        return body(eye, target.feet, walls, max_mm);
    }
    let all: u64 = if walls.len == 64 { ALL } else { ((1 as u64) << walls.len) - 1 };
    let head = all & ~outside(viewer.head, target.head);
    let rest = all & ~outside(viewer.head, target.samples);
    return test_body(eye, target.feet, walls, max_mm, head, rest);
}
