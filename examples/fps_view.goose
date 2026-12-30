// One latest-only datagram per recipient. All observers can interpolate
// visible bodies. Only the owner receives the state needed for prediction.
namespace fpsview;

import std;
import binary;
import server.delta;
import server.visibility;
import shooter;

const HEADER: i64 = 24;
const STRIDE: i64 = 15;
const SIZE: i64 = HEADER + STRIDE * shooter::PLAYERS;
const OWNER: i64 = 16;
const MAX_PACKET: i64 = SIZE + delta::HEADER + OWNER;
const MAX_XY: i64 = 10000;
const MAX_Z: i64 = 6000;
const MAX_DZ: i64 = MAX_Z + fps::HEIGHT;
const RANGE_MM: i64 = 30000;

fn size(slots: i64) -> i64 {
    return if slots > 0 && slots <= shooter::PLAYERS { HEADER + slots * STRIDE } else { 0 };
}

inline fn put16(out: u8[:], at: i64, v: i64) {
    out[at] = v as! u8;
    out[at + 1] = (v >> 8) as! u8;
}

inline fn inside(pos: fps::Vec) -> bool {
    return pos.x >= -MAX_XY &&
        pos.x <= MAX_XY &&
        pos.y >= -MAX_XY &&
        pos.y <= MAX_XY &&
        pos.z >= 0 &&
        pos.z <= MAX_Z;
}

// Serialize shared fields once per snapshot. This arena fits in signed
// 16-bit millimetres. Never truncate a larger map to fit this layout.
fn prepare(w: const shooter::World&, out: u8[:], slots: i64, views: visibility::View[:]) {
    const assert MAX_PACKET <= wire::MAX_UPDATE, "snapshot exceeds the game MTU";
    const assert MAX_XY <= 32767 && MAX_Z <= 32767, "GV positions must fit signed i16";
    assert(size(slots) > 0 && out.len == size(slots));
    assert(views.len == 0 || views.len == slots);
    out[0] = 'G';
    out[1] = 'V';
    out[2] = 1;
    out[3] = slots as u8;
    lockstep::put_turn(out, 4, w.turn);
    wire::put32(out, 12, w.shots);
    wire::put32(out, 16, w.hits);
    wire::put32(out, 20, w.kills);
    let absent: u8[STRIDE] = [0; STRIDE];
    for &a, i in w.actors[..slots] {
        let p = HEADER + i * STRIDE;
        if !a.online {
            out[p..p + STRIDE].copy_from(absent[..]);
            continue;
        }
        let pos = a.body.pos;
        assert(inside(pos));
        if views.len > 0 {
            views[i] = visibility::prepare(pos, shooter::WALLS[..]);
        }
        wire::put32(out, p, a.life);
        wire::put32(out, p + 4, a.score);
        put16(out, p + 8, pos.x);
        put16(out, p + 10, pos.y);
        put16(out, p + 12, pos.z);
        out[p + 14] = a.health as u8;
    }
}

// prepare() bounds all online positions. Even opposite corners fit in
// range, so no candidate walls means the first (head) ray is enough.
inline fn visible(a: const visibility::View&, b: const visibility::View&) -> bool {
    const assert 8 * MAX_XY * MAX_XY + MAX_DZ * MAX_DZ <= RANGE_MM * RANGE_MM, "arena exceeds sight range";
    let count = shooter::WALLS.len;
    if a.count != count || b.count != count { return false; }
    if count < 64 && visibility::outside(a.head, b.head) == ((1 as u64) << count) - 1 {
        return true;
    }
    return visibility::sees(a, b, shooter::WALLS[..], RANGE_MM);
}

// Project a matching state and views from prepare(). Copy once, then
// clear all offline and occluded records before private delta encoding.
fn project(
    w: const shooter::World&,
    views: const visibility::View[:],
    viewer: i64,
    state: const u8[:],
    out: u8[:]
) -> i64 {
    if viewer < 0 ||
        viewer >= views.len ||
        views.len > shooter::PLAYERS ||
        !w.actors[viewer].online ||
        state.len != size(views.len) ||
        out.len != state.len { return -1; }
    var hidden: i64 = 0;
    let absent: u8[STRIDE] = [0; STRIDE];
    out.move_from(state);
    for &a, i in w.actors[..views.len] {
        if i == viewer || (a.online && visible(views[viewer], views[i])) { continue; }
        if a.online { hidden++; }
        let p = HEADER + i * STRIDE;
        out[p..p + STRIDE].copy_from(absent[..]);
    }
    return hidden;
}

// The trailer binds input confirmation to one seat and GD frame. This
// checksum detects accidental mixups. Authentication belongs to QUIC.
fn tag(packet: const u8[:], at: i64) -> u32 {
    return lockstep::checksum(packet[at..at + 12]) ^ binary::u32le(packet, 4) ^ binary::u32le(packet, 20);
}

