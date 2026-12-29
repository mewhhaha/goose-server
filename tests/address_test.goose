import server.address;

fn check(text: const u8[:], address: udp::Address) {
    let got, ok = udp::parse(text);
    assert(ok && udp::equal(got, address));
}

fn invalid(text: const u8[:]) {
    let _a, ok = udp::parse(text);
    assert(!ok);
}

fn main() {
    check("0", udp::loopback(0));
    check("7777", udp::loopback(7777));
    check("127.0.0.1:7777", udp::loopback(7777));
    check("192.0.2.1:65535", udp::ipv4(192, 0, 2, 1, 65535));
    check("0.0.0.0:0", udp::ipv4(0, 0, 0, 0, 0));
    check("[::]:7777", udp::any(7777));
    check("[::ffff:7f00:1]:80", udp::loopback(80));
    let local = udp::Address {
        ip: [
            0xfe, 0x80, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 1
        ],
        port: 12,
        scope: 4
    };
    check("[fe80::1%4]:12", local);
    check("[FE80:0:0:0:0:0:0:1%4]:12", local);
    let prefix = udp::Address {
        ip: [
            32, 1, 13, 184, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0
        ],
        port: 42
    };
    check("[2001:DB8::]:42", prefix);
    assert(!udp::unspecified(local));
    invalid("");
    invalid("-1");
    invalid("65536");
    invalid("1.2.3.4");
    invalid("1.2.3:80");
    invalid("1.2.3.4.5:80");
    invalid("1.2.3.04:80");
    invalid("1..3.4:80");
    invalid("256.2.3.4:80");
    invalid("localhost:80");
    invalid("[]:80");
    invalid("[::1]");
    invalid("[::1]:");
    invalid("[::1]:65536");
    invalid("[::1%4294967296]:1");
    invalid("[1:2:3:4:5:6:7]:80");
    invalid("[1:2:3:4:5:6:7:8::]:80");
    invalid("[1:2:3:4:5:6:7:8:9]:80");
    invalid("[::1::]:80");
    invalid("[:::]:80");
    invalid("[::abcdg]:80");
    invalid("[::fffe:]:80");
    invalid("[::ffff:7f00:1%4]:80");
    invalid("[::%]:80");
    invalid("::1:80");
    print("address tests passed");
}
