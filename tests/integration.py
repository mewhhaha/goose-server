"""Independent UDP peer for the compiled Goose fixture. Run with python3 -B."""

import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
from time import monotonic
from typing import NamedTuple
import unittest


BUILD = Path(os.environ.get("BUILD_DIR") or Path(__file__).resolve().parents[1] / "build")
HEADER = struct.Struct("<2sBBI16sII")
HELLO, CHALLENGE, JOIN, WELCOME, REFUSE, UPDATE, MESSAGE, ACK, PING, PONG, BYE = range(1, 12)
QUIT, TIMEOUT, SHUTDOWN, FULL, DENIED = 1, 2, 4, 6, 7


def program(name, *args):
    runner = [os.environ["RUNNER"]] if os.environ.get("RUNNER") else []
    return [*runner, BUILD / name, *args]


class Frame(NamedTuple):
    kind: int
    player: int = 0
    token: bytes = bytes(16)
    sequence: int = 0
    tick: int = 0
    body: bytes = b""

    def encode(self):
        return HEADER.pack(b"GS", 1, self.kind, self.player, self.token,
                           self.sequence, self.tick) + self.body

    @staticmethod
    def decode(data):
        if not HEADER.size <= len(data) <= 1200:
            raise AssertionError(f"server sent {len(data)} bytes")
        magic, version, *fields = HEADER.unpack_from(data)
        if (magic, version) != (b"GS", 1):
            raise AssertionError(f"bad server header {data[:4]!r}")
        return Frame(*fields, data[HEADER.size:])


class Peer:
    def __init__(self, address):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(2)
        self.sock.connect(address)
        self.player = 0
        self.token = bytes(16)
        self.pings = 0
        self.start_tick = 0

    def frame(self, kind, sequence=0, body=b"", tick=0):
        return Frame(kind, self.player, self.token, sequence, tick, body)

    def send(self, *args, **kwargs):
        self.sock.send(self.frame(*args, **kwargs).encode())

    def read(self, timeout=2, *, respond=True, retired=None):
        """Read one application frame, servicing probes within the same deadline."""
        end = monotonic() + timeout
        while True:
            remaining = end - monotonic()
            if remaining <= 0 or not select.select([self.sock], [], [], remaining)[0]:
                raise TimeoutError(f"timed out waiting for player {self.player}")
            packet = Frame.decode(self.sock.recv(65535))
            # A probe sent before QUIT can still be queued on the same socket.
            if packet.kind == PING and retired == (packet.player, packet.token) and not packet.body:
                continue
            if self.player and (packet.player, packet.token) != (self.player, self.token):
                raise AssertionError("reply belongs to a different session")
            if packet.kind != PING:
                return packet
            if not self.player or packet.body:
                raise AssertionError("malformed server ping")
            self.pings += 1
            if respond:
                self.send(PONG, packet.sequence, tick=packet.tick)


