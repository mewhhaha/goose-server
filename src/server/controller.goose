// Local movement prediction and authoritative correction. The same fps::step
// runs on both peers. Replay movement only, never shots, damage or effects.
namespace controller;

import std;
import server.fps;
import server.inputs;
import server.prediction;

struct Player {
    pending: prediction::Queue<inputs::Move>,
    sender: inputs::Sender = inputs::Sender {},
    body: fps::Body = fps::Body {},
    life: u32 = 0,
    sent: i64 = 0,
    confirmed: i64 = 0,
    replayed: i64 = 0,
    corrections: i64 = 0,
    resets: i64 = 0,
}

fn track(slots: prediction::Input<inputs::Move>[:]) -> Player {
    return Player { pending: prediction::track(slots), .. };
}

// Reset connection-local sequences after a reconnect. Counters stay valid.
fn reset(p: Player&) {
    prediction::reset(p.pending);
    p.sender = inputs::Sender {};
    p.body = fps::Body {};
    p.life = 0;
}

fn predict(p: Player&, m: inputs::Move, walls: const fps::Box[:]) {
    fps::step(p.body, m.dx, m.dy, m.jump, walls);
}

// Call once per local step, then send the returned prefix as one update.
// Keep the new prediction even if this individual datagram is dropped.
// The next two packets carry redundant copies. A stalled client can keep
// sending input and request a full state without an unbounded queue.
fn input(p: Player&, out: u8[:], m: inputs::Move, walls: const fps::Box[:], ack: i64 = -1) -> i64 {
    if p.life == 0 ||
        p.pending.slots.len == 0 ||
        !inputs::valid(m) ||
        out.len < inputs::MAX_PACKET ||
        ack < -1 { return 0; }
    let seq = inputs::push(p.sender, m);
    if p.pending.len == p.pending.slots.len {
        prediction::reset(p.pending);
        p.resets++;
    }
    assert(prediction::save(p.pending, seq, m));
    predict(p, m, walls);
    p.sent++;
    return inputs::encode(p.sender, out, ack);
}

// Use only newer, fully validated snapshots. The first state and each
// respawn replace the whole prediction history. A confirmation includes
// lost moves skipped by the authority. Return the number replayed.
fn reconcile(
    p: Player&,
    life: u32,
    body: fps::Body,
    ready: bool,
    processed: u32,
    walls: const fps::Box[:]
) -> i64 {
    let old = p.body.pos;
    let changed = p.life != life || life == 0;
    if changed {
        // Suppress redundant copies from a prior life while keeping the
        // connection's monotonic sequence for new input.
        p.sender.count = 0;
        prediction::reset(p.pending);
    } else if ready {
        p.confirmed += prediction::confirm(p.pending, processed);
    }
    p.life = life;
    p.body = body;
    for i in p.pending.len {
        let item = prediction::pending(p.pending, i);
        assert(item);
        predict(p, item.command, walls);
    }
    p.replayed += p.pending.len;
    if !changed && (old.x != p.body.pos.x || old.y != p.body.pos.y || old.z != p.body.pos.z) {
        p.corrections++;
    }
    return p.pending.len;
}
