import server.wire;

fn main() {
    var buf: u8[1201] = [0; 1201];
    let body: u8[1169] = [42; 1169];
    var h = wire::Header { kind: wire::HELLO, sequence: 0x12345678, .. };
    var out = wire::Header {};
    assert(wire::encode(buf[..], h) == 32);
    assert(buf[..4] == "GS\x01\x01" && buf[24..28] == "\x78\x56\x34\x12");
    for i in 32 {
        assert(!wire::decode(buf[..i], out));
    }
    assert(wire::decode(buf[..32], out) && out == h);
    assert(!wire::decode(buf[..33], out));
    assert(wire::encode(buf[..31], h) == 0);
    h.token[0] = 1;
    assert(!wire::valid(h, 0));
    h.kind = wire::CHALLENGE;
    assert(wire::valid(h, 0));
    h.kind = wire::JOIN;
    assert(wire::valid(h, 0) && wire::valid(h, 256) && !wire::valid(h, 257));
    h.kind = wire::UPDATE;
    assert(!wire::valid(h, 1));
    h.player = 0xfedcba98;
    h.tick = 0x80000000;
    h.token[15] = 255;
    assert(wire::encode(buf[..], h, body[..1168]) == 1200);
    assert(wire::encode(buf[..], h, body[..]) == 0);
    assert(buf[4..8] == "\x98\xba\xdc\xfe" && buf[28..32] == "\0\0\0\x80");
    assert(wire::decode(buf[..1200], out) && out == h);
    assert(buf[32..1200] == body[..1168]);
    assert(!wire::decode(buf[..], out));
    for i in 4 {
        let saved = buf[i];
        buf[i] = 0;
        assert(!wire::decode(buf[..1200], out));
        buf[i] = saved;
    }
    h.kind = wire::MESSAGE;
    assert(!wire::valid(h, 1));
    h.tick = 0;
    assert(wire::valid(h, 512) && !wire::valid(h, 513));
    for kind in 256 {
        h.kind = kind as! u8;
        if kind != wire::MESSAGE && kind != wire::UPDATE { assert(!wire::valid(h, 1)); }
        if kind > wire::BYE { assert(!wire::valid(h, 0)); }
    }
    print("wire tests passed");
}
