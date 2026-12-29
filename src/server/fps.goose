// A 60 Hz player controller and point hitscan. World positions are integer
// millimetres. Positive z points up. Aim vectors need no normalization.
namespace fps;

import std;
import math;

const RADIUS: i64 = 300;
const HEIGHT: i64 = 1800;
const EYE_HEIGHT: i64 = 1600;
const RUN_SPEED: i64 = 100;
const JUMP_SPEED: i64 = 84;
const GRAVITY: i64 = 3;
const TERMINAL_SPEED: i64 = 520;

struct Vec {
    x: i64 = 0,
    y: i64 = 0,
    z: i64 = 0,
}

struct Box {
    lo: Vec,
    hi: Vec,
}

struct Body {
    pos: Vec = Vec {},
    velocity: Vec = Vec {},
    grounded: bool = true,
}

fn eye(feet: Vec) -> Vec {
    return Vec { feet.x, feet.y, feet.z + EYE_HEIGHT };
}

// Feet are centered on the bottom face. All map and hit boxes must have
// positive volume, so a zero-filled entry also represents an absent target.
fn hitbox(feet: Vec) -> Box {
    let lo = Vec { feet.x - RADIUS, feet.y - RADIUS, feet.z };
    let hi = Vec { feet.x + RADIUS, feet.y + RADIUS, feet.z + HEIGHT };
    return Box { lo, hi };
}

inline fn solid(b: const Box&) -> bool {
    return b.lo.x < b.hi.x && b.lo.y < b.hi.y && b.lo.z < b.hi.z;
}

// -1 overlaps a solid, 0 is clear in mid-air, 1 has support. Check the
// actual contact, including platforms, before allowing a jump.
fn footing(feet: Vec, walls: const Box[:]) -> i64 {
    // Leave room for box extents and motion, with exact integer mm in f64.
    let limit: i64 = 1 << 50;
    if feet.x < -limit ||
        feet.x > limit ||
        feet.y < -limit ||
        feet.y > limit ||
        feet.z < 0 ||
        feet.z > limit { return -1; }
    let body = hitbox(feet);
    var supported = feet.z == 0;
    for &w in walls {
        if !solid(w) ||
            body.hi.x <= w.lo.x ||
            body.lo.x >= w.hi.x ||
            body.hi.y <= w.lo.y ||
            body.lo.y >= w.hi.y { continue; }
        if body.hi.z > w.lo.z && body.lo.z < w.hi.z { return -1; }
        if body.lo.z == w.hi.z { supported = true; }
    }
    return if supported { 1 } else { 0 };
}

// Spawn/teleport check. Airborne positions are allowed.
fn can_stand(feet: Vec, walls: const Box[:]) -> bool {
    return footing(feet, walls) >= 0;
}

// A swept box intersects another during the overlap of their three axis
// time intervals. Retain the entry and exit as fractions of this step, so
// equal-time contacts stay exact even at a corner or with reordered walls.
struct Contact {
    enter: i64 = -1,
    divisor: i64 = 1,
    leave: i64 = 2,
    leaving_divisor: i64 = 1,
    axes: i64 = 0,
}

fn interval(
    c: Contact&,
    bit: i64,
    lo: i64,
    hi: i64,
    delta: i64,
    wall_lo: i64,
    wall_hi: i64
) -> bool {
    if delta == 0 {
        return hi > wall_lo && lo < wall_hi;
    }
    let speed = abs(delta);
    var enter: i64 = -1;
    var leave: i64 = -1;
    if delta > 0 {
        if lo >= wall_hi || hi + delta < wall_lo { return false; }
        if hi <= wall_lo { enter = wall_lo - hi; }
        if lo + delta >= wall_hi { leave = wall_hi - lo; }
    } else {
        if hi <= wall_lo || lo + delta > wall_hi { return false; }
        if lo >= wall_hi { enter = lo - wall_hi; }
        if hi + delta <= wall_lo { leave = hi - wall_lo; }
    }
    if enter >= 0 {
        let diff = enter * c.divisor - c.enter * speed;
        if diff > 0 {
            c.enter = enter;
            c.divisor = speed;
            c.axes = bit;
        } else if diff == 0 {
            c.axes |= bit;
        }
    }
    if leave >= 0 && leave * c.leaving_divisor < c.leave * speed {
        c.leave = leave;
        c.leaving_divisor = speed;
    }
    // Contact at just one instant while passing a corner is a graze.
    return c.enter * c.leaving_divisor < c.leave * c.divisor;
}

fn sweep(pos: Vec, move: Vec, walls: const Box[:]) -> Contact {
    let box = hitbox(pos);
    var best = Contact { enter: 2, .. };
    if move.z < 0 && pos.z + move.z <= 0 {
        best = Contact { enter: pos.z, divisor: -move.z, axes: 4, .. };
    }
    for &w in walls {
        if !solid(w) { continue; }
        var c = Contact {};
        if !interval(c, 1, box.lo.x, box.hi.x, move.x, w.lo.x, w.hi.x) ||
            !interval(c, 2, box.lo.y, box.hi.y, move.y, w.lo.y, w.hi.y) ||
            !interval(c, 4, box.lo.z, box.hi.z, move.z, w.lo.z, w.hi.z) { continue; }
        if c.axes == 0 { continue; }
        let diff = c.enter * best.divisor - best.enter * c.divisor;
        if diff < 0 { best = c; }
        else if diff == 0 { best.axes |= c.axes; }
    }
    return best;
}

