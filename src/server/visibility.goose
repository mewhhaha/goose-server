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

fn bounded(p: fps::Vec) -> bool {
    let edge: i64 = 1 << 50;
    return p.x >= -edge &&
        p.x <= edge &&
        p.y >= -edge &&
        p.y <= edge &&
        p.z >= -edge &&
        p.z <= edge;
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

// Sample a standing body's head, center, lower legs and four sides. This
// is a replication policy for static box maps, separate from the exact hit
// test. Small exposed slivers between samples can be missed.
fn body(eye: fps::Vec, feet: fps::Vec, walls: const fps::Box[:], max_mm: f64) -> bool {
    if !bounded(eye) || !bounded(feet) || !is_finite(max_mm) || max_mm <= 0.0 { return false; }
    let center = fps::Vec { feet.x, feet.y, feet.z + fps::HEIGHT / 2 };
    let d = fps::Vec { center.x - eye.x, center.y - eye.y, center.z - eye.z };
    if fps::norm(d) > max_mm { return false; }
    if clear_segment(eye, fps::eye(feet), walls) || clear_segment(eye, center, walls) { return true; }
    let offset = fps::RADIUS - 1;
    let samples: fps::Vec[5] = [
        fps::Vec { feet.x, feet.y, feet.z + 100 },
        fps::Vec { feet.x + offset, feet.y, center.z },
        fps::Vec { feet.x - offset, feet.y, center.z },
        fps::Vec { feet.x, feet.y + offset, center.z },
        fps::Vec { feet.x, feet.y - offset, center.z },
    ];
    for target in samples {
        if clear_segment(eye, target, walls) { return true; }
    }
    return false;
}
