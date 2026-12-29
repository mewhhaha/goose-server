namespace udp;

import std;

// IP bytes are in network order. IPv4 uses the IPv4-mapped IPv6 prefix
// ::ffff:0:0/96, so a peer has one identity on both kinds of socket.
struct Address {
    ip: u8[16] = [0; 16],
    port: u16 = 0,
    scope: u32 = 0,
}

fn ipv4(a: u8, b: u8, c: u8, d: u8, port: u16) -> Address {
    var address = Address { port: port };
    let suffix: u8[6] = [255, 255, a, b, c, d];
    address.ip[10..].copy_from(suffix[..]);
    return address;
}

fn loopback(port: u16) -> Address {
    ipv4(127, 0, 0, 1, port)
}

// Bind all IPv4 and IPv6 interfaces. Requires IPv6 support on the host.
fn any(port: u16) -> Address {
    Address { port: port }
}

fn equal(a: const Address&, b: const Address&) -> bool {
    return a.port == b.port && a.scope == b.scope && a.ip[..] == b.ip[..];
}

fn mapped(a: const Address&) -> bool {
    if a.ip[10] != 255 || a.ip[11] != 255 { return false; }
    for i in 10 {
        if a.ip[i] != 0 { return false; }
    }
    return true;
}

fn unspecified(a: const Address&) -> bool {
    let start = if mapped(a) { 12 } else { 0 };
    for b in a.ip[start..] { if b != 0 { return false; } }
    return true;
}

fn digits(text: const u8[:], base: i64, limit: i64) -> i64 {
    if text.len == 0 { return -1; }
    var n: i64 = 0;
    for ch in text {
        let digit = parse_digit(ch, base);
        if digit < 0 { return -1; }
        n = n * base + digit;
        if n > limit { return -1; }
    }
    return n;
}

fn parse_v4(text: const u8[:], port: u16) -> Address, bool {
    var a = ipv4(0, 0, 0, 0, port);
    var pos: i64 = 0;
    for i in 4 {
        let start = pos;
        while pos < text.len && text[pos] != '.' { pos++; }
        let part = text[start..pos];
        if part.len > 1 && part[0] == '0' { return Address {}, false; }
        let value = digits(part, 10, 255);
        if value < 0 || (i == 3) != (pos == text.len) { return Address {}, false; }
        a.ip[12 + i] = value as u8;
        pos++;
    }
    return a, true;
}

// One optional "::" expands to at least one group of zeros. The scope
// after "%" is a numeric Linux interface index.
fn parse_v6(text: const u8[:], port: u16) -> Address, bool {
    var a = Address { port: port };
    var end = text.len;
    for ch, i in text {
        if ch != '%' { continue; }
        let scope = digits(text[i + 1..], 10, 0xffffffff);
        if scope <= 0 { return Address {}, false; }
        a.scope = scope as u32;
        end = i;
        break;
    }
    var words: u16[..8] = [];
    var gap: i64 = -1;
    var pos: i64 = 0;
    if end >= 2 && text[..2] == "::" {
        gap = 0;
        pos = 2;
    }
    while pos < end {
        let start = pos;
        while pos < end && text[pos] != ':' { pos++; }
        if pos - start > 4 || words.len == 8 { return Address {}, false; }
        let value = digits(text[start..pos], 16, 65535);
        if value < 0 { return Address {}, false; }
        words.push(value as u16);
        if pos == end { break; }
        pos++;
        if pos == end { return Address {}, false; }
        if text[pos] == ':' {
            if gap >= 0 { return Address {}, false; }
            gap = words.len;
            pos++;
        }
    }
    if (gap < 0) != (words.len == 8) { return Address {}, false; }
    for word, i in words {
        let at = if gap >= 0 && i >= gap { 2 * (i + 8 - words.len) } else { 2 * i };
        a.ip[at] = (word >> 8) as u8;
        a.ip[at + 1] = word as! u8;
    }
    if a.scope != 0 && mapped(a) { return Address {}, false; }
    return a, true;
}

// Accept a loopback port, dotted IPv4:port or bracketed [IPv6]:port.
// Parsing is numeric only and never blocks on a network name lookup.
fn parse(text: const u8[:]) -> Address, bool {
    if text.len == 0 || text.len > 64 { return Address {}, false; }
    if text[0] == '[' {
        for ch, i in text {
            if ch != ']' { continue; }
            if i + 1 >= text.len || text[i + 1] != ':' { return Address {}, false; }
            let port = digits(text[i + 2..], 10, 65535);
            if port < 0 { return Address {}, false; }
            return parse_v6(text[1..i], port as u16);
        }
        return Address {}, false;
    }
    for ch, i in text {
        if ch != ':' { continue; }
        let port = digits(text[i + 1..], 10, 65535);
        if port < 0 { return Address {}, false; }
        return parse_v4(text[..i], port as u16);
    }
    let port = digits(text, 10, 65535);
    if port < 0 { return Address {}, false; }
    return loopback(port as u16), true;
}
