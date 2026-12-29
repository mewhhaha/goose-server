import std;
import math;
import server.fps;

fn point(x: i64, y: i64, z: i64) -> fps::Vec {
    fps::Vec { x, y, z }
}

fn movement() {
    var b = fps::Body {};
    for i in 60 {
        fps::step(b, 1, 0, false, []);
        assert(b.velocity.x == min((i + 1) * 20, fps::RUN_SPEED));
        assert(b.pos.y == 0 && b.pos.z == 0 && b.grounded);
    }
    assert(b.pos.x == 5800);
    for _i in 4 { fps::step(b, 0, 0, false, []); }
    assert(b.velocity.x == 0 && b.pos.x == 5950);
    for _i in 60 {
        fps::step(b, -999, 44, false, []);
    }
    assert(b.velocity.x == -70 && b.velocity.y == 70);
    // Direction changes cannot briefly exceed the straight-line limit.
    for i in 500 {
        fps::step(b, (i / 9) % 3 - 1, (i / 7) % 3 - 1, false, []);
        let v = b.velocity;
        assert(v.x * v.x + v.y * v.y <= fps::RUN_SPEED * fps::RUN_SPEED);
    }
}

fn jumps() {
    var b = fps::Body {};
    var peak: i64 = 0;
    for tick in 1..58 {
        // Holding jump must never restart an airborne jump.
        fps::step(b, 0, 0, true, []);
        assert(b.pos.z == (171 - 3 * tick) * tick / 2);
        assert(b.grounded == (tick == 57));
        peak = max(peak, b.pos.z);
    }
    assert(peak == 1218 && b.velocity.z == 0);
    let ceiling: fps::Box[1] = [fps::Box { point(-900, -900, 1850), point(900, 900, 1851) }];
    fps::step(b, 0, 0, true, ceiling[..]);
    assert(b.pos.z == 50 && !b.grounded && b.velocity.z == 0);
    fps::step(b, 0, 0, true, ceiling[..]);
    assert(b.pos.z == 47 && b.velocity.z == -3);
    b = fps::Body { pos: point(0, 0, 900), .. };
    fps::step(b, 0, 0, true, []);
    assert(b.pos.z == 897 && !b.grounded);
    let platform: fps::Box[1] = [fps::Box { point(-100, -100, 500), point(100, 100, 501) }];
    b.velocity.z = -500;
    fps::step(b, 0, 0, false, platform[..]);
    assert(b.pos.z == 501 && b.grounded && b.velocity.z == 0);
    for _i in 6 {
        fps::step(b, 1, 0, false, platform[..]);
    }
    assert(b.pos.x == 400 && !b.grounded);
    fps::step(b, 0, 0, false, platform[..]);
    assert(b.pos.z == 498 && b.velocity.x == 100);
    for _i in 20 {
        fps::step(b, 0, 0, false, platform[..]);
    }
    assert(b.pos.z == 0 && b.grounded && b.velocity.z == 0);
}

