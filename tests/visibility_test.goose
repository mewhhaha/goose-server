import server.visibility;

fn main() {
    var before: u8[8] = [
        8, 9, 10, 11, 12, 13, 14, 15
    ];
    var after: u8[8] = [7; 8];
    let show: bool[3] = [true, false, true];
    assert(!visibility::project(after[..], before[..], -1, show[..]));
    assert(!visibility::project(after[..], before[..], 1, show[..]));
    assert(!visibility::project(after[..7], before[..], 2, show[..]));
    assert(!visibility::project(after[..], before[..], 2, []));
    assert(!visibility::project(after[..], before[..], 8, show[..]));
    assert(after[0] == 7 && after[7] == 7);
    assert(visibility::project(after[..], before[..], 2, show[..]));
    assert(after[..] == "\x08\x09\x0a\x0b\x00\x00\x0e\x0f");
    assert(before[4] == 12 && visibility::project(before[..], before[..], 2, show[..]));
    assert(before[..] == after[..]);

    let eye = fps::Vec { 0, 0, 1600 };
    let target = fps::Vec { 2000, 0, 0 };
    var walls: fps::Box[1] = [
        fps::Box { fps::Vec { 1000, -1000, 0 }, fps::Vec { 1020, 1000, 2000 } }
    ];
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    assert(!visibility::body(eye, target, walls[..], 3000.0));
    assert(visibility::body(eye, target, [], 3000.0));
    assert(!visibility::body(eye, target, [], 2000.0));
    walls[0].hi.z = 1400;
    assert(visibility::body(eye, target, walls[..], 3000.0));
    walls[0].hi.z = 2000;
    walls[0].hi.y = 35;
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    assert(visibility::body(eye, target, walls[..], 3000.0));
    walls[0].lo.x = 2000;
    walls[0].hi.x = 3000;
    assert(!visibility::clear_segment(eye, fps::eye(target), walls[..]));
    walls[0].lo.x = 2001;
    assert(visibility::clear_segment(eye, fps::eye(target), walls[..]));
    print("visibility tests passed");
}
