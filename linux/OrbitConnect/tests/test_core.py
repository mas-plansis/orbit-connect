import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from orbit_connect import __version__
from orbit_connect.autostart import AutostartManager, startup_arguments
from orbit_connect.core import (
    DISCOVERY_RETRY_DELAYS,
    DiscoveryRetrySchedule,
    OrbitAPI,
    OrbitError,
    RouterConfirmation,
    gateway_hardware,
    TrafficPauseAlertTracker,
    default_interface,
    discovery_candidates,
    normalize_pairing_key,
    route_steps,
    version_key,
)


class CoreTests(unittest.TestCase):
    def test_runtime_version_matches_package_version(self):
        version_file = Path(__file__).resolve().parents[1] / "VERSION"

        self.assertEqual(__version__, version_file.read_text(encoding="utf-8").strip())

    def test_traffic_pause_alert_is_shown_once_per_blocked_episode(self):
        tracker = TrafficPauseAlertTracker()

        self.assertEqual(tracker.update(is_blocked=True), "present")
        tracker.did_dismiss()
        self.assertEqual(tracker.update(is_blocked=True), "none")
        self.assertEqual(tracker.update(is_blocked=False), "none")
        self.assertEqual(tracker.update(is_blocked=True), "present")

    def test_traffic_pause_alert_is_dismissed_after_recovery(self):
        tracker = TrafficPauseAlertTracker()

        self.assertEqual(tracker.update(is_blocked=True), "present")
        self.assertEqual(tracker.update(is_blocked=False), "dismiss")
        self.assertFalse(tracker.episode_acknowledged)
        self.assertFalse(tracker.is_presented)

    def test_normalizes_pairing_key(self):
        self.assertEqual(normalize_pairing_key(" ab-cd 12_34 "), "ABCD1234")

    def test_discovery_deduplicates_saved_gateway_address(self):
        with patch("orbit_connect.core.default_gateway", return_value="192.168.50.1"):
            values = discovery_candidates("http://192.168.50.1:3000/")
        self.assertEqual(values, ["http://192.168.50.1:3000"])

    def test_discovery_uses_only_the_active_gateway(self):
        with patch("orbit_connect.core.default_gateway", return_value="192.168.50.1"):
            values = discovery_candidates("http://192.168.1.1:3000")
        self.assertEqual(values, ["http://192.168.50.1:3000"])

    def test_dynamic_router_identity_and_custom_port(self):
        with patch("orbit_connect.core.default_gateway") as gateway, \
                patch("orbit_connect.core.gateway_hardware") as hardware, \
                patch("urllib.request.OpenerDirector.open") as send, \
                TemporaryDirectory() as directory, patch.dict("os.environ", XDG_CONFIG_HOME=directory):
            api = OrbitAPI("test")
            gateway.return_value = "10.1.4.254"
            hardware.return_value = "first"
            old = "http://10.1.4.254:8008"
            with self.assertRaises(RouterConfirmation):
                api.status(old, "synthetic")
            first = api.fingerprint(old, "synthetic")
            api.remember(first)
            gateway.return_value = "172.20.2.9"
            moved = "http://172.20.2.9:8008"
            self.assertEqual(discovery_candidates(old), [moved, "http://172.20.2.9:3000"])
            self.assertEqual(api.fingerprint(moved, "synthetic"), first)
            with self.assertRaises(OrbitError):
                api.status(old, "synthetic")
            with self.assertRaises(RouterConfirmation):
                api.status(moved, "another")
            hardware.return_value = "replacement"
            with self.assertRaises(RouterConfirmation):
                api.status(moved, "synthetic")
            hardware.return_value = None
            with self.assertRaises(OrbitError):
                api.status(moved, "synthetic")
            gateway.return_value = "8.8.8.8"
            self.assertEqual(discovery_candidates(old), [])
            send.assert_not_called()

    def test_hardware_address_requires_a_unique_neighbor(self):
        with patch("orbit_connect.core._run") as read:
            row = "10.0.4.7 dev eth0 lladdr 02:00:00:00:00:11 REACHABLE"
            read.return_value = row
            self.assertEqual(gateway_hardware("10.0.4.7"), "020000000011")
            for value in (row + "\n" + row, "10.0.4.7 dev eth0 INCOMPLETE", ""):
                read.return_value = value
                self.assertIsNone(gateway_hardware("10.0.4.7"))

    def test_discovery_has_no_fixed_fallback_without_gateway(self):
        with patch("orbit_connect.core.default_gateway", return_value=None):
            self.assertEqual(discovery_candidates("http://orbit.home"), [])

    def test_discovery_requires_orbit_health_payload(self):
        api = OrbitAPI("0.1.0")
        with (
            patch(
                "orbit_connect.core.discovery_candidates",
                return_value=["http://gateway", "http://gateway:3000"],
            ),
            patch.object(
                api,
                "_request",
                side_effect=[{"status": "ok"}, {"orbit_version": "0.1.0"}],
            ),
        ):
            self.assertEqual(api.discover(None), "http://gateway:3000")

    def test_discovery_retry_schedule_uses_three_attempts_and_capped_backoff(self):
        schedule = DiscoveryRetrySchedule()
        now = 1_000.0
        for expected_delay in DISCOVERY_RETRY_DELAYS:
            self.assertIsNone(schedule.record_failure(now))
            self.assertIsNone(schedule.record_failure(now))
            self.assertEqual(schedule.record_failure(now), expected_delay)
            self.assertFalse(schedule.can_attempt(now))
            now += expected_delay
            self.assertTrue(schedule.can_attempt(now))

        self.assertIsNone(schedule.record_failure(now))
        self.assertIsNone(schedule.record_failure(now))
        self.assertEqual(schedule.record_failure(now), 24 * 60 * 60)

    def test_discovery_retry_schedule_resets_for_new_session_or_network(self):
        schedule = DiscoveryRetrySchedule()
        schedule.record_failure(1_000)
        schedule.record_failure(1_000)
        schedule.record_failure(1_000)

        schedule.reset()

        self.assertTrue(schedule.can_attempt(1_000))
        self.assertIsNone(schedule.retry_after)
        self.assertEqual(schedule.attempts_in_round, 0)
        self.assertEqual(schedule.delay_index, 0)

    def test_default_interface_comes_from_active_route(self):
        with patch(
            "orbit_connect.core._run",
            return_value="default via 192.168.1.1 dev enp9s0 proto dhcp",
        ):
            self.assertEqual(default_interface(), "enp9s0")

    def test_client_request_identifies_active_adapter(self):
        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return False

            def read(self):
                return b'{"device":"Notebook"}'

        with (
            patch("orbit_connect.core.default_interface", return_value="enp9s0"),
            patch("urllib.request.OpenerDirector.open", return_value=Response()) as urlopen,
        ):
            with TemporaryDirectory() as directory, patch.dict("os.environ", XDG_CONFIG_HOME=directory), \
                    patch("orbit_connect.core.default_gateway", return_value="10.0.0.7"), \
                    patch("orbit_connect.core.gateway_hardware", return_value="example"):
                api = OrbitAPI("0.1.0")
                url = "http://10.0.0.7:3000"
                api.remember(api.fingerprint(url, "token"))
                api.status(url, "token")

        request = urlopen.call_args.args[0]
        self.assertEqual(request.get_header("X-orbit-adapter-id"), "linux:enp9s0")
        self.assertEqual(request.get_header("X-orbit-adapter-name"), "enp9s0")

    def test_route_steps_uses_structured_payload(self):
        result = route_steps({"route_steps": [{"role": "primary", "label": "Основной выход", "protocol": "VLESS"}]})
        self.assertEqual(result[0]["role"], "primary")
        self.assertEqual(result[0]["protocol"], "VLESS")

    def test_version_comparison_key(self):
        self.assertGreater(version_key("1.10.0"), version_key("1.2.9"))

    def test_autostart_is_enabled_by_default_from_system_entry(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            system = root / "etc" / "xdg"
            entry = system / "autostart" / "io.orbit.Connect.desktop"
            entry.parent.mkdir(parents=True)
            entry.write_text("[Desktop Entry]\nX-GNOME-Autostart-enabled=true\n", encoding="utf-8")
            manager = AutostartManager(
                config_home=root / "config",
                system_directories=(system,),
                command="/usr/bin/orbit-connect",
            )

            self.assertTrue(manager.is_enabled())

    def test_disabling_autostart_overrides_system_entry(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            system = root / "etc" / "xdg"
            entry = system / "autostart" / "io.orbit.Connect.desktop"
            entry.parent.mkdir(parents=True)
            entry.write_text("[Desktop Entry]\nX-GNOME-Autostart-enabled=true\n", encoding="utf-8")
            manager = AutostartManager(
                config_home=root / "config",
                system_directories=(system,),
                command="/usr/bin/orbit-connect",
            )

            manager.set_enabled(False)

            self.assertFalse(manager.is_enabled())
            content = manager.user_file.read_text(encoding="utf-8")
            self.assertIn("Hidden=true", content)
            self.assertIn("Exec=\"/usr/bin/orbit-connect\" --background", content)

    def test_enabling_autostart_uses_background_mode(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            manager = AutostartManager(
                config_home=root / "config",
                system_directories=(root / "empty",),
                command="/opt/Orbit Connect/orbit-connect",
            )

            manager.ensure_default_enabled()

            self.assertTrue(manager.is_enabled())
            content = manager.user_file.read_text(encoding="utf-8")
            self.assertIn('Exec="/opt/Orbit Connect/orbit-connect" --background', content)
            self.assertIn("Hidden=false", content)

    def test_background_argument_is_consumed_before_gtk_startup(self):
        arguments, start_hidden = startup_arguments(
            ["orbit-connect", "--background", "--name", "Orbit Connect"]
        )

        self.assertTrue(start_hidden)
        self.assertEqual(arguments, ["orbit-connect", "--name", "Orbit Connect"])

    def test_packaged_autostart_and_manual_launch_use_different_modes(self):
        root = Path(__file__).resolve().parents[1] / "packaging"
        manual = (root / "io.orbit.Connect.desktop").read_text(encoding="utf-8")
        automatic = (root / "io.orbit.Connect-autostart.desktop").read_text(encoding="utf-8")

        self.assertIn("Exec=orbit-connect\n", manual)
        self.assertNotIn("--background", manual)
        self.assertIn("Exec=orbit-connect --background\n", automatic)
        self.assertIn("X-GNOME-Autostart-enabled=true", automatic)


if __name__ == "__main__":
    unittest.main()