// Stop at the first contact, cancel only the blocked components, and
// consume the remaining tangential displacement. Every collision removes
// at least one moving axis. Three sweeps therefore bound the work.
fn slide(b: Body&, walls: const Box[:]) {
    var move = b.velocity;
    for _pass in 3 {
        if move.x == 0 && move.y == 0 && move.z == 0 { return; }
        let c = sweep(b.pos, move, walls);
        if c.axes == 0 {
            b.pos.x += move.x;
            b.pos.y += move.y;
            b.pos.z += move.z;
            return;
        }
        let dx = move.x * c.enter / c.divisor;
        let dy = move.y * c.enter / c.divisor;
        let dz = move.z * c.enter / c.divisor;
        b.pos.x += dx;
        b.pos.y += dy;
        b.pos.z += dz;
        move.x -= dx;
        move.y -= dy;
        move.z -= dz;
        if (c.axes & 1) != 0 {
            move.x = 0;
            b.velocity.x = 0;
        }
        if (c.axes & 2) != 0 {
            move.y = 0;
            b.velocity.y = 0;
        }
        if (c.axes & 4) != 0 {
            move.z = 0;
            b.velocity.z = 0;
        }
    }
}

// Accelerate toward the desired horizontal velocity by at most one fixed
// increment. Rounding toward zero keeps diagonals within the speed budget.
fn steer(v: Vec&, dx: i64, dy: i64, grounded: bool) {
    let idle = dx == 0 && dy == 0;
    if idle && !grounded { return; }
    let speed = if dx != 0 && dy != 0 { 70 } else { RUN_SPEED };
    let ax = clamp(dx, -1, 1) * speed - v.x;
    let ay = clamp(dy, -1, 1) * speed - v.y;
    let accel = if !grounded { 4 } else if idle { 25 } else { 20 };
    let squared = ax * ax + ay * ay;
    if squared <= accel * accel {
        v.x += ax;
        v.y += ay;
    } else {
        let length = isqrt(squared - 1) + 1;
        v.x += ax * accel / length;
        v.y += ay * accel / length;
    }
}

// Advance exactly one 60 Hz step. Velocity is in mm per step. Only accept
// player intent from the wire. The server owns positions and velocities.
fn step(b: Body&, dx: i64, dy: i64, jump: bool, walls: const Box[:]) {
    let start = footing(b.pos, walls);
    if start < 0 {
        b.velocity = Vec {};
        b.grounded = false;
        return;
    }
    // Leave ample room for game-authored impulses while bounding squared
    // speeds and cross-products in the integer sweep.
    b.velocity.x = clamp(b.velocity.x, -1000000, 1000000);
    b.velocity.y = clamp(b.velocity.y, -1000000, 1000000);
    b.velocity.z = clamp(b.velocity.z, -TERMINAL_SPEED, 1000000);
    let grounded = start == 1 && b.velocity.z <= 0;
    steer(b.velocity, dx, dy, grounded);
    if grounded {
        b.velocity.z = if jump { JUMP_SPEED } else { 0 };
    } else {
        b.velocity.z = max(-TERMINAL_SPEED, b.velocity.z - GRAVITY);
    }
    slide(b, walls);
    b.grounded = b.velocity.z <= 0 && footing(b.pos, walls) == 1;
}

// Intersect a closed box with the ray origin + t * aim. Keeping the same
// unscaled parameter across all boxes avoids renormalizing for each player.
fn slab(
    origin: i64,
    aim: i64,
    lo: i64,
    hi: i64,
    first: f64&,
    last: f64&
) -> bool {
    if aim == 0 {
        return origin >= lo && origin <= hi;
    }
    let start: f64 = origin;
    let a = (lo - start) / aim;
    let b = (hi - start) / aim;
    let near = min(a, b);
    let far = max(a, b);
    if near > first { first = near; }
    if far < last { last = far; }
    return first <= last;
}

fn entry(origin: Vec, aim: Vec, bounds: const Box&) -> f64 {
    if !solid(bounds) { return -1.0; }
    var first: f64 = 0.0;
    var last: f64 = INF;
    if !slab(origin.x, aim.x, bounds.lo.x, bounds.hi.x, first, last) ||
        !slab(origin.y, aim.y, bounds.lo.y, bounds.hi.y, first, last) ||
        !slab(origin.z, aim.z, bounds.lo.z, bounds.hi.z, first, last) { return -1.0; }
    return first;
}

fn norm(aim: Vec) -> f64 {
    let x: f64 = aim.x;
    let y: f64 = aim.y;
    let z: f64 = aim.z;
    return sqrt(x * x + y * y + z * z);
}

// Return the first distance in mm, including zero from inside a box.
// The maximum range is inclusive. A zero direction always misses.
fn ray(origin: Vec, aim: Vec, bounds: Box, max_mm: f64) -> f64 {
    if !is_finite(max_mm) || max_mm < 0.0 { return -1.0; }
    let length = norm(aim);
    if length == 0.0 { return -1.0; }
    let t = entry(origin, aim, bounds);
    // Compare in parameter space first. For example (1700 / 51) * 51
    // rounds just above 1700 even though the endpoint lies on the box.
    if t < 0.0 || t > max_mm / length { return -1.0; }
    return min(t * length, max_mm);
}

// Exclude the shooter when constructing targets. Walls win exact ties,
// then the lower target index wins. A miss returns -1.
fn trace(
    origin: Vec,
    aim: Vec,
    walls: const Box[:],
    targets: const Box[:],
    max_mm: f64
) -> i64 {
    if !is_finite(max_mm) || max_mm < 0.0 { return -1; }
    let length = norm(aim);
    if length == 0.0 { return -1; }
    let limit = max_mm / length;
    var first: f64 = INF;
    for &wall in walls {
        let t = entry(origin, aim, wall);
        if t >= 0.0 { first = min(first, t); }
    }
    var hit: i64 = -1;
    for &target, i in targets {
        let t = entry(origin, aim, target);
        if t >= 0.0 && t < first && t <= limit {
            first = t;
            hit = i;
        }
    }
    return hit;
}
