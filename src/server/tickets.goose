// Optional single-use admission tickets for one match. Deliver issued bytes
// over an authenticated, encrypted path. The game owns account authorization
// and must decide whether an account may already be playing.
namespace tickets;

import os;
import server.wire;

struct Grant {
    account: u64 = 0,
    expires_us: i64 = 0,
    token: u8[16] = [0; 16],
}

// Caller-owned storage gives each match an independent, bounded set. One
// event-loop owner issues, cancels and redeems grants. Never log the bytes.
struct Book {
    grants: Grant[:],
}

fn open(grants: Grant[:]) -> Book {
    for &entry in grants { entry = Grant {}; }
    return Book { grants };
}

fn revoke(book: Book&, account: u64) -> bool {
    if account == 0 { return false; }
    for &entry in book.grants {
        if entry.account == account {
            entry = Grant {};
            return true;
        }
    }
    return false;
}

// Reissuing for an account replaces its previous grant. On any failure,
// including a full table, every outstanding grant remains usable.
fn issue(book: Book&, account: u64, ttl_us: i64 = 30000000) -> u8[16], bool {
    let empty: u8[16] = [0; 16];
    let now = clock_ns() / 1000;
    if now <= 0 || account == 0 || ttl_us < 1 || ttl_us > 300000000 { return empty, false; }
    var token = empty;
    if !random_bytes(token[..]) || wire::empty_token(token) { return empty, false; }
    var destination: i64 = -1;
    for &entry, i in book.grants {
        if wire::same_token(token, entry.token) { return empty, false; }
        if entry.account == account || (destination < 0 && entry.expires_us <= now) {
            destination = i;
        }
    }
    if destination < 0 { return empty, false; }
    book.grants[destination] = Grant { account, now + ttl_us, token };
    return token, true;
}

// Return the authorized account exactly once. Zero means deny the request.
fn redeem(book: Book&, ticket: const u8[:]) -> u64 {
    if ticket.len != 16 { return 0; }
    let now = clock_ns() / 1000;
    if now <= 0 { return 0; }
    var token: u8[16] = [0; 16];
    token[..].copy_from(ticket);
    for &entry in book.grants {
        if entry.expires_us <= now || !wire::same_token(entry.token, token) { continue; }
        let account = entry.account;
        entry = Grant {};
        return account;
    }
    return 0;
}
