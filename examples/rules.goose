// The example's entire application protocol. UPDATE in is one direction,
// UPDATE out is an array of 8-byte players. MESSAGE in is "tag", out is
// the result. The sample ticket is a version marker, not a credential.
namespace arena;

import std;
import binary;
import os;
import server.address;

const CAPACITY: i64 = 32;
const WIDTH: i64 = 52;
const HEIGHT: i64 = 15;
const HZ: i64 = 60;
const SNAPSHOT_HZ: i64 = 20;
let TICKET: const u8[:] = "tag-v1";

struct Position {
    x: i64 = 0,
    y: i64 = 0
}

fn distance(a: Position, b: Position) -> i64 {
    abs(a.x - b.x) + abs(a.y - b.y)
}

fn direction(key: u8) -> bool {
    return key == 'w' ||
        key == 'a' ||
        key == 's' ||
        key == 'd' ||
        key == 'x';
}

fn move(p: Position&, key: u8) {
    if key == 'w' { p.y = max(0, p.y - 1); }
    if key == 'a' { p.x = max(0, p.x - 1); }
    if key == 's' { p.y = min(HEIGHT - 1, p.y + 1); }
    if key == 'd' { p.x = min(WIDTH - 1, p.x + 1); }
}

fn encode(out: u8[>..]&, id: u32, p: Position, score: u16) {
    binary::write_u32le(out, id);
    out.push(p.x as u8);
    out.push(p.y as u8);
    binary::write_u16le(out, score);
}

fn endpoint(text: const u8[:], listener: bool) -> udp::Address {
    let a, ok = udp::parse(text);
    if !ok || (!listener && (a.port == 0 || udp::unspecified(a))) {
        write_stderr("Use a port, IPv4:port or [IPv6]:port\n");
        exit(2);
    }
    return a;
}
