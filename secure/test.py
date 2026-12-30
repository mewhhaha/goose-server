"""Loopback-only checks of the real QUIC endpoints and compiled Goose fixture."""

import asyncio
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from time import monotonic
import unittest
from unittest.mock import Mock, patch

from qh3.asyncio import connect
from qh3.quic.events import PingAcknowledged

from relay import (
    Budget, Link, LOOPBACK, MAX_OUTSTANDING, MAX_QUEUED, MTU, UDP_SIZE, configuration,
)


HERE = Path(__file__).resolve().parent
RUN = HERE / "run.sh"
sys.path.insert(0, str(HERE.parent / "tests"))
from integration import (  # noqa: E402
    BUILD, BYE, CHALLENGE, Frame, HELLO, JOIN, Peer, PING, QUIT, SHUTDOWN, UPDATE, WELCOME,
    program,
)


class Relay:
    """Pass opaque UDP packets in both directions. Keep no traffic log."""

    def __init__(self, gateway, markers):
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.bind((LOOPBACK, 0))
        self.port = self.socket.getsockname()[1]
        self.gateway = (LOOPBACK, gateway)
        self.markers = markers
        self.plaintext = False
        self.packets = [0, 0]
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.forward, daemon=True)
        self.thread.start()

    def forward(self):
        client = None
        while not self.stop.is_set():
            if not select.select([self.socket], [], [], 0.05)[0]:
                continue
            data, source = self.socket.recvfrom(65535)
            reply = source == self.gateway
            if not reply:
                client = source
            if any(marker in data for marker in self.markers):
                self.plaintext = True
            self.packets[int(reply)] += 1
            self.socket.sendto(data, client if reply else self.gateway)

    def close(self):
        self.stop.set()
        self.thread.join(timeout=1)
        self.socket.close()


