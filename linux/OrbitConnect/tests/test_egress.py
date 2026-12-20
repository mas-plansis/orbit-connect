from __future__ import annotations

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from orbit_connect import egress, egress_agent as agent


class ControlTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        approval = patch.object(agent, "APPROVAL", Path(tmp.name)/"approval")
        approval.start()
        self.addCleanup(approval.stop)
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
        path.read_text.return_value = json.dumps(dict(
            pid=100, updated=99, state="trusted", expected_ip="1.1.1.1", measured_ip="1.1.1.1"))
        self.assertEqual(control.snapshot.state, "error")
        for timestamp, state in ((99, "trusted"), (80, "error"), (110, "error")):
            path.read_text.return_value = json.dumps(dict(
                protocol=agent.PROTOCOL, pid=100, updated=timestamp, expected_ip="1.1.1.1", measured_ip="1.1.1.1", state="trusted"))
            self.assertEqual(control.snapshot.state, state)
        alive.return_value = False
        path.read_text.return_value = json.dumps(dict(
            protocol=agent.PROTOCOL, pid=100, updated=99, state="trusted", expected_ip="1.1.1.1", measured_ip="1.1.1.1"))
        self.assertEqual(control.snapshot.state, "error")

    @patch.object(agent, "report")
    @patch.object(agent, "run")
    def test_only_matching_route_receives_short_lease(self, run, report):
        guard = agent.RouteGuard("1.1.1.1")
        result = (3, "192.0.2.1", "1.1.1.1")
        guard.apply(result)
        self.assertEqual(report.call_args.args[0], "pending")
        self.assertNotIn("add element", run.call_args.kwargs["data"])
        agent.APPROVAL.write_text(guard.challenge)
        guard.consume_approval()
        self.assertEqual(run.call_count, 1)
        guard.apply(result)
        batch = run.call_args.kwargs["data"]
        self.assertIn("3 . 192.0.2.1 timeout 8s", batch)
        self.assertEqual(report.call_args.args[0], "trusted")
        for result in (None, (3, "192.0.2.1", "1.0.0.1")):
            guard.apply(result)
            self.assertEqual(run.call_args.kwargs["data"], "flush set inet orbit_connect lease\n")
            self.assertEqual(report.call_args.args[0], "blocked")

    @patch.object(agent, "run", side_effect=OSError)
    @patch.object(agent, "report")
    def test_failed_apply_does_not_confirm(self, report, run):
        with self.assertRaises(OSError):
            agent.RouteGuard("1.1.1.1").apply((2, "192.0.2.1", "1.1.1.1"))
        report.assert_not_called()

    def test_reboot_retains_reference_without_runtime_state(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(agent, "CONFIG", Path(tmp)/"policy"), \
                patch.object(agent, "STATE", Path(tmp)/"state"), patch.object(agent, "run") as run, \
                patch.object(agent, "owned_table", return_value=False), patch.object(agent, "monitor") as monitor, \
                patch.dict(agent.os.environ, PKEXEC_UID="0"), patch.object(agent.time, "sleep"), \
                patch.object(egress, "CONFIG", agent.CONFIG), patch.object(egress, "STATE", agent.STATE):
            with self.assertRaises(RuntimeError):
                agent.control(["enable", "1.1.1.1"])
            run.assert_any_call("systemctl", "enable", "--now", agent.UNIT)
            self.assertEqual(agent.CONFIG.stat().st_mode & 0o777, 0o600)
            self.assertTrue(egress.EgressControl().enabled)
            self.assertEqual(egress.EgressControl().snapshot.state, "error")
            agent.service("lock")
            self.assertIn("policy drop", run.call_args.kwargs["data"])
            agent.service("monitor")
            monitor.assert_called_once_with("1.1.1.1")
            agent.control(["close"])
            run.assert_called_with("systemctl", "restart", agent.UNIT)
            self.assertTrue(egress.EgressControl().enabled)
            agent.control(["disable"])
            self.assertFalse(egress.EgressControl().enabled)

    @patch.object(agent, "run")
    @patch.object(agent, "report")
    def test_no_replay_after_network_change_or_interruption(self, report, run):
        guard = agent.RouteGuard("1.1.1.1")
        for change in (None, (2, "192.0.2.2", "1.1.1.1"), (3, "192.0.2.1", "1.1.1.1"),
                       (2, "192.0.2.1", "1.0.0.1")):
            initial = (2, "192.0.2.1", "1.1.1.1")
            guard.apply(initial)
            old = guard.challenge
            agent.APPROVAL.write_text(old)
            guard.consume_approval()
            guard.apply(change)
            guard.apply(initial)
            agent.APPROVAL.write_text(old)
            guard.consume_approval()
            guard.apply(initial)
            self.assertFalse(guard.authorized)
            self.assertNotEqual(old, guard.challenge)
            self.assertEqual(report.call_args.args[0], "pending")
        self.assertTrue(all("add element" not in c.kwargs["data"] for c in run.call_args_list))

    @patch.object(agent.socket, "if_nametoindex", return_value=2)
    @patch.object(agent, "run")
    def test_same_address_on_ethernet_or_tap_cannot_authorize(self, run, index):
        route = json.dumps([dict(dev="example", prefsrc="192.0.2.1")])
        for kind, mode in (("ether", ""), ("tun", "tap"), ("tun", "tun"), ("wireguard", "")):
            link = dict(ifindex=2, flags=["UP"], linkinfo=dict(info_kind=kind, info_data=dict(type=mode)))
            run.side_effect = [route, route, json.dumps([link])]
            if mode == "tun" or kind == "wireguard":
                self.assertEqual(agent.tunnel_route(), (2, "192.0.2.1", "example"))
            else:
                with self.assertRaises(ValueError):
                    agent.tunnel_route()
        run.side_effect = [route, route.replace("example", "other")]
        with self.assertRaises(ValueError):
            agent.tunnel_route()

    def test_edit_exceptions_while_blocked(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(agent, "CONFIG", Path(tmp)/"policy"), \
                patch.object(agent, "STATE", Path(tmp)/"state"), patch.object(agent, "run") as run, \
                patch.object(agent, "owned_table", return_value=True):
            agent.save_policy(dict(expected="8.8.8.8", group=1, endpoint="tcp:192.0.2.1:80"))
            agent.APPROVAL.write_text("stale")
            values = "tcp:192.168.1.1:3000, udp:192.0.2.2:443"
            agent.control(["exceptions", values])
            self.assertEqual(run.call_args_list[0].args, ("systemctl", "stop", agent.UNIT))
            batch = run.call_args_list[1].kwargs["data"]
            self.assertIn("policy drop", batch)
            self.assertIn("192.168.1.1 tcp dport 3000 accept", batch)
            self.assertIn("192.0.2.2 udp dport 443 accept", batch)
            self.assertNotIn("192.0.2.1 tcp", batch)
            self.assertNotIn("add element", batch)
            self.assertFalse(agent.APPROVAL.exists())
            run.assert_called_with("systemctl", "start", agent.UNIT)
            with self.assertRaises(ValueError):
                agent.control(["exceptions", "tcp:192.0.2.1:53"])
            self.assertEqual(json.loads(agent.CONFIG.read_text())["endpoint"], values)
            agent.control(["exceptions", ""])
            self.assertNotIn("192.168.1.1", run.call_args_list[-2].kwargs["data"])
            agent.CONFIG.write_text("{")
            with self.assertRaises(ValueError):
                agent.service("lock")
            self.assertIn("policy drop", run.call_args.kwargs["data"])

    def test_exceptions_are_exact(self):
        for invalid in ("tcp:0.0.0.0:80", "tcp:192.0.2.1:0", "udp:192.0.2.1:65536",
                        "tcp:example.com:443", "tcp:192.0.2.1:443 accept", "all:192.0.2.1:443"):
            with self.assertRaises(ValueError):
                agent.endpoint_rule(invalid)
        rules = agent.rules(False, "udp:192.0.2.1:500, tcp:192.168.1.1:80")
        self.assertIn("ip daddr 192.0.2.1 udp dport 500 accept", rules)
        self.assertIn("ip daddr 192.168.1.1 tcp dport 80 accept", rules)
        self.assertNotIn("192.168.0.0/16", rules)

    @patch.object(egress, "authorize")
    @patch.object(egress.EgressControl, "snapshot", new_callable=unittest.mock.PropertyMock)
    def test_change_during_confirmation_never_approves(self, snapshot, authorize):
        snapshot.return_value = egress.Snapshot("pending", "", True, challenge="new")
        with self.assertRaises(egress.EgressError):
            egress.EgressControl().approve("old")
        authorize.assert_not_called()
        egress.EgressControl().approve("new")
        authorize.assert_called_once_with("approve", "new")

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
