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
    def test_grouped_tunnel_stats(self):
        output = (
            "client closed {'admitted': 1, 'sent': 100, 'dropped': 2}\n"
            "example warning {'dropped': 8}\n"
            "client closed {'admitted': 1, 'sent': 180}\n"
            "gateway closed {'admitted': 2, 'sent': 290}\n"
        )
        self.assertEqual(
            games.adapter_counts(output, "client"), dict(admitted=2, sent=280, dropped=2)
        )
        self.assertEqual(games.adapter_counts(output, "gateway"), dict(admitted=2, sent=290))

    def test_feedback_reports_player_tail_and_median_separately(self):
        players = [{"p95_feedback_us": us} for us in (18_000, 28_000, 190_000, 24_000)]
        line = games.feedback_group(players, "regular")
        self.assertIn("26.0 ms median p95", line)
        self.assertIn("190.0 ms worst player p95", line)
        self.assertEqual(games.feedback_group(players[:1], "impaired"), "18.0 ms impaired p95")

    def test_gateway_placement_and_defaults(self):
        self.assertEqual(games.tunnel_placement(None, 2, 64), ([], []))
        self.assertEqual(games.tunnel_placement([0, 1, 2], 2, 64), ([], []))
        self.assertEqual(games.tunnel_placement([0, 1, 2], 1, 16), ([], []))
        self.assertEqual(games.tunnel_placement([0, 2, 4, 6], 2, 64), ([0, 2], [4, 6]))
        self.assertEqual(games.tunnel_placement([0, 1, 2], 1, 17), ([0], [1, 2]))
        for flags, workers in [("", 1), ("--secure", 2), ("--secure --gateways 1", 1)]:
            with patch("sys.argv", ["games.py", "fps", "--players", "64", *flags.split()]):
                with patch("games.match", return_value={}) as launch, redirect_stdout(StringIO()):
                    games.main()
                self.assertEqual(launch.call_args.args[1].gateways, workers)

    def test_isolated_cpu_stat_excludes_duplicate_guest_time(self):
        with patch("games.Path.read_text", return_value="cpu 1 1\ncpu4 10 5 20 50 0 0 0 15 7 3\n"):
            self.assertEqual(games.cpu_sample(4), (100, 15))
            self.assertIsNone(games.cpu_sample(0))
        with patch("games.Path.read_text", side_effect=OSError):
            self.assertIsNone(games.cpu_sample(4))

    def test_tick_continuity_and_capacity(self):
        run = dict(
            slots=64,
            peak_players=64,
            first_tick=90,
            last_tick=689,
            turns=600,
            recorded_turns=600,
            elapsed_us=9_983_334,
            full_room_ticks=590,
            skipped=0,
            pending_ticks=0,
            snapshot_hz=60,
            player_ticks=38_000,
            snapshot_attempts=38_000,
            full=1_000,
            deltas=37_000,
            dropped_updates=0,
            p99_step_us=16_666,
            over_budget=6,
        )
        self.assertAlmostEqual(games.measured_hz(run), 60, places=5)
        games.verify_cadence(run, 64)
        games.verify_realtime(run, 64, 10)
        for error in (
            dict(peak_players=63),
            dict(full_room_ticks=0),
            dict(skipped=1),
            dict(first_tick=89),
            dict(last_tick=688),
            dict(recorded_turns=599),
            dict(player_ticks=38_001),
            dict(deltas=36_999),
        ):
            with self.subTest(error=error), self.assertRaises(AssertionError):
                games.verify_cadence(run | error, 64)
        for problem in (
            dict(full_room_ticks=539),
            dict(elapsed_us=10_200_000),
            dict(pending_ticks=2),
            dict(p99_step_us=16_667),
            dict(over_budget=7),
            dict(dropped_updates=1, full=999),
        ):
            with self.subTest(problem=problem):
                games.verify_cadence(run | problem, 64)
                with self.assertRaises(AssertionError):
                    games.verify_realtime(run | problem, 64, 10)
        games.verify_cadence(run | dict(snapshot_hz=30, player_ticks=76_000), 64)

    def test_pause_must_create_backlog_and_recover(self):
        run = {"active_peak_backlog": 9, "pending_ticks": 1}
        games.verify_stall(run, 180, 180_000)
        with self.assertRaisesRegex(AssertionError, "not paused"):
            games.verify_stall(run, 180, 179_999)
        with self.assertRaisesRegex(AssertionError, "backlog"):
            games.verify_stall(run | {"active_peak_backlog": 4}, 180, 180_000)
        with self.assertRaisesRegex(AssertionError, "catch up"):
            games.verify_stall(run | {"pending_ticks": 2}, 180, 180_000)

    def test_deadline_limit_includes_a_single_late_step(self):
        run = {"turns": 10_000, "deadline_misses": 1}
        games.verify_deadlines(run, 0.01)
        games.verify_deadlines(run | {"deadline_misses": 0}, 0)
        out, err = StringIO(), StringIO()
        with (
            patch("sys.argv", ["games.py", "fps", "--max-late-percent", "0"]),
            patch("games.match", return_value={"server": run}),
            redirect_stdout(out),
            redirect_stderr(err),
            self.assertRaises(SystemExit) as exc,
        ):
            games.main()
        self.assertEqual(exc.exception.code, 1)
        self.assertIn('"deadline_misses": 1', out.getvalue())
        self.assertIn("1 of 10000 steps finished late", err.getvalue())

    def test_fps_benchmark_options(self):
        with patch(
            "sys.argv",
            [
                "games.py",
                "fps",
                "--players",
                "64",
                "--snapshot-hz",
                "60",
                "--stall-ms",
                "180",
                "--require-realtime",
            ],
        ):
            out, err = StringIO(), StringIO()
            failed = {
                "server": {"peak_players": 63, "active_peak_backlog": 10, "pending_ticks": 0},
                "paused_us": 180_000,
            }
            with patch("games.match", return_value=failed) as launch:
                with (
                    redirect_stdout(out),
                    redirect_stderr(err),
                    self.assertRaises(SystemExit) as exc,
                ):
                    games.main()
            self.assertEqual(exc.exception.code, 1)
            self.assertIn('"peak_players": 63', out.getvalue())
            self.assertIn("room never reached capacity", err.getvalue())
            options = launch.call_args.args[1]
            self.assertTrue(options.require_realtime)
            self.assertEqual(
                (options.players, options.snapshot_hz, options.stall_ms), (64, 60, 180)
            )
        for flags in (
            "fps --players 65",
            "rts --players 9",
            "fps --stall-ms 99",
            "fps --stall-ms 501",
            "rts --stall-ms 180",
            "both --require-realtime",
            "rts --max-late-percent 1",
            "fps --max-late-percent -0.5",
            "fps --max-late-percent 101",
            "fps --max-late-percent nan",
        ):
            with self.subTest(flags=flags), redirect_stderr(StringIO()):
                with patch("sys.argv", ["games.py", *flags.split()]):
                    with patch("games.match") as launch, self.assertRaises(SystemExit) as exc:
                        games.main()
                    self.assertEqual(exc.exception.code, 2)
                    launch.assert_not_called()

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
