"""Verify the workload runner's local network simulation without a wall clock."""

from collections import Counter
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from io import StringIO
from random import Random
import unittest
from unittest.mock import patch

import games
from integration import ACK, BYE, HELLO, MESSAGE, PING, UPDATE, WELCOME, Frame


class Links(unittest.TestCase):
    def test_orders_must_reach_the_simulation_for_every_player(self):
        hashes = {1: 11, 2: 22}
        clients = [
            {"seat": 5, "orders": 2, "at": 1, "digest": 11},
            {"seat": 3, "orders": 2, "at": 2, "digest": 22},
        ]
        server = {"orders": 2}
        with self.assertRaisesRegex(AssertionError, "seat 5 applied 0"):
            games.verify_rts_clients(server, clients, hashes, Counter({3: 2}))
        with self.assertRaisesRegex(AssertionError, "count differs"):
            games.verify_rts_clients(server, clients, hashes, Counter({3: 2, 5: 1}))
        games.verify_rts_clients(server, clients, hashes, Counter({3: 1, 5: 1}))
        self.assertEqual([c["applied_orders"] for c in clients], [1, 1])

    def test_jitter_bounds_and_fixed_delays(self):
        rng = Random(0)
        link = games.Link(80, 5, 0, 1)
        stats = Counter()
        samples = [link.delay(rng, stats, UPDATE, False) for _ in range(1000)]
        self.assertLessEqual(max(samples), 0.045)
        self.assertGreaterEqual(min(samples), 0.035)
        self.assertTrue(min(samples) < 0.04 < max(samples))
        self.assertEqual(stats, {"up": 1000})
        fixed = games.Link(77, 0, 0, 1)
        self.assertEqual(fixed.delay(rng, stats, HELLO, True), 0.0385)

    def test_data_and_ack_loss_in_both_directions(self):
        rng = Random(42)
        stats = Counter()
        link = games.Link(50, 0, 10, 2)
        for incoming, key in [(False, "up"), (True, "down")]:
            for kind in (HELLO, WELCOME, BYE, PING):
                for _ in range(50):
                    self.assertEqual(link.delay(rng, stats, kind, incoming), 0.025)
            for kind in (MESSAGE, ACK, UPDATE):
                drops = sum(link.delay(rng, stats, kind, incoming) is None for _ in range(1000))
                self.assertTrue(50 < drops < 150)
            self.assertEqual(stats[key], 3000)
            self.assertTrue(200 < stats[key + "_lost"] < 400)

    def test_independent_queues_across_a_reconnect(self):
        with ExitStack() as stack:
            link = games.Link(80, 0, 0, 2)
            peers = [games.Impairment(stack, 7777, link=link, player=i) for i in range(2)]
            a, b = ("127.0.0.1", 5001), ("127.0.0.1", 5002)
            hello = Frame(HELLO).encode()
            reply = Frame(WELCOME).encode()
            peers[0].route(hello, a, 0)
            peers[1].route(hello, b, 0)
            for p in peers:
                p.route(reply, p.game, 1)
            peers[0].route(hello, ("127.0.0.1", 5003), 2)
            peers[0].route(Frame(UPDATE).encode(), a, 3)
            self.assertEqual(len(peers[0].queue), 3)
            self.assertEqual(len(peers[1].queue), 2)
            self.assertIn((1.04, reply, a), peers[0].queue)
            self.assertIn((1.04, reply, b), peers[1].queue)

    def test_zero_loss_baseline_uses_the_same_relay(self):
        for flag in ("--rtt-ms", "--jitter-ms", "--loss-percent"):
            with self.subTest(flag=flag), redirect_stdout(StringIO()):
                with patch("sys.argv", ["games.py", "fps", flag, "0"]):
                    with patch("games.match", return_value={}) as launch:
                        games.main()
                launch.assert_called_once()
                self.assertEqual(launch.call_args.args[1].link, games.Link(0, 0, 0, 1))

    def test_invalid_profiles_cannot_launch_games(self):
        for flags in (
            "--rtt-ms -1",
            "--rtt-ms 401",
            "--rtt-ms 80 --jitter-ms 41",
            "--loss-percent nan",
            "--loss-percent 21",
            "--link-players 0",
            "--players 3 --link-players 4",
            "--impaired --loss-percent 1",
            "--impaired --loss-percent 0",
            "--outage --seconds 10 --rtt-ms 50",
        ):
            with self.subTest(flags=flags), redirect_stderr(StringIO()):
                with patch("sys.argv", ["games.py", "both", *flags.split()]):
                    with patch("games.match") as launch, self.assertRaises(SystemExit) as exc:
                        games.main()
                self.assertEqual(exc.exception.code, 2)
                launch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