class Harness(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(dir=BUILD.resolve(), prefix="quic test ")
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.keys = cls.root / "demo"
        cls.other = cls.root / "other"
        for directory in (cls.keys, cls.other):
            subprocess.run([RUN, "init", "--dir", directory, "--clients", "2"],
                           check=True, timeout=5)

    def rejected(self, *args):
        p = subprocess.run([RUN, *args], capture_output=True, timeout=12)
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertNotIn(b"ready ", p.stdout)
        self.assertNotIn(b"Traceback", p.stderr)

    def finish(self, p, sig=signal.SIGTERM, timeout=5):
        if p.stdout.closed:
            return
        if sig is not None and p.poll() is None:
            p.send_signal(sig)
        try:
            output, errors = p.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            raise
        self.assertEqual(p.returncode, 0, (output, errors))
        self.assertNotIn(b"Traceback", errors)
        self.assertNotIn(b"ResourceWarning", errors)
        self.assertNotIn(b"never retrieved", errors)
        return output.decode()

    def spawn(self, *args):
        p = subprocess.Popen(list(map(str, args)), stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=dict(os.environ, PYTHONWARNINGS="error"))
        self.addCleanup(self.finish, p)
        return p

    def start(self, *args):
        p = self.spawn(*args)
        self.assertTrue(select.select([p.stdout], [], [], 12)[0], "no ready line")
        line = p.stdout.readline(128)
        if not line:
            self.fail(p.communicate(timeout=3))
        status, port = line.split()
        self.assertEqual(status, b"ready")
        return p, int(port)

    def gateway(self, port, clients=None):
        return self.start(RUN, "gateway", "--port", 0, "--game-port", port,
                          "--cert", self.keys / "server.pem", "--key", self.keys / "server.key",
                          "--clients", clients or self.keys / "clients")

    def client(self, port, index=1, token=None):
        return self.start(RUN, "client", "--host", LOOPBACK, "--port", port,
                          "--local-port", 0, "--ca", self.keys / "ca.pem",
                          "--token", token or self.keys / "clients" / f"{index}.token")


class SecureTransport(Harness):
    def peer(self, port):
        peer = Peer((LOOPBACK, port))
        self.addCleanup(peer.sock.close)
        return peer

    def join(self, port):
        p = self.peer(port)
        nonce = p.sock.getsockname()[1]
        p.send(HELLO, nonce)
        challenge = p.read()
        p.token = challenge.token
        self.assertEqual(challenge, p.frame(CHALLENGE, nonce))
        p.send(JOIN, nonce, b"play")
        reply = p.read()
        p.player = reply.player
        self.assertGreater(p.player, 0)
        self.assertEqual(reply, p.frame(WELCOME, 60, tick=reply.tick))
        return p

    def test_encrypted_full_size_exchange_and_reopen(self):
        _, game_port = self.start(*program("fixture"))
        _, gateway_port = self.gateway(game_port)
        token = (self.keys / "clients" / "1.token").read_bytes()
        body = secrets.token_bytes(MTU - 32)
        relay = Relay(gateway_port, (token, body[:64]))
        self.addCleanup(relay.close)
        client, local = self.client(relay.port)
        p = self.join(local)
        # Another process on loopback cannot steal an active player's replies.
        self.peer(local).send(HELLO, 123)
        p.send(UPDATE, 1, body)
        reply = p.read()
        self.assertEqual((reply.kind, reply.body), (UPDATE, body))
        self.assertFalse(relay.plaintext)
        self.assertTrue(all(relay.packets))
        p.send(BYE, QUIT)
        q = self.join(local)
        self.assertNotEqual(p.player, q.player)
        self.assertNotEqual(p.sock.getsockname(), q.sock.getsockname())
        q.send(UPDATE, 0, b"new peer")
        self.assertEqual(q.read().body, b"new peer")
        self.finish(client, signal.SIGINT)
        # A terminated tunnel releases its local port.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.bind((LOOPBACK, local))
        # A gracefully closed tunnel can immediately use the credential again.
        self.client(gateway_port)

    def test_signal_during_handshake(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
            sink.bind((LOOPBACK, 0))
            sink.settimeout(4)
            p = self.spawn(RUN, "client", "--host", LOOPBACK, "--port", sink.getsockname()[1],
                           "--token", self.keys / "clients" / "1.token")
            sink.recvfrom(65535)  # Wait for the first Initial before SIGTERM.
            self.finish(p)

    def test_delayed_replies_do_not_cross_a_reconnect(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as game:
            game.bind((LOOPBACK, 0))
            game.settimeout(3)
            _, gateway = self.gateway(game.getsockname()[1])
            _, local = self.client(gateway)
            client = self.peer(local)
            retired = Frame(PING, 200, secrets.token_bytes(16), 10)
            # Reuse a single socket, as a client behind a UDP relay would.
            for nonce in (111, 222):
                client.player, client.token = 0, bytes(16)
                client.send(HELLO, nonce)
                _, source = game.recvfrom(65535)
                client.token = secrets.token_bytes(16)
                challenge = client.frame(CHALLENGE, nonce)
                game.sendto(retired.encode(), source)
                game.sendto(client.frame(CHALLENGE, nonce - 1).encode(), source)
                game.sendto(challenge.encode(), source)
                self.assertEqual(client.read(), challenge)
                client.send(JOIN, nonce, b"play")
                self.assertEqual(game.recvfrom(65535)[1], source)
                game.sendto(Frame(WELCOME, retired.player, retired.token, 60).encode(), source)
                client.player = nonce
                welcome = client.frame(WELCOME, 60)
                game.sendto(welcome.encode(), source)
                self.assertEqual(client.read(), welcome)
                game.sendto(retired.encode(), source)
                current = client.frame(UPDATE, 1, b"current")
                game.sendto(current.encode(), source)
                self.assertEqual(client.read(), current)
                retired = client.frame(PING, 10)

    def test_silent_client_replacement_keeps_gateway_port(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as game:
            game.bind((LOOPBACK, 0))
            game.settimeout(2)
            _, gateway = self.gateway(game.getsockname()[1])
            _, local = self.client(gateway)
            first, second = self.peer(local), self.peer(local)
            first.send(HELLO, 1)
            before, source = game.recvfrom(65535)
            self.assertEqual(before, first.frame(HELLO, 1).encode())
            first.sock.close()  # No BYE. A replacement has to wait for silence.
            second.send(HELLO, 2)
            self.assertFalse(select.select([game], [], [], 0.1)[0])
            deadline = monotonic() + 4
            while monotonic() < deadline:
                second.send(HELLO, 2)
                if select.select([game], [], [], 0.2)[0]:
                    self.assertEqual(game.recvfrom(65535),
                                     (second.frame(HELLO, 2).encode(), source))
                    return
            self.fail("fresh local HELLO could not replace silent peer")

    def test_two_credentials_keep_sessions_separate(self):
        game, game_port = self.start(*program("fixture"))
        gateway, port = self.gateway(game_port)
        first, a = self.client(port)
        second, b = self.client(port, 2)
        p, q = self.join(a), self.join(b)
        self.assertNotEqual(p.player, q.player)
        p.send(UPDATE, 0, b"one")
        q.send(UPDATE, 0, b"two")
        self.assertEqual(p.read().body, b"one")
        self.assertEqual(q.read().body, b"two")
        self.finish(game)
        for peer in (p, q):
            self.assertEqual(peer.read(respond=False), peer.frame(BYE, SHUTDOWN))
        self.finish(gateway, signal.SIGINT)
        for process in (first, second):
            self.assertEqual(process.wait(timeout=4), 0)

    def test_reject_untrusted_ca_name_credential_and_duplicate(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
            sink.bind((LOOPBACK, 0))
            _, port = self.gateway(sink.getsockname()[1])
            base = ("client", "--host", LOOPBACK, "--port", str(port), "--local-port", "0")
            token = ("--token", self.keys / "clients" / "1.token")
            ca = ("--ca", self.keys / "ca.pem")
            self.rejected(*base, *token, "--ca", self.other / "ca.pem")
            self.rejected(*base, *token, *ca, "--server-name", "unrelated.invalid")
            self.rejected(*base, *ca, "--token", self.other / "clients" / "1.token")
            self.client(port)
            self.rejected(*base, *token, *ca)
            self.assertFalse(select.select([sink], [], [], 0.05)[0])

    def test_atomic_rotation_and_revocation(self):
        directory = shutil.copytree(self.keys / "clients", self.root / "rotating")
        _, game_port = self.start(*program("fixture"))
        gateway, port = self.gateway(game_port, directory)
        old, _ = self.client(port)
        retained, local = self.client(port, 2)
        peer = self.join(local)

        def reload(expected):
            gateway.send_signal(signal.SIGHUP)
            self.assertTrue(select.select([gateway.stderr], [], [], 4)[0])
            self.assertIn(expected, gateway.stderr.readline())

        def revoked(process):
            _, errors = process.communicate(timeout=4)
            self.assertEqual(process.returncode, 1, errors)
            self.assertIn(b"gateway connection lost", errors)

        staged = self.root / "staged.token"
        staged.write_bytes(b"invalid")
        staged.chmod(0o600)
        staged.replace(directory / "1.token")
        reload(b"reload rejected, keeping previous clients")
        self.assertIsNone(old.poll())

        new = self.other / "clients" / "1.token"
        shutil.copy(new, staged)
        staged.replace(directory / "1.token")
        reload(b"clients=2 revoked=1")
        peer.send(UPDATE, 1, b"still playing")
        self.assertEqual(peer.read().body, b"still playing")
        revoked(old)
        replacement, _ = self.client(port, token=new)
        self.rejected("client", "--host", LOOPBACK, "--port", str(port),
                      "--local-port", "0", "--ca", self.keys / "ca.pem",
                      "--token", self.keys / "clients" / "1.token")

        for path in directory.iterdir():
            path.unlink()
        reload(b"clients=0 revoked=2")
        revoked(retained)
        revoked(replacement)

    def test_tls_alone_and_plain_udp_do_not_reach_game(self):
        async def unadmitted(port):
            config = configuration(client=True)
            config.verify_mode = ssl.CERT_REQUIRED
            config.server_name = LOOPBACK
            config.load_verify_locations(cafile=str(self.keys / "ca.pem"))
            async with connect(LOOPBACK, port, configuration=config) as link:
                link._quic.send_datagram_frame(Frame(HELLO, sequence=5).encode())
                link.transmit()
                await asyncio.wait_for(link.wait_closed(), 3)

        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
            sink.bind((LOOPBACK, 0))
            _, port = self.gateway(sink.getsockname()[1])
            sink.sendto(Frame(HELLO, sequence=4).encode(), (LOOPBACK, port))
            asyncio.run(unadmitted(port))
            self.assertFalse(select.select([sink], [], [], 0.05)[0])

    def test_inadequate_datagram_capacity_is_rejected(self):
        async def small_peer(port):
            config = configuration(client=True)
            config.server_name = LOOPBACK
            config.verify_mode = ssl.CERT_REQUIRED
            config.load_verify_locations(cafile=str(self.keys / "ca.pem"))
            config.max_datagram_frame_size = 512
            token = (self.keys / "clients" / "1.token").read_bytes()
            async with connect(LOOPBACK, port, configuration=config) as link:
                link._quic.send_stream_data(0, token, end_stream=True)
                link.transmit()
                await asyncio.wait_for(link.wait_closed(), 4)
                self.assertNotEqual(link._quic._close_event.error_code, 0)

        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
            sink.bind((LOOPBACK, 0))
            _, port = self.gateway(sink.getsockname()[1])
            asyncio.run(small_peer(port))
            self.assertFalse(select.select([sink], [], [], 0.05)[0])
            # Rejected setup releases its grant immediately.
            self.client(port)

    def test_mismatched_certificate_and_key(self):
        self.rejected("gateway", "--port", "0", "--cert", self.keys / "server.pem",
                      "--key", self.other / "server.key", "--clients", self.keys / "clients")

    def test_oversize_is_dropped_without_truncating(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
            sink.bind((LOOPBACK, 0))
            sink.settimeout(2)
            _, port = self.gateway(sink.getsockname()[1])
            _, local = self.client(port)
            p = self.peer(local)
            p.sock.send(bytes(MTU + 1))
            p.sock.send(b"valid")
            data, source = sink.recvfrom(65535)
            self.assertEqual(data, b"valid")
            sink.sendto(bytes(MTU + 1), source)
            sink.sendto(b"response", source)
            self.assertEqual(p.sock.recv(65535), b"response")

    def test_private_material_and_exclusive_creation(self):
        path = self.root / "new.token"
        subprocess.run([RUN, "issue", "--file", path], check=True, timeout=5)
        self.assertEqual(path.stat().st_mode & 0o077, 0)
        self.assertEqual((self.keys / "server.key").stat().st_mode & 0o077, 0)
        self.rejected("issue", "--file", path)
        self.rejected("init", "--dir", self.keys)
        path.chmod(0o644)
        self.rejected("client", "--host", LOOPBACK, "--token", path)

    def test_pacing_recovers_without_accumulating_unbounded_credit(self):
        with patch("relay.time.monotonic", return_value=0) as clock:
            budget = Budget(8)
            self.assertTrue(budget.take() and budget.take())
            self.assertFalse(budget.take())
            clock.return_value = 0.125
            self.assertTrue(budget.take())
            self.assertFalse(budget.take())
            clock.return_value = 300
            self.assertTrue(budget.take() and budget.take())
            self.assertFalse(budget.take())

    def test_quic_pending_datagrams_are_bounded(self):
        async def stalled():
            core = Mock(active_path=(0, None, None, 0, 0, UDP_SIZE),
                        congestion_window=16384, bytes_in_flight=0, state="connected")
            quic = Mock(_core=core, _close_event=None)
            link = Link(quic)
            link.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            link.sock.bind((LOOPBACK, 0))
            link.sock.setblocking(False)
            try:
                # The native sender accepts input but reports no progress.
                with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as local,
                      patch.object(link, "transmit")):
                    for _ in range(MAX_QUEUED + 1):
                        local.sendto(b"input", link.sock.getsockname())
                        link.from_game()
                    self.assertEqual(quic.send_datagram_frame.call_count, MAX_QUEUED)
                    self.assertEqual(link.stats["dropped"], 1)
                    self.assertEqual(len(link.stalls), MAX_QUEUED)
                    for uid in (4, 1, 4, MAX_OUTSTANDING + 1):
                        link.quic_event_received(PingAcknowledged(uid))
                    self.assertEqual(link.acked, 4)
                    self.assertEqual(len(link.stalls), MAX_QUEUED - 4)
                    self.assertTrue(link.forward(b"next"))
            finally:
                link.release()

        asyncio.run(stalled())

    def test_congestion_control_and_lost_transport_markers(self):
        async def exercise():
            core = Mock(active_path=(0, None, None, 0, 0, UDP_SIZE),
                        congestion_window=16384, bytes_in_flight=16000, state="connected")
            quic = Mock(_core=core, _close_event=None)
            link = Link(quic)

            def flushed():
                total = core.active_path[3] + 30
                core.active_path = (0, None, None, total, 0, UDP_SIZE)

            try:
                with patch.object(link, "transmit", side_effect=flushed):
                    self.assertFalse(link.forward(b"blocked by congestion"))
                    core.bytes_in_flight = 0
                    core.active_path = (0, None, None, 0, 0, UDP_SIZE - 1)
                    self.assertFalse(link.forward(b"insufficient path capacity"))
                    quic.send_datagram_frame.assert_not_called()
                    flushed()
                    for _ in range(MAX_OUTSTANDING):
                        self.assertTrue(link.forward(b"data"))
                    self.assertFalse(link.forward(b"no credit"))
                    self.assertEqual(link.probes, 1)
                    self.assertFalse(link.forward(b"still waiting"))
                    self.assertEqual(link.probes, 1)
                    self.assertFalse(link.stalls)
                    self.assertEqual(link.submitted, MAX_OUTSTANDING)
                    link.quic_event_received(PingAcknowledged(link.submitted))
                    self.assertEqual(link.probes, 0)
                    self.assertTrue(link.forward(b"credit returned"))
            finally:
                link.release()

        asyncio.run(exercise())

    def test_client_drain_has_a_deadline(self):
        async def shutdown():
            link = Link(Mock(_core=None, _close_event=None))
            with patch.object(link, "transmit"):
                link.close()
                await asyncio.wait_for(link.wait_closed(), 2)

        asyncio.run(shutdown())


class SecureGames(Harness):
    """Two compiled players, two distinct credentials, one gateway per game."""

    def match(self, name, *server_args):
        game, game_port = self.start(*program(name, "--", "serve", 0, *server_args))
        _, gateway = self.gateway(game_port)
        ports = [self.client(gateway, i)[1] for i in (1, 2)]
        players = [self.spawn(*program(name, "--", "join", port, 5, *mode))
                   for port, mode in zip(ports, [("recover",), ()])]
        outputs = [self.finish(p, sig=None, timeout=15) for p in players]
        server = self.finish(game)
        stats = []
        for output in [*outputs, server]:
            print(output.rstrip(), flush=True)
            stats.append({k: int(v) for k, v in re.findall(r"(\w+)=(-?\d+)", output)})
        recovering, regular, server = stats
        self.assertEqual(server["joins"], 3)
        self.assertNotEqual(recovering["seat"], regular["seat"])
        for output, player, recover in zip(outputs, [recovering, regular], [1, 0]):
            seats = re.findall(r"^connected (\d+)$", output, re.MULTILINE)
            self.assertEqual(seats, [str(player["seat"])] * (1 + recover))
            self.assertEqual(player["reconnects"], recover)
        return recovering, regular, server

    def test_rts(self):
        recovering, regular, server = self.match("rts", 2048)
        self.assertEqual(server["units"], 2048)
        for player, recover in [(recovering, 1), (regular, 0)]:
            self.assertEqual(player["desyncs"], recover)
            self.assertGreaterEqual(player["checkpoints"], 3 if recover else 1)
            self.assertGreater(player["turns"], 0)
            self.assertGreater(player["orders"], 0)

    def test_fps(self):
        recovering, regular, server = self.match("fps")
        self.assertGreater(recovering["misses"], 0)
        self.assertGreater(recovering["repairs"], 0)
        self.assertGreater(server["shots"], 0)
        self.assertLess(server["bytes"], server["raw_bytes"])
        for player in (recovering, regular):
            self.assertEqual(player["snapshots"], player["full"] + player["deltas"])
            self.assertGreater(player["full"], 0)
            self.assertGreater(player["deltas"], 0)
            self.assertGreater(player["confirmed"], 0)


if __name__ == "__main__":
    unittest.main(defaultTest="SecureTransport", verbosity=2)
