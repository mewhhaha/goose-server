import server.controller;

fn main() {
    var slots: prediction::Input<inputs::Move>[4] = [prediction::Input<inputs::Move> {}; 4];
    var p = controller::track(slots[..]);
    var none = controller::track(slots[..0]);
    var data: u8[inputs::MAX_PACKET] = [0; inputs::MAX_PACKET];
    let walls: fps::Box[1] = [fps::Box { fps::Vec { 600, -500, 0 }, fps::Vec { 601, 500, 3000 } }];
    let move = inputs::Move { dx: 1, fire: true, .. };
    assert(controller::input(p, data[..], move, walls[..]) == 0);
    let spawn = fps::Body {};
    assert(controller::reconcile(p, 1, spawn, false, 0, walls[..]) == 0);
    assert(controller::reconcile(none, 1, spawn, false, 0, walls[..]) == 0);
    assert(controller::input(none, data[..], move, walls[..]) == 0);
    assert(controller::input(p, data[..2], move, walls[..]) == 0);
    assert(controller::input(p, data[..], inputs::Move { dx: 2, .. }, walls[..]) == 0);
    assert(controller::input(p, data[..], move, walls[..], -2) == 0);
    assert(p.sender.newest == 0 && p.sent == 0);
    var server = inputs::Queue {};
    for _i in 3 {
        let n = controller::input(p, data[..], move, walls[..], 78);
        assert(n > 0 && inputs::receive(server, data[..n]));
    }
    assert(server.snapshot_ack == 78 && p.sent == 3 && p.pending.len == 3);
    var body = spawn;
    // The correction starts further from the wall. Replay only 2 and 3.
    body.pos.x = -100;
    let m = inputs::consume(server);
    assert(m.fire && server.processed == 1);
    fps::step(body, m.dx, m.dy, m.jump, walls[..]);
    assert(controller::reconcile(p, 1, body, true, server.processed, walls[..]) == 2);
    for _i in 2 {
        fps::step(body, 1, 0, false, walls[..]);
    }
    assert(p.body.pos.x == body.pos.x && p.confirmed == 1 && p.corrections == 1);
    for _i in 3 {
        assert(controller::input(p, data[..], move, walls[..]) > 0);
    }
    assert(p.body.pos.x <= 300 && p.resets == 1 && p.pending.len == 1);
    assert(controller::reconcile(p, 2, spawn, true, 3, walls[..]) == 0);
    assert(p.life == 2 && p.body.pos.x == 0 && p.pending.len == 0);
    assert(p.sender.newest == 6 && p.sender.count == 0);
    assert(controller::input(p, data[..], move, walls[..]) == inputs::HEADER + inputs::MOVE_SIZE);
    assert(p.sender.newest == 7 && p.sender.count == 1);
    controller::reset(p);
    assert(p.life == 0 && p.sender.newest == 0 && p.sent == 7);
    print("controller tests passed");
}