fn collisions() {
    let wall = fps::Box { point(350, -1000, 0), point(351, 1000, 3000) };
    let cross = fps::Box { point(-1000, 350, 0), point(1000, 351, 3000) };
    let xy: fps::Box[2] = [wall, cross];
    let yx: fps::Box[2] = [cross, wall];
    var b = fps::Body { velocity: point(70, 70, 0), .. };
    fps::step(b, 1, 1, false, xy[..1]);
    assert(b.pos.x == 50 && b.pos.y == 70 && b.velocity.x == 0 && b.velocity.y == 70);
    assert(fps::can_stand(b.pos, xy[..1]) && !fps::can_stand(point(51, 70, 0), xy[..1]));
    fps::step(b, 1, 1, false, xy[..1]);
    assert(b.pos.x == 50 && b.pos.y == 140);
    fps::step(b, -1, 1, false, xy[..1]);
    assert(b.pos.x < 50);
    // Both walls are one mm thick. A fast external impulse must hit the
    // same corner regardless of wall order, without tunneling.
    var a = fps::Body { velocity: point(20000, 20000, 0), .. };
    b = a;
    fps::step(a, 0, 0, false, xy[..]);
    fps::step(b, 0, 0, false, yx[..]);
    assert(a.pos.x == 50 && a.pos.y == 50 && a.velocity.x == 0 && a.velocity.y == 0);
    assert(a.pos.x == b.pos.x && a.pos.y == b.pos.y);
    let corner: fps::Box[1] = [fps::Box { point(-351, -351, 0), point(-350, -350, 3000) }];
    b = fps::Body { velocity: point(-20000, -20000, 0), .. };
    fps::step(b, 0, 0, false, corner[..]);
    assert(b.pos.x == -50 && b.pos.y == -50);
    // A tangent corner shares a single instant and leaves the path clear.
    let tangent: fps::Box[1] = [fps::Box { point(350, -251, 0), point(351, -250, 3000) }];
    b = fps::Body { velocity: point(70, 70, 0), .. };
    fps::step(b, 1, 1, false, tangent[..]);
    assert(b.pos.x == 70 && b.pos.y == 70);
    // Invalid spawn locations never become an opportunity to jump.
    fps::step(b, 1, 1, true, xy[..]);
    assert(b.pos.x == 70 && b.pos.y == 70 && b.pos.z == 0 && !b.grounded);
    assert(!fps::can_stand(point(0, 0, -1), []));
}

fn hitscan() {
    let origin = fps::eye(fps::Vec {});
    assert(origin.z == 1600);
    let close = fps::hitbox(point(2000, 0, 0));
    let far = fps::hitbox(point(4000, 0, 0));
    let axis = point(51, 0, 0);
    let empty = fps::Box { fps::Vec {}, fps::Vec {} };
    let reversed = fps::Box { close.hi, close.lo };
    let targets: fps::Box[5] = [empty, far, close, close, reversed];
    assert(fps::ray(origin, axis, close, 1700.0) == 1700.0);
    assert(fps::ray(origin, axis, close, 1699.999) < 0.0);
    assert(fps::ray(origin, axis, reversed, 5000.0) < 0.0);
    assert(fps::ray(origin, point(-1, 0, 0), close, 5000.0) < 0.0);
    assert(fps::ray(point(2000, 0, 10), axis, close, 0.0) == 0.0);
    assert(fps::ray(point(2000, 0, 10), fps::Vec {}, close, 5000.0) < 0.0);
    assert(fps::ray(point(0, 300, 10), axis, close, 1700.0) == 1700.0);
    assert(fps::ray(point(0, 301, 10), axis, close, 5000.0) < 0.0);
    assert(fps::ray(point(2000, 0, 2500), point(0, 0, -8), close, 1000.0) == 700.0);
    assert(fps::ray(origin, axis, close, NAN) < 0.0);
    assert(fps::ray(origin, axis, close, -1.0) < 0.0);
    let diagonal = fps::Box { point(300, 400, 0), point(350, 450, 1800) };
    assert(fps::ray(origin, point(3, 4, 0), diagonal, 500.0) == 500.0);
    assert(fps::ray(origin, point(27, 36, 0), diagonal, 499.0) < 0.0);
    assert(fps::trace(origin, axis, [], targets[..], 1700.0) == 2);
    assert(fps::trace(origin, axis, [], targets[..], 1699.999) < 0);
    assert(fps::trace(origin, axis, [], [], 5000.0) < 0);
    assert(fps::trace(origin, axis, [], targets[..], INF) < 0);
    assert(fps::trace(origin, fps::Vec {}, [], targets[..], 5000.0) < 0);
    let cover = fps::Box { point(1200, -1, 1550), point(1201, 1, 1650) };
    let walls: fps::Box[3] = [cover, close, far];
    assert(fps::trace(origin, axis, walls[..1], targets[..], 5000.0) < 0);
    assert(fps::trace(origin, axis, walls[1..], targets[..], 5000.0) < 0);
    assert(fps::trace(origin, axis, walls[2..], targets[..], 5000.0) == 2);
}

fn main() {
    movement();
    jumps();
    collisions();
    hitscan();
    print("fps tests passed");
}
