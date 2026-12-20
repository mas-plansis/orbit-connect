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

        def exercise():
            try:
                check_windows(ui, controller, api, output)
            finally:
                ui.quit()
            return False

        app.GLib.idle_add(exercise)
        result = ui.run(["orbit-connect"])
        assert result == 0
        if errors:
            raise errors[0][1].with_traceback(errors[0][2])


def check_windows(ui, controller, api, output):
    assert not ui.get_is_remote()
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

        def check_sizes(widget, name, sizes):
            original = widget.get_size()
            for width, height in sizes:
                widget.resize(width, height)
                capture(widget, f"{name}-{width}x{height}")
                actual = tuple(widget.get_size())
                assert actual == (width, height), (name, width, height, actual)
            widget.resize(*original)
            settle()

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
                {"role": "primary", "label": "Основной выход", "server": "long-server-" * 8 + "example.test"},
                {"role": "static_exit", "label": "Статический выход", "ip": "192.0.2.1"},
                {"role": "internet", "label": "Интернет"},
            ],
        }))
        assert ui._connection_state() == "orbit"
        assert ui.settings.load()["appearance"] == theme
        capture(ui.window, "route")
        check_sizes(ui.window, "route", ((360, 300), (760, 360), (390, 820)))
        ui.open_settings()
        settings = ui.settings_dialog
        capture(settings, "control")
        controller.return_value.enabled = True
        controller.return_value.snapshot = Snapshot(
            "blocked", "Внешний IP не подтверждён.", True, "192.0.2.1", "192.0.2.2"
        )
        ui._refresh_control()
        assert ui._connection_state() == "blocked"
        assert settings.save_exceptions.get_visible() and settings.endpoint.get_sensitive()
        endpoints = "tcp:192.168.1.1:3000,udp:192.0.2.2:443"
        with patch("orbit_connect.core.default_gateway", return_value="172.24.20.7"):
            settings.add_panel.clicked()
            settings.add_panel.clicked()
            assert settings.endpoint.get_text() == "tcp:172.24.20.7:3000"
        settings.endpoint.set_text(endpoints)
        settings.refresh()
        assert settings.endpoint.get_text() == endpoints
        controller.return_value.update_exceptions.reset_mock()
        with patch.object(ui, "_confirm", return_value=False):
            settings.save_exceptions.clicked()
            controller.return_value.update_exceptions.assert_not_called()
        with patch.object(ui, "_confirm", return_value=True) as confirm, patch.object(
                ui, "_run_control", side_effect=lambda op, after: op()):
            settings.save_exceptions.clicked()
            assert confirm.call_args.kwargs["code"]
            controller.return_value.update_exceptions.assert_called_once_with(endpoints)
        capture(settings, "blocked")
        check_sizes(settings, "blocked", ((480, 420), (840, 420), (480, 860)))
        controller.return_value.snapshot = Snapshot(
            "pending", "Сеть соответствует требованиям.", True, "192.0.2.1", "192.0.2.1", "test"
        )
        ui._refresh_control()
        assert ui._connection_state() == "pending" and settings.approve.get_visible()
        capture(settings, "pending")
        with patch.object(ui, "status", {**ui.status, "traffic_blocked": True}), patch.object(ui, "_confirm") as confirm:
            settings.refresh()
            assert not settings.approve.get_visible()
            ui.approve_network()
            confirm.assert_not_called()
        settings.refresh()
        controller.return_value.approve.reset_mock()
        with patch.object(ui, "_confirm", return_value=False):
            settings.approve.clicked()
            controller.return_value.approve.assert_not_called()
        with patch.object(ui, "_confirm", return_value=True), patch.object(ui, "_run_control",
                side_effect=lambda op: op()):
            settings.approve.clicked()
            controller.return_value.approve.assert_called_with("test")
        stack = next(child for child in settings.get_content_area().get_children()
                     if isinstance(child, app.Gtk.Stack))
        stack.set_visible_child_name("application")
        capture(settings, "appearance")
        check_sizes(settings, "appearance", ((480, 420), (840, 420), (480, 860)))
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

        def enter_code(value):
            dialog = next(window for window in app.Gtk.Window.list_toplevels()
                          if isinstance(window, app.Gtk.MessageDialog) and window.get_visible())
            entry = next(child for child in dialog.get_message_area().get_children()
                         if isinstance(child, app.Gtk.Entry))
            entry.set_text(value)
            dialog.response(app.Gtk.ResponseType.OK)
            return False

        with patch.object(app.secrets, "randbelow", return_value=2345):
            for code, allowed in (("3344", False), ("3345", True)):
                app.GLib.timeout_add(50, enter_code, code)
                assert ui._confirm("Тест", "Контроль", "Выключить", code=True) == allowed
        with patch.object(ui, "_confirm", return_value=True) as confirm, patch.object(ui, "_run_control") as run:
            ui.confirm_unlink()
            assert confirm.call_args.kwargs["code"]
            run.assert_called_once_with(controller.return_value.close_network, ui._unlink)
            ui.request_quit()
            assert confirm.call_args.kwargs["code"]
            run.assert_called_with(controller.return_value.disable, ui.quit, require_disabled=True)
        controller.return_value.disable.assert_not_called()
    assert not api.return_value.method_calls
    ui.window.destroy()


if __name__ == "__main__":
    main()
