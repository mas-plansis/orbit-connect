"""Run under Xvfb after package installation. All network and user data are synthetic."""
from __future__ import annotations

import os
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

from orbit_connect import app
from orbit_connect.egress import Snapshot


def settle() -> None:
    deadline = time.monotonic() + 0.18
    while time.monotonic() < deadline:
        while app.Gtk.events_pending():
            app.Gtk.main_iteration_do(False)
        time.sleep(0.01)


def main() -> None:
    output = Path(os.environ["ORBIT_SCREENSHOT_DIR"])
    output.mkdir(parents=True, exist_ok=True)
    errors = []
    def report_error(*error):
        sys.__excepthook__(*error)
        errors.append(error)

    with patch.object(sys, "excepthook", report_error), tempfile.TemporaryDirectory() as temporary, patch.dict(
        os.environ, {"XDG_CONFIG_HOME": temporary, "XDG_CONFIG_DIRS": temporary}
    ), patch.object(app.TokenStore, "load", return_value=None), patch.object(
        app, "network_fingerprint", return_value="example"
    ), patch.object(app, "OrbitAPI") as api, patch.object(app, "EgressControl") as controller:
        controller.return_value.enabled = False
        controller.return_value.snapshot = Snapshot("off", "Контроль выключен", True)
        ui = app.OrbitConnectApplication(start_hidden=True)
        assert ui.register(None) and not ui.get_is_remote()
        ui.activate()
        assert ui.poll_source and ui.content and ui.content.get_children(), "Activation failed"
        assert not ui.window.get_visible()
        app.GLib.source_remove(ui.poll_source)
        ui.poll_source = 0
        ui._present_window()
        for theme in ("light", "dark"):
            def capture(widget, name):
                settle()
                assert widget.get_visible(), name
                width, height = widget.get_size()
                image = app.Gdk.pixbuf_get_from_window(widget.get_window(), 0, 0, width, height)
                assert image is not None and len(set(image.get_pixels())) > 12, f"Empty screenshot: {name}"
                image.savev(str(output / f"{theme}-{name}.png"), "png", [], [])

            ui.token = None
            ui.status = None
            ui.device = ""
            controller.return_value.enabled = False
            controller.return_value.snapshot = Snapshot("off", "Контроль выключен", True)
            ui._refresh_control()
            ui.set_appearance(theme)
            ui._render()
            capture(ui.window, "pair")
            if ui.qt_menu is not None:
                ui.qt_menu.show()
                settle()
                assert ui.qt_tray.isVisible() and not ui.qt_tray.icon().isNull()
                assert ui.qt_menu.grab().save(str(output / f"{theme}-menu.png"))
                ui.qt_menu.hide()
            else:
                assert ui.tray_menu is not None
            ui.token = "example"
            ui.device = "Linux"
            ui._apply_status(("http://example.test", {
                "final_ip": "192.0.2.1", "country_code": "DE", "using_orbit": True,
                "route_steps": [
                    {"role": "device", "label": "Linux"},
                    {"role": "primary", "label": "Основной выход", "server": "router.example.test"},
                    {"role": "static_exit", "label": "Статический выход", "ip": "192.0.2.1"},
                    {"role": "internet", "label": "Интернет"},
                ],
            }))
            assert ui._connection_state() == "orbit"
            assert ui.settings.load()["appearance"] == theme
            capture(ui.window, "route")
            ui.open_settings()
            settings = ui.settings_dialog
            capture(settings, "control")
            controller.return_value.enabled = True
            controller.return_value.snapshot = Snapshot(
                "blocked", "Внешний IP не подтверждён.", True, "192.0.2.1", "192.0.2.2"
            )
            ui._refresh_control()
            assert ui._connection_state() == "blocked"
            capture(settings, "blocked")
            stack = next(child for child in settings.get_content_area().get_children()
                         if isinstance(child, app.Gtk.Stack))
            stack.set_visible_child_name("application")
            capture(settings, "appearance")
            settings.destroy()
            ui._apply_static_status({**ui.status, "traffic_blocked": True})
            capture(ui.traffic_pause_dialog, "warning")
            ui._apply_static_status({**ui.status, "traffic_blocked": False})
            assert ui.traffic_pause_dialog is None

            def cancel():
                dialog = next(window for window in app.Gtk.Window.list_toplevels()
                              if isinstance(window, app.Gtk.MessageDialog) and window.get_visible())
                dialog.response(app.Gtk.ResponseType.CANCEL)
                return False

            app.GLib.timeout_add(50, cancel)
            ui.request_quit()
            controller.return_value.disable.assert_not_called()
        assert not api.return_value.method_calls
        ui.window.destroy()
        ui.quit()
        if errors:
            raise errors[0][1].with_traceback(errors[0][2])


if __name__ == "__main__":
    main()