fn finish(packet: u8[:], at: i64, a: const shooter::Actor&, seat: i64) -> i64 {
    const assert fps::RUN_SPEED <= 127, "GV horizontal speed must fit signed i8";
    const assert fps::JUMP_SPEED <= 32767 && fps::TERMINAL_SPEED <= 32768, "GV vertical speed must fit signed i16";
    const assert shooter::INTERVAL <= 255, "GV shot cooldown must fit u8";
    assert(a.online && seat >= 0 && seat < shooter::PLAYERS);
    assert(at >= delta::HEADER && at + OWNER <= packet.len);
    let v = a.body.velocity;
    wire::put32(packet, at, a.processed);
    packet[at + 4] = v.x as! u8;
    packet[at + 5] = v.y as! u8;
    put16(packet, at + 6, v.z);
    packet[at + 8] = seat as u8;
    packet[at + 9] = a.cooldown as u8;
    var flags: u8 = 0;
    if a.ready { flags |= 1; }
    if a.body.grounded { flags |= 2; }
    packet[at + 10] = flags;
    packet[at + 11] = 1;
    wire::put32(packet, at + 12, tag(packet, at));
    return at + OWNER;
}

// Validate in scratch before committing either the new baseline or world.
// A missing baseline requests a fresh frame without damaging the cache.
fn install(
    w: shooter::World&,
    cache: delta::Cache&,
    packet: const u8[:],
    scratch: u8[:],
    seat: i64,
    slots: i64
) -> bool {
    if seat < 0 ||
        seat >= slots ||
        size(slots) == 0 ||
        packet.len < delta::HEADER + OWNER ||
        packet.len > MAX_PACKET { return false; }
    let at = packet.len - OWNER;
    let flags = packet[at + 10];
    if !delta::valid_header(packet[..at]) ||
        packet[at + 8] != seat ||
        packet[at + 9] > shooter::INTERVAL ||
        flags > 3 ||
        packet[at + 11] != 1 ||
        binary::u32le(packet, at + 12) != tag(packet, at) { return false; }
    let number = binary::u32le(packet, 4);
    if cache.ready && !delta::newer(number, cache.latest) { return false; }
    let base = binary::u32le(packet, 8);
    let n = delta::decode(scratch, packet[..at], base, delta::lookup(cache, base));
    if n != size(slots) ||
        scratch[0] != 'G' ||
        scratch[1] != 'V' ||
        scratch[2] != 1 ||
        scratch[3] != slots { return false; }
    var next = shooter::World {};
    next.turn = binary::u64le(scratch, 4) as! i64;
    if next.turn < 0 { return false; }
    next.shots = binary::u32le(scratch, 12);
    next.hits = binary::u32le(scratch, 16);
    next.kills = binary::u32le(scratch, 20);
    for &a, i in next.actors[..slots] {
        let p = HEADER + i * STRIDE;
        a.life = binary::u32le(scratch, p);
        if a.life == 0 {
            for b in scratch[p + 4..p + STRIDE] {
                if b != 0 { return false; }
            }
            continue;
        }
        a.online = true;
        a.score = binary::u32le(scratch, p + 4);
        a.health = scratch[p + 14];
        let pos = fps::Vec {
            binary::u16le(scratch, p + 8) as! i16,
            binary::u16le(scratch, p + 10) as! i16,
            binary::u16le(scratch, p + 12) as! i16
        };
        if a.health < 1 ||
            a.health > 100 ||
            !inside(pos) ||
            !fps::can_stand(pos, shooter::WALLS[..]) { return false; }
        a.body.pos = pos;
    }
    let me .= next.actors[seat];
    me.processed = binary::u32le(packet, at);
    me.ready = flags & 1 != 0;
    me.body.grounded = flags & 2 != 0;
    me.cooldown = packet[at + 9];
    let velocity = fps::Vec {
        packet[at + 4] as! i8,
        packet[at + 5] as! i8,
        binary::u16le(packet, at + 6) as! i16
    };
    if !me.online ||
        abs(velocity.x) > fps::RUN_SPEED ||
        abs(velocity.y) > fps::RUN_SPEED ||
        velocity.z < -fps::TERMINAL_SPEED ||
        velocity.z > fps::JUMP_SPEED { return false; }
    me.body.velocity = velocity;
    if !delta::remember(cache, number, scratch[..n]) { return false; }
    w = next;
    return true;
}

// The server trusts only its own cached view of the acknowledged life.
fn receive(
    peer: shooter::Peer&,
    data: const u8[:],
    view: i64,
    cache: const delta::Cache&,
    slot: i64
) -> bool {
    if slot < 0 || slot >= shooter::PLAYERS || !inputs::receive(peer.queue, data) { return false; }
    let ack = peer.queue.snapshot_ack;
    var life: u32 = 0;
    if ack >= 0 && ack <= 0xffffffff {
        let baseline = delta::lookup(cache, ack as u32);
        let at = HEADER + slot * STRIDE;
        if baseline.len >= at + STRIDE {
            life = binary::u32le(baseline, at);
        }
    }
    shooter::stamp(peer, view, life);
    return true;
}
