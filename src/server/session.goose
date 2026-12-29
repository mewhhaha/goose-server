// Rebind a logical match seat to a new transport handle. Account IDs and
// world state belong to the game. Keep tickets private and use encryption.
namespace session;

import std;
import os;
import server;
import server.client;

const SIZE: i64 = 20;
const GRACE_US: i64 = 30000000;

struct Credential {
    bytes: u8[SIZE] = [0; SIZE],
}

struct Seat {
    account: u64 = 0,
    player: u32 = 0,
    until_us: i64 = 0,
    key: Credential = Credential {},
}

fn valid(data: const u8[:]) -> bool {
    if data.len != SIZE || data[0] != 'G' || data[1] != 'R' || data[2] != 1 { return false; }
    var token: u8[16] = [0; 16];
    token[..].copy_from(data[4..]);
    return !wire::empty_token(token);
}

// Call on the first reliable server message after each Connected event.
fn remember(key: Credential&, data: const u8[:]) -> bool {
    if !valid(data) { return false; }
    key.bytes[..].copy_from(data);
    return true;
}

fn index(key: const Credential&) -> i64 {
    return if valid(key.bytes[..]) { key.bytes[3] } else { -1 };
}

fn reconnect(c: client::Client&, address: udp::Address, key: const Credential&) -> i64 {
    if index(key) < 0 { return -22; }
    return c.connect(address, key.bytes[..], c.policy);
}

fn find(seats: const Seat[:], player: u32) -> i64 {
    if player != 0 {
        for &seat, i in seats {
            if seat.player == player { return i; }
        }
    }
    return -1;
}

fn reserved(seat: const Seat&, now: i64) -> bool {
    return seat.account != 0 && (seat.player != 0 || now < seat.until_us);
}

// Both unexpected disconnects and explicit reconnects use the same path.
// Pass zero grace on logout. Store game state separately at the returned ID.
fn leave(seats: Seat[:], player: u32, grace_us: i64 = GRACE_US) -> i64 {
    let i = find(seats, player);
    if i < 0 { return -1; }
    if grace_us <= 0 {
        seats[i] = Seat {};
    } else {
        seats[i].player = 0;
        seats[i].until_us = server::now_us() + min(grace_us, 3600000000);
    }
    return i;
}

// Only called after admission. Rotate the key on every successful bind.
// A new peer always starts with an empty reliable window.
fn attach(s: server::Server&, seat: Seat&, id: i64, account: u64, old: u32) -> i64 {
    var fresh = Credential {};
    fresh.bytes[0] = 'G';
    fresh.bytes[1] = 'R';
    fresh.bytes[2] = 1;
    fresh.bytes[3] = id as u8;
    if !random_bytes(fresh.bytes[4..]) || !valid(fresh.bytes[..]) {
        s.reject();
        return -1;
    }
    let player = s.accept(old);
    if player == 0 { return -1; }
    if !s.reliable(player, fresh.bytes[..]) {
        let _ = s.kick(player);
        return -1;
    }
    seat = Seat { account: account, player: player, key: fresh, .. };
    return id;
}

// Call only after the application has authorized a nonzero account.
fn join(s: server::Server&, seats: Seat[:], account: u64) -> i64 {
    let now = server::now_us();
    var available: i64 = -1;
    for &seat, i in seats {
        if reserved(seat, now) {
            if seat.account == account {
                s.reject();
                return -1;
            }
        } else if available < 0 { available = i; }
    }
    if account == 0 || available < 0 || seats.len > server::MAX_PLAYERS {
        s.reject();
        return -1;
    }
    return attach(s, seats[available], available, account, 0);
}

// A valid one-use key can replace its own live transport even at capacity
// when Config.allow_replacement is enabled. Never trust a client-supplied ID.
fn resume(s: server::Server&, seats: Seat[:], ticket: const u8[:]) -> i64 {
    if !valid(ticket) || ticket[3] >= seats.len {
        s.reject();
        return -1;
    }
    let id: i64 = ticket[3];
    let seat .= seats[id];
    if !reserved(seat, server::now_us()) {
        s.reject();
        return -1;
    }
    var got: u8[16] = [0; 16];
    var want: u8[16] = [0; 16];
    got[..].copy_from(ticket[4..]);
    want[..].copy_from(seat.key.bytes[4..]);
    if !wire::same_token(got, want) {
        s.reject();
        return -1;
    }
    return attach(s, seat, id, seat.account, seat.player);
}

// A match may pause after its last disconnected player runs out of grace.
fn occupied(seats: const Seat[:], now: i64) -> bool {
    for &seat in seats {
        if reserved(seat, now) { return true; }
    }
    return false;
}

// Only after independent re-authentication and match authorization. This
// explicit recovery path handles a lost credential without ever accepting
// a spent one. Never pass an account number supplied directly by a client.
fn reauthorize(s: server::Server&, seats: Seat[:], account: u64) -> i64 {
    let now = server::now_us();
    if account != 0 && seats.len <= server::MAX_PLAYERS {
        for &seat, i in seats {
            if seat.account == account && reserved(seat, now) {
                return attach(s, seat, i, account, seat.player);
            }
        }
    }
    s.reject();
    return -1;
}
