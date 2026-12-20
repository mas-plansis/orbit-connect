from types import SimpleNamespace
import unittest

from orbit_connect.ui_model import connection_state, control_state, node_count


class PresentationTests(unittest.TestCase):
    def test_control_requires_active_agent(self):
        snapshot = SimpleNamespace(installed=False, state="trusted")
        self.assertEqual(control_state(True, snapshot), "error")
        snapshot.installed = True
        self.assertEqual(control_state(False, snapshot), "off")
        self.assertEqual(control_state(True, snapshot), "trusted")
        snapshot.state = "off"
        self.assertEqual(control_state(True, snapshot), "error")

    def test_no_stale_success_during_recheck(self):
        for state in ("checking", "error"):
            self.assertEqual(connection_state({"using_orbit": True}, state), "unknown")
        self.assertEqual(connection_state({"using_orbit": True}, "blocked"), "blocked")
        self.assertEqual(connection_state({"mac_changed": True}, "off"), "unknown")
        self.assertEqual(connection_state({"using_orbit": False}, "off"), "direct")

    def test_roaming_and_router_block(self):
        self.assertEqual(connection_state(None, "pending"), "pending")
        self.assertEqual(connection_state({"traffic_blocked": True}, "pending"), "blocked")
        self.assertEqual(connection_state(None, "trusted"), "trusted")
        self.assertEqual(connection_state({"static_exit_blocked": True}, "trusted"), "blocked")

    def test_route_count(self):
        self.assertEqual([node_count(n) for n in (1, 3, 5, 11, 12, 21)],
                         ["1 узел", "3 узла", "5 узлов", "11 узлов", "12 узлов", "21 узел"])


class AutostartTests(unittest.TestCase):
    def test_portable_launcher_keeps_its_own_path(self):
        from pathlib import Path
        from unittest.mock import patch
        from orbit_connect.autostart import application_command

        launcher = Path("/opt/Orbit Connect/orbit-connect")
        with patch("sys.argv", [str(launcher)]):
            self.assertEqual(application_command(), str(launcher.resolve()))

    def test_autostart_rejects_malformed_path_without_replacing_entry(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from orbit_connect.autostart import AutostartManager

        with TemporaryDirectory() as temporary:
            manager = AutostartManager(config_home=Path(temporary), command="/opt/Orbit%/orbit-connect")
            manager.set_enabled(True)
            original = manager.user_file.read_text()
            self.assertIn("Orbit%%", original)
            manager.command = "/opt/Orbit\n/launcher"
            with self.assertRaises(OSError):
                manager.set_enabled(False)
            self.assertEqual(manager.user_file.read_text(), original)
