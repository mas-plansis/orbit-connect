from __future__ import annotations

import json
import unittest
from unittest.mock import patch

from orbit_connect import egress, egress_agent as agent


class ControlTests(unittest.TestCase):
    def setUp(self):
        self.home = dict(using_orbit=True, static_exit_enabled=True, final_ip="1.1.1.1")

    def test_only_working_home_static_exit_can_set_reference(self):
        self.assertEqual(egress.trusted_address(self.home), "1.1.1.1")
        for key in ("mac_changed", "static_exit_blocked", "traffic_blocked",
                    "using_orbit", "static_exit_enabled"):
            with self.subTest(key=key), self.assertRaises(egress.EgressError):
                egress.trusted_address({**self.home, key: not self.home.get(key)})
        for ip in ("127.0.0.1", "169.254.1.1", "::1", "224.1.1.1", "1.1.1.1; exit", None):
            with self.assertRaises(egress.EgressError):
                egress.trusted_address({**self.home, "final_ip": ip})

    @patch.object(egress, "authorize")
    @patch.object(egress, "installed", return_value=False)
    def test_portable_cannot_launch_agent(self, _, auth):
        with self.assertRaises(egress.EgressError):
            egress.EgressControl().enable(self.home)
        auth.assert_not_called()

    @patch.object(egress, "STATE")
    @patch.object(egress, "installed", return_value=True)
    @patch.object(egress.time, "CLOCK_BOOTTIME", create=True)
    @patch.object(egress.time, "clock_gettime", return_value=100)
    @patch.object(egress.Path, "is_dir", return_value=True)
    def test_stale_status_never_shows_active(self, alive, now, clock, ready, path):
        control = egress.EgressControl()
        for timestamp, state in ((99, "trusted"), (80, "error"), (110, "error")):
            path.read_text.return_value = json.dumps(dict(
                pid=100, updated=timestamp, expected_ip="1.1.1.1", measured_ip="1.1.1.1", state="trusted"))
            self.assertEqual(control.snapshot.state, state)
        alive.return_value = False
        path.read_text.return_value = json.dumps(dict(
            pid=100, updated=99, state="trusted", expected_ip="1.1.1.1", measured_ip="1.1.1.1"))
        self.assertEqual(control.snapshot.state, "error")

    @patch.object(agent, "report")
    @patch.object(agent, "run")
    def test_only_matching_route_receives_short_lease(self, run, report):
        agent.apply_result("1.1.1.1", (3, "192.0.2.1", "1.1.1.1"))
        batch = run.call_args.kwargs["data"]
        self.assertIn("3 . 192.0.2.1 timeout 12s", batch)
        self.assertEqual(report.call_args.args[0], "trusted")
        for result in (None, (3, "192.0.2.1", "1.0.0.1")):
            agent.apply_result("1.1.1.1", result)
            self.assertEqual(run.call_args.kwargs["data"], "flush set inet orbit_connect lease\n")
            self.assertEqual(report.call_args.args[0], "blocked")

    @patch.object(agent, "run", side_effect=OSError)
    @patch.object(agent, "report")
    def test_failed_apply_does_not_confirm(self, report, run):
        with self.assertRaises(OSError):
            agent.apply_result("1.1.1.1", (2, "192.0.2.1", "1.1.1.1"))
        report.assert_not_called()

    def test_scoped_default_drop_policy(self):
        rules = agent.rules(True)
        self.assertIn("delete table inet orbit_connect", rules)
        self.assertNotIn("flush ruleset", rules)
        self.assertIn("policy drop", rules)
        self.assertNotIn("ct state established", rules)
        self.assertIn("meta oif . ip saddr @lease", rules)
        self.assertIn("meta skuid 0", rules)
        self.assertNotIn("ip6 saddr @lease", rules)

    @patch.object(agent, "run")
    def test_reject_foreign_table_and_invalid_commands(self, run):
        run.side_effect = ["table inet orbit_connect", "chain foreign {"]
        with self.assertRaises(RuntimeError):
            agent.owned_table()
        run.reset_mock()
        for args in (["enable", "1.1.1.1;"], ["disable", "*"], ["eval"]):
            with self.assertRaises(ValueError):
                agent.control(args)
        run.assert_not_called()
