"""A native Goose client and arena with a controlled loopback relay between them."""

import heapq
import select
import signal
import socket
import subprocess
from time import monotonic
import unittest

from integration import ACK, CHALLENGE, HELLO, JOIN, MESSAGE, UPDATE, WELCOME, Frame, Peer, program


def stop(process):
    if process.poll() is None:
        process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()
        raise
    finally:
        process.stdout.close()


class Match(unittest.TestCase):
    def launch(self, name, *args):
        process = subprocess.Popen(program(name, "--", *args), stdout=subprocess.PIPE, text=True)
        self.addCleanup(stop, process)
        return process

    def test_shutdown_wins_over_pending_input(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=sig):
                proc = self.launch("udp_test", "--wait-stop")
                self.assertTrue(select.select([proc.stdout], [], [], 5)[0])
                self.assertEqual(proc.stdout.readline(), "ready\n")
                proc.send_signal(sig)
                self.assertEqual(proc.wait(timeout=5), 0)
                self.assertEqual(proc.stdout.read(), "closed\n")

    def test_ipv6_match(self):
        game = self.launch("arena", "[::1]:0")
        self.assertTrue(select.select([game.stdout], [], [], 5)[0])
        ready, port = game.stdout.readline().split()
        self.assertEqual(ready, "ready")
        bot = self.launch("client", f"[::1]:{port}", "bot", "1")
        self.assertEqual(bot.wait(timeout=5), 0)
        output = bot.stdout.read()
        self.assertTrue(output.startswith("connected "), output)
        self.assertRegex(output, r"snapshots=[1-9]\d* ")
        game.terminate()
        self.assertEqual(game.wait(timeout=5), 0)
        self.assertIn("joins=1 ", game.stdout.read())

    def test_loss_delay_and_reordering(self):
        game = self.launch("arena", "0")
        self.assertTrue(select.select([game.stdout], [], [], 5)[0])
        ready, port = game.stdout.readline().split()
        self.assertEqual(ready, "ready")
        address = ("127.0.0.1", int(port))

        # Stationary opponent. The arena only knows its position on the
        # server. The bot must receive snapshots, move and request a tag.
        opponent = Peer(address)
        self.addCleanup(opponent.sock.close)
        opponent.send(HELLO, 1)
        challenge = opponent.read()
        self.assertEqual(challenge.kind, CHALLENGE)
        opponent.token = challenge.token
        opponent.send(JOIN, 1, b"tag-v1")
        self.assertEqual(opponent.read().kind, WELCOME)

        relay = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(relay.close)
        relay.bind(("127.0.0.1", 0))
        bot = self.launch("client", str(relay.getsockname()[1]), "bot", "5")
        client = None
        # Drop the first of each, both directions for reliable messages.
        drop = {(True, CHALLENGE), (True, WELCOME), (True, MESSAGE), (False, MESSAGE), (True, ACK)}
        pending = []
        end = monotonic() + 15
        while bot.poll() is None:
            now = monotonic()
            self.assertLess(now, end, "bot deadline exceeded")
            while pending and pending[0][0] <= now:
                _, data, dest = heapq.heappop(pending)
                relay.sendto(data, dest)
            delay = min(0.05, pending[0][0] - now) if pending else 0.05
            if not select.select([relay], [], [], delay)[0]:
                continue
            data, source = relay.recvfrom(65535)
            frame = Frame.decode(data)
            inbound = source == address
            if not inbound:
                client = source
            if (inbound, frame.kind) in drop:
                drop.remove((inbound, frame.kind))
                continue
            # 15 ms each way, plus one delayed and one lost snapshot
            # per ten. The delayed one should count as stale at the client.
            latency = 0.015
            if inbound and frame.kind == UPDATE:
                if frame.sequence % 10 == 4:
                    continue
                if frame.sequence % 10 == 7:
                    latency += 0.09
            heapq.heappush(pending, (monotonic() + latency, data, client if inbound else address))

        output = bot.stdout.read()
        self.assertEqual(bot.returncode, 0, output)
        self.assertFalse(drop, f"did not exercise {drop}")
        self.assertTrue(output.startswith("connected "), output)
        metrics = dict(pair.split("=") for pair in output.splitlines()[-1].split())
        for key in ("replies", "score", "samples", "stale"):
            self.assertGreater(int(metrics[key]), 0, output)
        self.assertGreater(int(metrics["snapshots"]), 20, output)
        self.assertGreaterEqual(int(metrics["rtt_us"]), 29000, output)
        game.terminate()
        self.assertEqual(game.wait(timeout=5), 0)
        self.assertIn("joins=2 ", game.stdout.read())


if __name__ == "__main__":
    unittest.main(verbosity=2)