class GameServer(unittest.TestCase):
    def setUp(self):
        self.server = subprocess.Popen(program("fixture"), stdout=subprocess.PIPE)
        self.addCleanup(self.stop_server)
        end = monotonic() + 5
        line = b""
        while b"\n" not in line:
            remaining = end - monotonic()
            if remaining <= 0 or not select.select([self.server.stdout], [], [], remaining)[0]:
                self.fail(f"fixture startup timed out, output {line!r}")
            part = os.read(self.server.stdout.fileno(), 128)
            if not part or len(line) > 128:
                self.fail(f"expected ready line, got {line!r}")
            line += part
        ready, port = line.splitlines()[0].split()
        self.assertEqual(ready, b"ready")
        self.address = ("127.0.0.1", int(port))

    def stop_server(self):
        try:
            if self.server.poll() is None:
                self.server.terminate()
            self.assertEqual(self.server.wait(timeout=3), 0)
        finally:
            if self.server.poll() is None:
                self.server.kill()
                self.server.wait(timeout=3)
            self.server.stdout.close()

    def peer(self):
        p = Peer(self.address)
        self.addCleanup(p.sock.close)
        return p

    def challenge(self, ticket=b"play"):
        p = self.peer()
        nonce = p.sock.getsockname()[1]
        p.send(HELLO, nonce, tick=0x12345678)
        challenge = p.read()
        p.token = challenge.token
        self.assertNotEqual(p.token, bytes(16))
        self.assertEqual(challenge, p.frame(CHALLENGE, nonce, tick=0x12345678))
        return p, p.frame(JOIN, nonce, ticket, tick=0x12345678)

    def join(self, ticket=b"play", refusal=None):
        p, join = self.challenge(ticket)
        p.sock.send(join.encode())
        reply = p.read()
        if refusal:
            self.assertEqual(reply, p.frame(REFUSE, refusal))
            return p
        p.player = reply.player
        self.assertNotEqual(p.player, 0)
        self.assertEqual(reply, p.frame(WELCOME, 60, tick=reply.tick))
        p.start_tick = reply.tick
        # As if the first welcome was lost. This must not allocate another player.
        p.sock.send(join.encode())
        duplicate = p.read()
        self.assertEqual(duplicate, reply._replace(tick=duplicate.tick))
        return p

    def test_challenge_bound_to_nonce_address_and_token(self):
        p, join = self.challenge()
        stranger = self.peer()
        # A bad ticket would elicit REFUSE if any of these reached admission.
        bad = join._replace(body=b"wrong")
        stranger.sock.send(bad.encode())
        p.sock.send(bad._replace(sequence=bad.sequence + 1).encode())
        p.sock.send(bad._replace(tick=bad.tick + 1).encode())
        p.sock.send(bad._replace(token=bytes(x ^ 1 for x in p.token)).encode())
        p.sock.send(join.encode())
        reply = p.read()
        p.player = reply.player
        self.assertNotEqual(p.player, 0)
        self.assertEqual(reply, p.frame(WELCOME, 60, tick=reply.tick))
        p.send(BYE, QUIT)
        # A consumed challenge cannot reopen a disconnected session.
        p.sock.send(join.encode())
        retired = (p.player, p.token)
        p.player, p.token = 0, bytes(16)
        p.send(HELLO, join.sequence, tick=join.tick)
        fresh = p.read(retired=retired)
        self.assertEqual(fresh.kind, CHALLENGE)
        self.assertNotEqual(fresh.token, join.token)
        with self.assertRaises(TimeoutError):
            stranger.read(timeout=0.05)

    def test_admission_capacity_and_quit(self):
        self.join(b"wrong", DENIED)
        a, b = self.join(), self.join()
        self.assertNotEqual(a.player, b.player)
        self.assertNotEqual(a.token, b.token)
        self.join(refusal=FULL)
        a.send(BYE, QUIT)
        c = self.join()
        self.assertNotIn(c.player, (a.player, b.player))
        self.assertNotEqual(c.token, a.token)

    def test_invalid_frames_and_wrong_peer_do_not_advance_state(self):
        p, stranger = self.join(), self.peer()
        packet = p.frame(UPDATE, 1, b"invalid")
        raw = packet.encode()
        stranger.sock.send(raw)
        for data in (
            b"", raw[:31], b"XX" + raw[2:], raw[:2] + b"\x02" + raw[3:],
            packet._replace(kind=99).encode(),
            packet._replace(player=p.player + 1).encode(),
            packet._replace(token=bytes(x ^ 1 for x in p.token)).encode(),
            packet._replace(body=b"").encode(),
            packet._replace(body=b"x" * 1169).encode(),
            p.frame(MESSAGE, 0, b"x" * 513).encode(),
            p.frame(MESSAGE, 0, b"x", tick=1).encode(),
        ):
            p.sock.send(data)
        # A valid update of the same sequence must still be accepted in full.
        body = bytes(range(256)) * 4 + bytes(144)
        p.send(UPDATE, 1, body)
        reply = p.read()
        self.assertEqual((reply.kind, reply.body), (UPDATE, body))
        with self.assertRaises(TimeoutError):
            stranger.read(timeout=0.05)

    def test_updates_wrap_and_discard_duplicates_and_stale_packets(self):
        p = self.join()
        previous = None
        for seq in (0xFFFFFFFE, 0xFFFFFFFF, 0, 1):
            body = struct.pack("<I", seq)
            p.send(UPDATE, seq, body, tick=0xEEDDCCBB)
            reply = p.read()
            self.assertEqual((reply.kind, reply.body), (UPDATE, body))
            self.assertNotEqual(reply.tick, 0xEEDDCCBB)
            if previous:
                self.assertEqual(reply.sequence, (previous.sequence + 1) & 0xFFFFFFFF)
                self.assertGreaterEqual(reply.tick, previous.tick)
            previous = reply
            p.send(UPDATE, seq, b"duplicate")
            p.send(UPDATE, (seq - 1) & 0xFFFFFFFF, b"late")
            p.send(UPDATE, seq ^ 0x80000000, b"ambiguous")
        # A control reply on the same socket bounds the check for extra echoes.
        p.send(PING, 88)
        self.assertEqual(p.read(), p.frame(PONG, 88))

    def test_reorder_duplicate_and_retry(self):
        p = self.join()
        p.send(MESSAGE, 16, b"outside receive window")
        p.send(MESSAGE, 1, b"second")
        self.assertEqual(p.read(), p.frame(ACK, 1))
        p.send(MESSAGE, 1, b"duplicate cannot replace buffered payload")
        self.assertEqual(p.read(), p.frame(ACK, 1))
        first = bytes(range(256)) * 2
        p.send(MESSAGE, 0, first)
        # ACKs may precede or follow game output. Lose only the first echo's
        # ACK and check that its retry preserves both sequence and payload.
        expected = [p.frame(MESSAGE, 0, first), p.frame(MESSAGE, 1, b"second")]
        pending = [p.frame(ACK, 0), *expected]
        while pending:
            reply = p.read()
            self.assertIn(reply, pending)
            pending.remove(reply)
            if reply == expected[1]:
                p.send(ACK, 1)
        p.send(ACK, 16)  # same ring slot as sequence 0, different message
        self.assertEqual(p.read(), expected[0])
        p.send(ACK, 0)
        p.send(MESSAGE, 0, b"already delivered")
        self.assertEqual(p.read(), p.frame(ACK, 0))
        p.send(MESSAGE, 2, b"third")
        self.assertCountEqual([p.read(), p.read()], [p.frame(ACK, 2), p.frame(MESSAGE, 2, b"third")])
        p.send(ACK, 2)

    def test_ping_pong_keeps_idle_player_alive(self):
        p = self.join()
        with self.assertRaises(TimeoutError):
            p.read(timeout=1.2)
        self.assertGreaterEqual(p.pings, 2)
        p.send(PING, 7654, tick=321)
        self.assertEqual(p.read(), p.frame(PONG, 7654, tick=321))
        p.send(UPDATE, 1, b"still here")
        echo = p.read()
        self.assertEqual((echo.kind, echo.body), (UPDATE, b"still here"))
        self.assertGreater(echo.tick, p.start_tick)

    def test_missing_pongs_time_out(self):
        start = monotonic()
        p = self.join()
        self.assertEqual(p.read(timeout=3, respond=False), p.frame(BYE, TIMEOUT))
        self.assertGreater(p.pings, 0)
        self.assertGreaterEqual(monotonic() - start, 0.8)

    def shutdown(self, sig):
        players = [self.join(), self.join()]
        self.server.send_signal(sig)
        for p in players:
            self.assertEqual(p.read(respond=False), p.frame(BYE, SHUTDOWN))
        self.assertEqual(self.server.wait(timeout=3), 0)

    def test_sigint(self):
        self.shutdown(signal.SIGINT)

    def test_sigterm(self):
        self.shutdown(signal.SIGTERM)


if __name__ == "__main__":
    unittest.main(verbosity=2)
