// Run through play.sh for single-key input, or pass "bot" for a headless
// player. Both modes use the same Goose client and the same game protocol.
import std;
import os;
import binary;
import linux;
import server.client;
import rules;

struct Scene {
    mine: arena::Position = arena::Position {},
    others: arena::Position[..arena::CAPACITY] = [],
    score: u16 = 0,
    tick: u32 = 0,
    key: u8 = 'x',
    feedback: u8[..12] = [],
    snapshots: i64 = 0,
    replies: i64 = 0,
    next_tag: i64 = 0,
}

fn snapshot(scene: Scene&, id: u32, tick: u32, data: const u8[:]) -> bool {
    if data.len % 8 != 0 || data.len > 8 * arena::CAPACITY { return false; }
    var found = false;
    scene.others.clear();
    for i in data.len / 8 {
        let at = 8 * i;
        let pos = arena::Position { data[at + 4], data[at + 5] };
        if pos.x >= arena::WIDTH || pos.y >= arena::HEIGHT { return false; }
        if binary::u32le(data, at) == id {
            scene.mine = pos;
            scene.score = binary::u16le(data, at + 6);
            found = true;
        } else {
            scene.others.push(pos);
        }
    }
    if !found { return false; }
    scene.tick = tick;
    scene.snapshots++;
    return true;
}

fn draw(scene: const Scene&, net: channel::Quality) {
    var board: u8[arena::WIDTH][arena::HEIGHT] = [[' '; arena::WIDTH]; arena::HEIGHT];
    for p in scene.others { board[p.y][p.x] = 'o'; }
    board[scene.mine.y][scene.mine.x] = '@';
    let line: u8[arena::WIDTH] = ['-'; arena::WIDTH];
    var text: u8[>..] = [];
    format(
        text,
        "\x1b[H\x1b[1;36m GOOSE  /  TAG\x1b[0m    score ",
        scene.score,
        "    players ",
        scene.others.len + 1,
        "    ",
        scene.feedback[..],
        "\x1b[K\n"
    );
    format(text, "+", line, "+\n");
    for &row in board {
        text.push('|');
        for ch in row {
            if ch == '@' {
                text.append("\x1b[1;36m@\x1b[0m");
            }
            else if ch == 'o' {
                text.append("\x1b[1;33mo\x1b[0m");
            }
            else { text.push(' '); }
        }
        text.append("|\n");
    }
    format(text, "+", line, "+\n");
    if net.latency.samples > 0 {
        let rtt = (net.latency.rtt_us + 50) / 100;
        let jitter = (net.latency.jitter_us + 50) / 100;
        format(text, " RTT ", rtt / 10, ".", rtt % 10, "ms");
        format(text, "   jitter ", jitter / 10, ".", jitter % 10, "ms");
    } else {
        text.append(" Measuring RTT...");
    }
    format(text, "   loss ", net.loss_percent as! i64, "%   tick ", scene.tick, "\x1b[K\n");
    text.append(" WASD move   X stop   SPACE tag   Q quit\x1b[K");
    write_stdout(text[..]);
    flush_stdout();
}

// Press a direction once to run. At the edge of the board, wait for a turn.
fn keyboard(c: client::Client&, scene: Scene&) -> bool {
    let stdin: i32[1] = [0];
    if linux::wait_us(stdin[..], linux::READABLE, 0) <= 0 { return true; }
    var keys: u8[32] = [0; 32];
    let count = linux::read(0, keys[..]);
    if count <= 0 { return false; }
    for raw in keys[..count] {
        let key = if raw >= 'A' && raw <= 'Z' { (raw + 32) as u8 } else { raw };
        if key == 'q' { return false; }
        if arena::direction(key) { scene.key = key; }
        if key == ' ' && c.connected() && !c.reliable("tag") { scene.feedback = "queue full"; }
    }
    return true;
}

fn bot_input(c: client::Client&, scene: Scene&) {
    scene.key = 'x';
    if scene.others.len == 0 { return; }
    let pos = scene.mine;
    let target = scene.others[0];
    if arena::distance(pos, target) <= 2 {
        if scene.snapshots >= scene.next_tag && c.reliable("tag") {
            scene.next_tag = scene.snapshots + 12;
        }
    } else if abs(pos.x - target.x) >= abs(pos.y - target.y) {
        scene.key = if pos.x < target.x { 'd' } else { 'a' };
    } else {
        scene.key = if pos.y < target.y { 's' } else { 'w' };
    }
}

fn play(c: client::Client&, bot: bool, seconds: i64) -> i32 {
    var scene = Scene {};
    let start = clock_ns();
    var next_input = start;
    var id: u32 = 0;
    loop {
        let now = clock_ns();
        if seconds > 0 && now - start >= seconds * 1000000000 { break; }
        if now >= next_input {
            if !bot && !keyboard(c, scene) { break; }
            if c.connected() {
                if bot { bot_input(c, scene); }
                let input: u8[1] = [scene.key];
                let _ = c.update(input[..], scene.tick);
            }
            next_input = now + 33333333;
        }
        match c.wait(10000) {
            Idle => {},
            Connected hello => {
                id = hello.player;
                if bot {
                    print("connected ", id);
                    flush_stdout();
                }
            },
            Update u => {
                if !snapshot(scene, id, u.tick, u.data) { return 1; }
                if !bot { draw(scene, c.quality()); }
            },
            Message m => {
                if m.data == "hit" { scene.feedback = "+1 TAG"; }
                if m.data == "miss" { scene.feedback = "miss"; }
                scene.replies++;
            },
            Disconnected d => {
                print("disconnected ", d.reason);
                return if d.reason == wire::SHUTDOWN { 0 } else { 1 };
            },
            Error e => {
                print("socket error ", e.code);
                return 1;
            },
        }
    }
    if bot {
        let net = c.quality();
        print(
            "snapshots=",
            scene.snapshots,
            " replies=",
            scene.replies,
            " score=",
            scene.score,
            " rtt_us=",
            net.latency.rtt_us,
            " jitter_us=",
            net.latency.jitter_us,
            " samples=",
            net.latency.samples,
            " stale=",
            net.stale
        );
        if scene.snapshots == 0 { return 1; }
    }
    return 0;
}

fn main() {
    let argv = args();
    if argv.len == 2 && (argv[1] == "--help" || argv[1] == "-h") {
        print("Usage: client -- [endpoint [bot [seconds]]]");
        print("Supply a port, IPv4:port or [IPv6]:port. Default: 127.0.0.1:7777");
        print("Use play.sh for interactive input, or add bot for a headless client.");
        return;
    }
    let bot = argv.len >= 3 && argv[2] == "bot";
    if argv.len > 4 || (argv.len >= 3 && !bot) {
        write_stderr("usage: client -- [endpoint [bot [seconds]]]\n");
        exit(2);
    }
    let endpoint = if argv.len >= 2 { arena::endpoint(argv[1], false) } else { udp::loopback(7777) };
    var seconds: i64 = 0;
    if argv.len == 4 {
        let n, ok = parse_int(argv[3]);
        if !ok || n <= 0 || n > 86400 {
            write_stderr("Invalid duration\n");
            exit(2);
        }
        seconds = n;
    }
    var c = client::Client {};
    let rc = c.connect(endpoint, arena::TICKET);
    if rc < 0 {
        print("connect failed ", rc);
        exit(1);
    }
    let result = play(c, bot, seconds);
    c.close();
    exit(result);
}
