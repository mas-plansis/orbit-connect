from __future__ import annotations

import fcntl
import os
import sys
import secrets
import time
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango

# GTK owns the GLib main context. The tray uses the timer in _pump_qt.
# Select the Qt dispatcher before importing Qt, including on Wayland.
os.environ.setdefault("QT_NO_GLIB", "1")

try:
    from PyQt6.QtCore import Qt
    from PyQt6.QtGui import QAction, QColor, QIcon, QPainter, QPalette, QPixmap
    from PyQt6.QtWidgets import QApplication, QMenu, QStyle, QSystemTrayIcon
except ImportError:
    Qt = QAction = QColor = QIcon = QPainter = QPalette = QPixmap = QApplication = QMenu = QStyle = QSystemTrayIcon = None

try:
    gi.require_version("AyatanaAppIndicator3", "0.1")
    from gi.repository import AyatanaAppIndicator3 as AppIndicator
except (ValueError, ImportError):
    try:
        gi.require_version("AppIndicator3", "0.1")
        from gi.repository import AppIndicator3 as AppIndicator
    except (ValueError, ImportError):
        AppIndicator = None

from . import __version__
from .autostart import AutostartManager, startup_arguments
from .core import (
    APP_ID,
    ConnectUpdate,
    DiscoveryRetrySchedule,
    OrbitAPI,
    OrbitError,
    OrbitNotFound,
    RouterConfirmation,
    Settings,
    TokenStore,
    TrafficPauseAlertTracker,
    default_gateway,
    network_fingerprint,
    normalize_pairing_key,
    route_steps,
)
from .updater import LinuxUpdater, detect_install_kind, is_trusted_update
from .egress import EgressControl, EgressError
from .ui_model import APPEARANCES, CONTROL_TITLES, connection_state, control_state, node_count
from .ui_settings import SettingsDialog


COLORS = {
    "unknown": "#94a3b8",
    "pending": "#f59e0b",
    "orbit": "#22c55e",
    "trusted": "#22c55e",
    "direct": "#ef4444",
    "blocked": "#ef4444",
}

COUNTRIES = {
    "DE": "Германия",
    "FI": "Финляндия",
    "FR": "Франция",
    "GB": "Великобритания",
    "NL": "Нидерланды",
    "RU": "Россия",
    "SE": "Швеция",
    "US": "США",
}


def resource_path(name: str) -> Path:
    local = Path(__file__).resolve().parent / "assets" / name
    if local.exists():
        return local
    return Path("/usr/share/orbit-connect") / name


def label(text: str = "", css_class: str | None = None, *, xalign: float = 0) -> Gtk.Label:
    widget = Gtk.Label(label=text, xalign=xalign)
    widget.set_line_wrap(True)
    widget.set_line_wrap_mode(Pango.WrapMode.WORD_CHAR)
    widget.set_selectable(False)
    if css_class:
        widget.get_style_context().add_class(css_class)
    return widget


class OrbitConnectApplication(Gtk.Application):
    def __init__(self, *, start_hidden: bool = False) -> None:
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.FLAGS_NONE)
        self.start_hidden = start_hidden
        self.settings = Settings()
        config = self.settings.load()
        self.base_url = str(config.get("base_url") or "http://orbit.home")
        self.store = TokenStore(self.settings)
        self.error_message = ""
        try:
            self.token = self.store.load()
        except OrbitError as error:
            self.token = None
            self.error_message = str(error)
        self.api = OrbitAPI(__version__, settings=self.settings)
        self.pending_router: RouterConfirmation | None = None
        self.install_kind = detect_install_kind()
        self.updater = LinuxUpdater(self.install_kind)
        self.status: dict[str, Any] | None = None
        self.device = ""
        self.pairing_key = ""
        self.discovery_retry = DiscoveryRetrySchedule()
        self.last_network = network_fingerprint()
        self.last_network_check = time.monotonic()
        self.last_rebind_attempt = 0.0
        self.busy = False
        self.pending_action = None
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="orbit-connect")
        self.window: Gtk.ApplicationWindow | None = None
        self.content: Gtk.Box | None = None
        self.indicator = None
        self.status_icon = None
        self.tray_menu: Gtk.Menu | None = None
        self.qt_app = None
        self.qt_tray = None
        self.qt_menu = None
        self.qt_pump_source = 0
        self.poll_source = 0
        self.traffic_pause_alert_tracker = TrafficPauseAlertTracker()
        self.traffic_pause_dialog: Gtk.MessageDialog | None = None
        self.autostart = AutostartManager()
        self.appearance = str(config.get("appearance", "system"))
        if self.appearance not in APPEARANCES:
            self.appearance = "system"
        self.dark_theme = self._is_dark()
        self.css_provider = None
        self.settings_dialog = None
        self.control = EgressControl()
        self.control_busy = False
        self.control_error = ""
        self.control_enabled = self.control.enabled
        self.control_snapshot = self.control.snapshot
        self.protection = control_state(self.control_enabled, self.control_snapshot)
        self.control_poll = 0
        self.control_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="orbit-control")
        self.network_epoch = 0
        self.updating = False
        self.launcher = str(Path(sys.argv[0]).resolve())
        self.unlink_action = None
        self.update_action = None
        try:
            self.autostart.ensure_default_enabled()
        except OSError:
            pass

    def do_startup(self) -> None:
        Gtk.Application.do_startup(self)
        self._install_css()
        self._create_indicator()
        self._update_indicator()
        self.control_poll = GLib.timeout_add_seconds(2, self._refresh_control)
        settings = Gtk.Settings.get_default()
        if settings:
            settings.connect("notify::gtk-theme-name", self._theme_changed)
            settings.connect("notify::gtk-application-prefer-dark-theme", self._theme_changed)

    def do_activate(self) -> None:
        self._ensure_window()
        if not self.start_hidden:
            self._present_window()
        self.start_hidden = False
        self._start_polling()
        self.refresh()

    def _ensure_window(self) -> None:
        if self.window is None:
            self.window = Gtk.ApplicationWindow(application=self)
            self.window.set_title("Orbit Connect")
            self.window.set_default_size(450, 580)
            self.window.set_size_request(360, 300)
            try:
                self.brand_icon = GdkPixbuf.Pixbuf.new_from_file_at_scale(
                    str(resource_path("orbit-window-icon.svg")), 64, 64, True
                )
            except GLib.Error:
                # The portable build can run without an SVG loader.
                self.brand_icon = None
                self.window.set_icon_name("network-workgroup")
            else:
                self.window.set_icon(self.brand_icon)
            self.window.connect("delete-event", self._hide_window)
            self.content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
            self.content.set_border_width(18)
            scroll = Gtk.ScrolledWindow()
            scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            scroll.add(self.content)
            self.window.add(scroll)
            self._render()

    def _present_window(self) -> None:
        self._ensure_window()
        self.window.show_all()
        self.window.present()

    def _start_polling(self) -> None:
        if not self.poll_source:
            self.poll_source = GLib.timeout_add_seconds(3, self._poll)

    def do_shutdown(self) -> None:
        if self.poll_source:
            GLib.source_remove(self.poll_source)
        if self.qt_pump_source:
            GLib.source_remove(self.qt_pump_source)
        if self.qt_tray is not None:
            self.qt_tray.hide()
        if self.traffic_pause_dialog is not None:
            self.traffic_pause_dialog.destroy()
            self.traffic_pause_dialog = None
        if self.control_poll:
            GLib.source_remove(self.control_poll)
        self.control_worker.shutdown(wait=False, cancel_futures=True)
        self.executor.shutdown(wait=False, cancel_futures=True)
        Gtk.Application.do_shutdown(self)

    def _is_dark(self) -> bool:
        if self.appearance == "system":
            return self._prefers_dark_theme()
        return self.appearance == "dark"

    def set_appearance(self, value: str) -> None:
        self.settings.save({**self.settings.load(), "appearance": value})
        self.appearance = value
        self._theme_changed()

    def _theme_changed(self, *_args: Any) -> None:
        self.dark_theme = self._is_dark()
        self._install_css()
        if self.qt_app is not None:
            self._apply_qt_theme()
        self._update_indicator()

    def _install_css(self) -> None:
        palette = (
            {
                "canvas": "#0e151f",
                "card": "#171f2b",
                "border": "#2b394b",
                "ink": "#eef4fb",
                "muted": "#9aa9bc",
                "input": "#1d2836",
                "button": "#202c3b",
                "separator": "#2b394b",
                "error_bg": "#341d25",
                "error": "#ff818c",
                "warning_bg": "#33291a",
                "warning": "#f5b75c",
            }
            if self.dark_theme
            else {
                "canvas": "#f5f8fc",
                "card": "#ffffff",
                "border": "#dce6f2",
                "ink": "#28364d",
                "muted": "#74839c",
                "input": "#ffffff",
                "button": "#f7f9fc",
                "separator": "#e2eaf3",
                "error_bg": "#fff0f1",
                "error": "#d93d4a",
                "warning_bg": "#fff8e6",
                "warning": "#95500d",
            }
        )
        css = f"""
        window, dialog, messagedialog {{ background: {palette['canvas']}; color: {palette['ink']}; }}
        * {{ font-family: Inter, Geist, system-ui, sans-serif; font-size: 14px; }}
        .card {{ background: {palette['card']}; border: 1px solid {palette['border']}; border-radius: 22px; padding: 16px; }}
        .title {{ font-size: 22px; font-weight: 700; color: {palette['ink']}; }}
        .heading {{ font-size: 15px; font-weight: 700; color: {palette['ink']}; }}
        .value {{ font-size: 17px; font-weight: 700; color: {palette['ink']}; }}
        .muted {{ color: {palette['muted']}; }}
        .caption {{ color: {palette['muted']}; font-size: 12px; }}
        .status-dot {{ font-size: 18px; }}
        .route-row {{ padding: 3px 0; }}
        .route-icon {{ padding: 7px; color: #16a69d; background: rgba(50,189,180,0.12); border-radius: 18px; }}
        .route-icon.static_exit {{ color: #9583df; background: rgba(149,131,223,0.12); }}
        .route-icon.blocked {{ color: {palette['error']}; background: {palette['error_bg']}; }}
        .route-icon.internet, .route-icon.direct {{ color: #27ac74; }}
        .accent {{ color: #16a69d; }}
        .card label {{ color: {palette['ink']}; }}
        .card .muted, .card .caption {{ color: {palette['muted']}; }}
        button {{ box-shadow: none; text-shadow: none; }}
        button:hover {{ border-color: #18817c; }}
        .card .blocked {{ color: {palette['error']}; }}
        .card .trusted {{ color: #189d78; }}
        button:checked {{ background: #18817c; border-color: #18817c; color: #ffffff; }}
        button:disabled {{ opacity: 0.6; }}
        viewport {{ background: {palette['canvas']}; }}
        .error {{ background: {palette['error_bg']}; color: {palette['error']}; border-radius: 16px; padding: 11px; }}
        .warning {{ background: {palette['warning_bg']}; color: {palette['warning']}; border-radius: 16px; padding: 11px; }}
        entry {{ min-height: 38px; border: 1px solid {palette['border']}; border-radius: 13px; padding: 0 12px; background: {palette['input']}; color: {palette['ink']}; caret-color: {palette['ink']}; }}
        button {{ min-height: 36px; border-radius: 13px; padding: 0 15px; border: 1px solid {palette['border']}; background: {palette['button']}; color: {palette['ink']}; }}
        button.primary {{ background: #32bdb4; border-color: #32bdb4; color: #ffffff; font-weight: 700; }}
        button.danger {{ color: #df3e4d; }}
        separator {{ background: {palette['separator']}; min-height: 1px; }}
        """.encode("utf-8")
        provider = Gtk.CssProvider()
        provider.load_from_data(css)
        if self.css_provider is not None:
            Gtk.StyleContext.remove_provider_for_screen(Gdk.Screen.get_default(), self.css_provider)
        self.css_provider = provider
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        )

    @staticmethod
    def _prefers_dark_theme() -> bool:
        forced = os.environ.get("ORBIT_CONNECT_THEME", "").strip().lower()
        if forced in {"dark", "light"}:
            return forced == "dark"
        settings = Gtk.Settings.get_default()
        if settings is None:
            return False
        try:
            if bool(settings.get_property("gtk-application-prefer-dark-theme")):
                return True
        except TypeError:
            pass
        try:
            return "dark" in str(settings.get_property("gtk-theme-name") or "").lower()
        except TypeError:
            return False

    def _create_indicator(self) -> None:
        if QApplication is not None and QSystemTrayIcon is not None:
            self._create_qt_indicator()
            return

        menu = Gtk.Menu()
        self._append_menu_item(menu, "Показать Orbit Connect", "computer-symbolic", self.show_window)
        self._append_menu_item(menu, "Открыть KeeneticOS", "network-router-symbolic", self.open_keenetic)
        self._append_menu_item(menu, "Открыть Orbit", "applications-internet-symbolic", self.open_orbit)
        menu.append(Gtk.SeparatorMenuItem())
        self._append_menu_item(menu, "Настройки", "preferences-system-symbolic", self.open_settings)
        self._append_menu_item(menu, "Перезапустить Orbit Connect", "view-refresh-symbolic", self.restart)
        self.update_action = self._append_menu_item(menu, "Проверить обновления", "software-update-available-symbolic", self.check_updates)
        self.unlink_action = self._append_menu_item(menu, "Разорвать связь", "edit-unlink-symbolic", self.confirm_unlink)
        menu.append(Gtk.SeparatorMenuItem())
        self._append_menu_item(menu, "Закрыть", "application-exit-symbolic", self.request_quit)
        menu.show_all()
        self.tray_menu = menu

        icon_theme_path = str(resource_path("orbit-connect-unknown-dark.svg").parent)
        Gtk.IconTheme.get_default().append_search_path(icon_theme_path)
        icon = str(resource_path("orbit-connect-unknown-dark.svg"))
        # AppIndicator is the supported tray implementation in current Linux
        # desktops. Gtk.StatusIcon may be constructed successfully while the
        # shell silently refuses to display it, leaving a headless process.
        if AppIndicator is not None:
            self.indicator = AppIndicator.Indicator.new(
                APP_ID, icon, AppIndicator.IndicatorCategory.APPLICATION_STATUS
            )
            self.indicator.set_icon_theme_path(icon_theme_path)
            self.indicator.set_status(AppIndicator.IndicatorStatus.ACTIVE)
            self.indicator.set_menu(menu)
            self.indicator.set_title("Orbit Connect")
            return

        try:
            self.status_icon = Gtk.StatusIcon.new_from_file(icon)
            self.status_icon.set_visible(True)
            self.status_icon.set_tooltip_text("Orbit Connect")
            self.status_icon.connect("activate", lambda *_: self.show_window())
            self.status_icon.connect(
                "popup-menu",
                lambda _icon, button, when: menu.popup(
                    None, None, None, None, button, when
                ),
            )
        except (AttributeError, RuntimeError, TypeError):
            self.status_icon = None

    def _apply_qt_theme(self) -> None:
        palette = QPalette(self.default_palette)
        background, ink, button = ("#171f2b", "#eef4fb", "#202c3b") if self.dark_theme else (
            "#ffffff", "#28364d", "#f7f9fc"
        )
        role = QPalette.ColorRole
        for key, value in (
            (role.Window, background), (role.WindowText, ink), (role.Base, background),
            (role.AlternateBase, button), (role.Text, ink), (role.Button, button),
            (role.ButtonText, ink), (role.Highlight, "#18817c"), (role.HighlightedText, "#ffffff"),
        ):
            palette.setColor(key, QColor(value))
        self.qt_menu.setPalette(palette)
        for action, asset in self.qt_assets:
            action.setIcon(self._themed_qt_icon(asset))

    def _create_qt_indicator(self) -> None:
        self.qt_app = QApplication.instance() or QApplication(["orbit-connect"])
        self.qt_app.setQuitOnLastWindowClosed(False)
        self.default_palette = self.qt_app.palette()
        self.qt_menu = QMenu()
        self.qt_assets = []
        self._apply_qt_theme()
        self._append_qt_menu_item(
            "Показать Orbit Connect", "computer", self.show_window,
            QStyle.StandardPixmap.SP_ComputerIcon,
        )
        self._append_qt_menu_item(
            "Открыть KeeneticOS", "network-server", self.open_keenetic,
            QStyle.StandardPixmap.SP_DriveNetIcon, resource_path("menu-keenetic.svg"),
        )
        self._append_qt_menu_item(
            "Открыть Orbit", "orbit-connect", self.open_orbit,
            QStyle.StandardPixmap.SP_ComputerIcon, resource_path("orbit-menu-icon.svg"),
        )
        self.qt_menu.addSeparator()
        self._append_qt_menu_item(
            "Настройки", "preferences-system", self.open_settings,
            QStyle.StandardPixmap.SP_FileDialogDetailedView,
        )
        self._append_qt_menu_item(
            "Перезапустить Orbit Connect", "view-refresh", self.restart,
            QStyle.StandardPixmap.SP_BrowserReload, resource_path("menu-restart.svg"),
        )
        self.update_action = self._append_qt_menu_item(
            "Проверить обновления", "system-software-update", self.check_updates,
            QStyle.StandardPixmap.SP_ArrowDown, resource_path("menu-update.svg"),
        )
        self.unlink_action = self._append_qt_menu_item(
            "Разорвать связь", "edit-unlink", self.confirm_unlink,
            QStyle.StandardPixmap.SP_DialogDiscardButton, resource_path("menu-unlink.svg"),
        )
        self.qt_menu.addSeparator()
        self._append_qt_menu_item(
            "Закрыть", "application-exit", self.request_quit,
            QStyle.StandardPixmap.SP_DialogCloseButton, resource_path("menu-close.svg"),
        )

        self.qt_tray = QSystemTrayIcon()
        self.qt_tray.setContextMenu(self.qt_menu)
        self.qt_tray.setToolTip("Orbit Connect")
        self.qt_tray.activated.connect(self._qt_indicator_activated)
        self._update_indicator()
        self.qt_tray.show()
        self.qt_pump_source = GLib.timeout_add(16, self._pump_qt)

    def _append_qt_menu_item(
        self,
        title: str,
        theme_icon: str,
        callback: Callable[[], None],
        fallback: Any,
        asset: Path | None = None,
    ) -> QAction:
        icon = self._themed_qt_icon(asset) if asset else QIcon.fromTheme(theme_icon)
        if icon.isNull():
            icon = self.qt_app.style().standardIcon(fallback)
        action = QAction(icon, title, self.qt_menu)
        action.triggered.connect(
            lambda _checked=False, handler=callback: GLib.idle_add(self._run_tray_action, handler)
        )
        self.qt_menu.addAction(action)
        if asset:
            self.qt_assets.append((action, asset))
        return action

    def _themed_qt_icon(self, asset: Path | None) -> QIcon:
        if asset is None:
            return QIcon()
        source = QPixmap(str(asset))
        if source.isNull():
            return QIcon()
        tinted = QPixmap(source.size())
        tinted.fill(Qt.GlobalColor.transparent)
        painter = QPainter(tinted)
        painter.drawPixmap(0, 0, source)
        painter.setCompositionMode(QPainter.CompositionMode.CompositionMode_SourceIn)
        painter.fillRect(
            tinted.rect(),
            self.qt_menu.palette().color(QPalette.ColorRole.Text),
        )
        painter.end()
        return QIcon(tinted)

    @staticmethod
    def _run_tray_action(callback: Callable[[], None]) -> bool:
        callback()
        return False

    def _qt_indicator_activated(self, reason: Any) -> None:
        if reason == QSystemTrayIcon.ActivationReason.Trigger:
            GLib.idle_add(self._run_tray_action, self.show_window)

    def _pump_qt(self) -> bool:
        if self.qt_app is not None:
            self.qt_app.processEvents()
        return True

    def _tray_icon_path(self, state: str) -> Path:
        palette = self.qt_menu.palette()
        dark_background = palette.color(QPalette.ColorRole.Window).lightness() < 128
        tone = "light" if dark_background else "dark"
        return resource_path(f"orbit-connect-{state}-{tone}.svg")

    def _append_menu_item(
        self, menu: Gtk.Menu, title: str, icon_name: str, callback: Callable[[], None]
    ) -> Gtk.ImageMenuItem:
        item = Gtk.ImageMenuItem(label=title)
        item.set_image(Gtk.Image.new_from_icon_name(icon_name, Gtk.IconSize.MENU))
        item.set_always_show_image(True)
        item.connect("activate", lambda *_: callback())
        menu.append(item)
        return item

    def _hide_window(self, *_args: Any) -> bool:
        if self.window:
            self.window.hide()
        return True

    def show_window(self) -> None:
        self._present_window()
        self._start_polling()
        self.refresh()

    def open_settings(self) -> None:
        self._ensure_window()
        if self.settings_dialog is None:
            self.settings_dialog = SettingsDialog(self)
            self.settings_dialog.connect("destroy", lambda *_: setattr(self, "settings_dialog", None))
        self.settings_dialog.show_all()
        self.settings_dialog.present()

    def _confirm(self, title: str, message: str, action: str, *, code: bool = False, cancel: str = "Отменить") -> bool:
        dialog = Gtk.MessageDialog(
            transient_for=self.settings_dialog or self.window,
            modal=True, message_type=Gtk.MessageType.WARNING,
            buttons=Gtk.ButtonsType.NONE, text=title,
        )
        dialog.add_button(cancel, Gtk.ResponseType.CANCEL)
        accept = dialog.add_button(action, Gtk.ResponseType.OK)
        if code:
            expected = str(1000 + secrets.randbelow(9000))
            message += f" Введите код {expected} для подтверждения."
            entry = Gtk.Entry()
            entry.set_max_length(len(expected))
            entry.set_input_purpose(Gtk.InputPurpose.DIGITS)
            entry.connect("changed", lambda field: accept.set_sensitive(field.get_text() == expected))
            accept.set_sensitive(False)
            dialog.get_message_area().add(entry)
        dialog.format_secondary_text(message)
        dialog.show_all()
        confirmed = dialog.run() == Gtk.ResponseType.OK and accept.get_sensitive()
        dialog.destroy()
        return confirmed

    def _refresh_control(self) -> bool:
        snapshot = self.control.snapshot
        enabled = self.control.enabled
        if snapshot != self.control_snapshot or enabled != self.control_enabled:
            self.control_snapshot = snapshot
            self.control_enabled = enabled
            self.protection = control_state(enabled, snapshot)
            self._render()
            self._update_indicator()
        return True

    def approve_network(self) -> None:
        if self.control_busy or self.updating:
            return
        snapshot = self.control_snapshot
        if snapshot.state == "trusted":
            self._run_control(self.control.close_network)
            return
        if snapshot.state != "pending" or self._connection_state() != "pending":
            return
        if self._confirm("Сеть соответствует требованиям",
                         f"Доверенный IP {snapshot.expected_ip}. Открыть доступ к этой сети?",
                         "Открыть", cancel="Закрыть"):
            self._run_control(lambda: self.control.approve(snapshot.challenge))

    def update_exceptions(self) -> None:
        if self.control_busy or self.updating or not self.control_enabled or not self.settings_dialog:
            return
        endpoint = self.settings_dialog.endpoint.get_text().strip()
        if endpoint == self.control_snapshot.endpoint:
            return
        if self._confirm("Изменить прямые исключения?",
                         "Доступ к сети закроется до повторного подтверждения. "
                         "Все приложения смогут обращаться напрямую по указанным адресам во всех сетях. "
                         f"Исключения после сохранения {endpoint or 'нет'}.",
                         "Сохранить", code=True):
            self._run_control(lambda: self.control.update_exceptions(endpoint), self._retry_panel)

    def _retry_panel(self) -> None:
        self.discovery_retry.reset()
        self.refresh()

    def toggle_control(self) -> None:
        if self.control_busy or self.updating:
            return
        self._refresh_control()
        if self.control_enabled:
            if self._confirm(
                "Отключить контроль выхода?",
                "Внешний трафик снова будет доступен без проверки конечного IP.",
                "Отключить", code=True,
            ):
                self._run_control(self.control.disable)
            return
        endpoint = self.settings_dialog.endpoint.get_text().strip() if self.settings_dialog else ""
        exceptions = endpoint or "нет"
        if not self._confirm(
            "Включить контроль выхода?",
            "Доступ закроется до подтверждения защищённого маршрута. "
            "Контроль сохранится после перезагрузки. Внешний IPv6 будет заблокирован. "
            f"Прямые исключения для всех приложений (на весь срок контроля) {exceptions}.",
            "Включить",
        ):
            return
        token, preferred, epoch = self.token, self.base_url, self.network_epoch

        def enable() -> None:
            if not token:
                raise OrbitError("Сначала свяжите устройство с Orbit")
            status = self.api.status(self.api.discover(preferred), token)
            if token != self.token or epoch != self.network_epoch:
                raise OrbitError("Сеть изменилась. Повторите проверку.")
            self.control.enable(status, endpoint)

        self._run_control(enable)

    def _run_control(self, operation: Callable[[], None], after: Callable[[], None] | None = None,
                     *, require_disabled: bool = False) -> None:
        self.control_busy = True
        self.control_error = ""
        if self.settings_dialog:
            self.settings_dialog.refresh()

        def completed(future: Any) -> bool:
            self.control_busy = False
            try:
                future.result()
            except (EgressError, OrbitError) as error:
                self.control_error = str(error)
            except Exception:
                self.control_error = "Не удалось изменить режим контроля выхода."
            self._refresh_control()
            if require_disabled and self.control_enabled and not self.control_error:
                self.control_error = "Отключение контроля выхода не подтверждено."
            self._render()
            if self.control_error:
                self.open_settings()
            elif after:
                after()
            return False

        self.control_worker.submit(operation).add_done_callback(
            lambda future: GLib.idle_add(completed, future)
        )

    def request_quit(self) -> None:
        if self.control_busy or self.updating:
            return
        if not self.control.enabled:
            self.quit()
            return
        if self._confirm(
            "Закрыть Orbit Connect?",
            "Контроль выхода будет отключён. Внешний трафик снова станет доступен без проверки IP.",
            "Закрыть", code=True,
        ):
            self._run_control(self.control.disable, self.quit, require_disabled=True)

    def _poll(self) -> bool:
        now = time.monotonic()
        network_check_interval = 3 if self.discovery_retry.can_attempt(now) else 15
        if now - self.last_network_check >= network_check_interval:
            self.last_network_check = now
            fingerprint = network_fingerprint()
            if fingerprint != self.last_network:
                self.pending_router = None
                self.last_network = fingerprint
                self.network_epoch += 1
                self.status = None
                self.discovery_retry.reset()
                self.error_message = ""
                if self.token:
                    self._render()
                    self._update_indicator()
        self.refresh()
        return True

    def refresh(self) -> None:
        if not self.token:
            self.status = None
            self._update_indicator()
            return
        if self.busy or self.updating or self.control_busy or not self.discovery_retry.can_attempt():
            return
        self._submit(self._load_status, self._apply_status, polling=True)

    def _load_status(self) -> tuple[str, dict[str, Any]]:
        base_url = self.api.discover(self.base_url)
        latest = self.api.status(base_url, self.token or "")
        if latest.get("mac_changed") and time.monotonic() - self.last_rebind_attempt >= 300:
            self.last_rebind_attempt = time.monotonic()
            latest = self.api.rebind(base_url, self.token or "")
        return base_url, latest

    def confirm_router(self, candidate: RouterConfirmation) -> None:
        if not self.token or self.pending_router is not candidate:
            return
        if not self._confirm("Это ваш роутер с Orbit?",
                             f"Connect отправит ключ привязки на {candidate.url}. "
                             "Подтверждайте только в своей сети. Это не откроет доступ в интернет.",
                             "Подтвердить"):
            return
        try:
            if self.api.fingerprint(candidate.url, self.token or "") != candidate.fingerprint:
                raise OrbitError("Роутер изменился. Повторите проверку.")
            self.api.remember(candidate.fingerprint)
        except (OSError, OrbitError) as error:
            self._handle_error(str(error))
            return
        self.pending_router = None
        self.discovery_retry.reset()
        self.refresh()

    def _apply_status(self, result: tuple[str, dict[str, Any]]) -> None:
        self.pending_router = None
        self.base_url, self.status = result
        self.device = str(self.status.get("device") or self.device)
        self.discovery_retry.reset()
        self.error_message = ""
        self._save_base_url()
        self._render()
        self._update_indicator()

    def _save_base_url(self) -> None:
        settings = self.settings.load()
        if settings.get("base_url") != self.base_url:
            try:
                self.settings.save({**settings, "base_url": self.base_url})
            except OSError:
                self.error_message = "Не удалось сохранить адрес Orbit"

    def pair(self, entry: Gtk.Entry) -> None:
        self.pairing_key = entry.get_text()
        key = normalize_pairing_key(self.pairing_key)
        if not key:
            self.error_message = "Введите ключ связи"
            self._render()
            return

        def work() -> tuple[str, str, str, dict[str, Any] | None]:
            base_url = self.api.discover(self.base_url)
            before = self.api.fingerprint(base_url, key)
            result = self.api.pair(base_url, key)
            if self.api.fingerprint(base_url, key) != before:
                raise OrbitError("Роутер изменился во время привязки.")
            router = self.api.fingerprint(base_url, result.token)
            try:
                self.store.save(result.token)
            except (OrbitError, OSError):
                try:
                    self.api.revoke(base_url, result.token, just_paired=router)
                except OrbitError:
                    pass
                raise OrbitError("Не удалось сохранить ключ. Проверьте системное хранилище секретов.")
            latest = None
            try:
                self.api.remember(router)
            except OSError:
                # The credential is already saved. Require explicit confirmation on retry.
                return base_url, result.token, result.device, None
            try:
                latest = self.api.status(base_url, result.token)
            except OrbitError:
                pass
            return base_url, result.token, result.device, latest

        self._submit(work, self._apply_pairing, pairing=True)

    def _apply_pairing(self, result: tuple[str, str, str, dict[str, Any] | None]) -> None:
        self.pending_router = None
        self.base_url, self.token, self.device, self.status = result
        self.pairing_key = ""
        self.discovery_retry.reset()
        self.error_message = ""
        self._save_base_url()
        self._render()
        self._update_indicator()

    def confirm_unlink(self) -> None:
        if not self.token or self.control_busy or self.updating:
            return
        protected = self.control.enabled
        message = "Приложение потеряет доступ к Orbit. Настройки на роутере сохранятся."
        if protected:
            message += " Доступ к сети закроется. Контроль выхода останется включён."
        if self._confirm("Разорвать связь с Orbit?", message, "Разорвать связь", code=protected):
            if protected:
                self._run_control(self.control.close_network, self._unlink)
            else:
                self._unlink()

    def _unlink(self) -> None:
        previous_token = self.token
        try:
            self.store.delete()
        except (OSError, OrbitError):
            self.error_message = "Не удалось удалить ключ из системного хранилища"
            self.show_window()
            self._render()
            return
        self.token = None
        self.status = None
        self.device = ""
        self.error_message = ""
        self.discovery_retry.reset()
        self._render()
        self._update_indicator()

        def revoke() -> None:
            try:
                base_url = self.api.discover(self.base_url)
                self.api.revoke(base_url, previous_token or "")
            except OrbitError:
                pass

        self.executor.submit(revoke)

    def retry_static_exit(self) -> None:
        if not self.token:
            return

        def work() -> dict[str, Any]:
            base_url = self.api.discover(self.base_url)
            return self.api.retry_static_exit(base_url, self.token or "")

        self._submit(work, self._apply_static_status)

    def disable_static_exit(self) -> None:
        if not self.token or self.updating or not self._confirm(
            "Отключить статический выход?",
            "Orbit вернётся к маршруту через основной выход. Прямые и региональные правила сохранятся.",
            "Отключить статический выход",
        ):
            return

        def work() -> dict[str, Any]:
            base_url = self.api.discover(self.base_url)
            return self.api.disable_static_exit(base_url, self.token or "")

        self._submit(work, self._apply_static_status)

    def _apply_static_status(self, status: dict[str, Any]) -> None:
        self.status = status
        self.error_message = ""
        self._render()
        self._update_indicator()

    def _submit(
        self,
        work: Callable[[], Any],
        apply: Callable[[Any], None],
        *,
        polling: bool = False,
        pairing: bool = False,
    ) -> None:
        epoch = self.network_epoch
        token = self.token
        if self.busy:
            if not polling and not pairing and self.pending_action is None:
                self.pending_action = (epoch, token, work, apply)
            return
        self.busy = True

        def completed(future: Any) -> bool:
            self.busy = False
            stale = epoch != self.network_epoch or token != self.token
            # A completed pairing already wrote a credential. Keep the link
            # but discard status measured on a network that is no longer active.
            if not stale or pairing:
                try:
                    result = future.result()
                except RouterConfirmation as error:
                    self.pending_router = error
                    self._handle_error(str(error), polling)
                except OrbitNotFound as error:
                    self.pending_router = None
                    self._handle_not_found(str(error))
                except Exception as error:
                    self._handle_error(str(error), polling)
                else:
                    if stale:
                        result = (*result[:3], None)
                    apply(result)
            pending, self.pending_action = self.pending_action, None
            if pending and pending[:2] == (self.network_epoch, self.token):
                self._submit(*pending[2:])
            elif stale:
                self.refresh()
            return False

        self.executor.submit(work).add_done_callback(
            lambda future: GLib.idle_add(completed, future)
        )

    def _handle_not_found(self, message: str) -> bool:
        self.status = None
        delay = self.discovery_retry.record_failure()
        if delay is None:
            self.error_message = message
        else:
            self.error_message = (
                "Orbit не найден в локальной сети. "
                f"Повторим поиск через {self._discovery_delay_label(delay)}."
            )
        self._render()
        self._update_indicator()
        return False

    def _handle_error(self, message: str, polling: bool = False) -> bool:
        if polling:
            self.status = None
        self.discovery_retry.reset()
        self.error_message = message or "Не удалось выполнить запрос"
        self._render()
        self._update_indicator()
        return False

    @staticmethod
    def _discovery_delay_label(delay: int) -> str:
        hours = delay // 3600
        if hours:
            return "1 час" if hours == 1 else f"{hours} ч"
        return f"{delay // 60} мин"

    def _connection_state(self) -> str:
        return connection_state(self.status if self.token else None, self.protection)

    def _update_indicator(self) -> None:
        state = self._connection_state()
        title = {
            "unknown": "Orbit Connect: состояние неизвестно",
            "orbit": "Orbit Connect: подключено через Orbit",
            "pending": "Orbit Connect: сеть соответствует требованиям. Доступ пока закрыт.",
            "trusted": "Orbit Connect: доверенный выход подтверждён",
            "direct": "Orbit Connect: прямой выход",
            "blocked": "Orbit Connect: трафик приостановлен",
        }[state]
        if self.unlink_action:
            if self.qt_tray is not None:
                self.unlink_action.setVisible(bool(self.token))
            else:
                self.unlink_action.set_visible(bool(self.token))
        if state == "trusted":
            state = "orbit"
        if self.qt_tray is not None:
            self.qt_tray.setIcon(QIcon(str(self._tray_icon_path(state))))
            self.qt_tray.setToolTip(title)
        tone = "light" if self.dark_theme else "dark"
        icon_path = str(resource_path(f"orbit-connect-{state}-{tone}.svg"))
        if self.indicator is not None:
            self.indicator.set_icon_full(icon_path, title)
        if self.status_icon is not None:
            self.status_icon.set_from_file(icon_path)
            self.status_icon.set_tooltip_text(title)
        status = self.status or {}
        self._sync_traffic_pause_alert(bool(status.get("traffic_blocked") or status.get("static_exit_blocked")))

    def _sync_traffic_pause_alert(self, is_blocked: bool) -> None:
        action = self.traffic_pause_alert_tracker.update(is_blocked=is_blocked)
        if action == "present":
            self._present_traffic_pause_alert()
        elif action == "dismiss":
            self._dismiss_traffic_pause_alert()

    def _present_traffic_pause_alert(self) -> None:
        parent = self.window if self.window is not None and self.window.get_visible() else None
        dialog = Gtk.MessageDialog(
            transient_for=parent,
            modal=True,
            message_type=Gtk.MessageType.ERROR,
            buttons=Gtk.ButtonsType.NONE,
            text="Трафик приостановлен",
        )
        dialog.get_content_area().set_border_width(12)
        dialog.get_action_area().set_border_width(12)
        dialog.add_button("Закрыть", Gtk.ResponseType.CLOSE)
        dialog.format_secondary_text(
            "Статический выход недоступен. Orbit остановил трафик, чтобы исключить "
            "прямой выход. Когда выход заработает, доступ вернётся сам. Окно можно закрыть."
        )
        dialog.set_title("Orbit Connect")
        dialog.set_position(Gtk.WindowPosition.CENTER_ALWAYS)
        dialog.connect("response", lambda current, _response: current.destroy())
        dialog.connect("destroy", self._traffic_pause_alert_destroyed)
        self.traffic_pause_dialog = dialog
        dialog.show_all()
        dialog.present()

    def _dismiss_traffic_pause_alert(self) -> None:
        if self.traffic_pause_dialog is None:
            return
        dialog = self.traffic_pause_dialog
        self.traffic_pause_dialog = None
        dialog.destroy()

    def _traffic_pause_alert_destroyed(self, dialog: Gtk.MessageDialog) -> None:
        if self.traffic_pause_dialog is not dialog:
            return
        self.traffic_pause_dialog = None
        self.traffic_pause_alert_tracker.did_dismiss()

    def _clear_content(self) -> None:
        if not self.content:
            return
        for child in self.content.get_children():
            self.content.remove(child)

    def _render(self) -> None:
        if self.settings_dialog:
            self.settings_dialog.refresh()
        if not self.content:
            return
        self._clear_content()
        self.content.pack_start(self._header_card(), False, False, 0)
        if self.token:
            self.content.pack_start(self._status_content(), False, False, 0)
        else:
            self.content.pack_start(self._pairing_card(), False, False, 0)
        if self.token and self.pending_router:
            candidate = self.pending_router
            button = Gtk.Button(label="Подтвердить роутер")
            button.connect("clicked", lambda *_: self.confirm_router(candidate))
            self.content.pack_start(button, False, False, 0)
        if self.error_message:
            error = label(self.error_message, "error")
            self.content.pack_start(error, False, False, 0)
        self.content.show_all()

    def _header_card(self) -> Gtk.Box:
        card = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        card.get_style_context().add_class("card")
        if self.brand_icon:
            logo = self.brand_icon.scale_simple(54, 54, GdkPixbuf.InterpType.BILINEAR)
            image = Gtk.Image.new_from_pixbuf(logo)
        else:
            image = Gtk.Image.new_from_icon_name("network-workgroup", Gtk.IconSize.DIALOG)
        image.set_size_request(54, 54)
        mark = Gtk.Overlay()
        mark.set_size_request(58, 58)
        mark.add(image)
        dot = label("●", "status-dot")
        dot.set_halign(Gtk.Align.END)
        dot.set_valign(Gtk.Align.END)
        status_color = Gdk.RGBA()
        status_color.parse(COLORS[self._connection_state()])
        dot.override_color(Gtk.StateFlags.NORMAL, status_color)
        mark.add_overlay(dot)
        card.pack_start(mark, False, False, 0)
        titles = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        title_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        title_row.pack_start(label("Orbit Connect", "title"), False, False, 0)
        title_row.pack_start(label(f"v{__version__}", "muted"), False, False, 0)
        titles.pack_start(title_row, False, False, 0)
        subtitle = self.device if self.token and self.device else ("Устройство связано" if self.token else "Устройство не связано")
        titles.pack_start(label(subtitle, "muted"), False, False, 0)
        card.pack_start(titles, True, True, 0)
        return card

    def _pairing_card(self) -> Gtk.Box:
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        card.get_style_context().add_class("card")
        card.pack_start(label("Связать с Orbit", "heading"), False, False, 0)
        card.pack_start(
            label("В разделе «Устройства» выберите компьютер, откройте «Связь с приложением» и нажмите «Создать ключ».", "muted"),
            False,
            False,
            0,
        )
        entry = Gtk.Entry()
        entry.set_placeholder_text("Ключ связи")
        entry.set_visibility(False)
        entry.set_input_purpose(Gtk.InputPurpose.PASSWORD)
        entry.set_text(self.pairing_key)
        entry.connect("changed", lambda field: setattr(self, "pairing_key", field.get_text()))
        entry.connect("activate", lambda *_: self.pair(entry))
        card.pack_start(entry, False, False, 0)
        button = Gtk.Button(label="Подключить")
        button.get_style_context().add_class("primary")
        button.connect("clicked", lambda *_: self.pair(entry))
        button.set_sensitive(bool(self.pairing_key.strip()))
        entry.connect("changed", lambda field: button.set_sensitive(bool(field.get_text().strip())))
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL)
        row.pack_start(button, False, False, 0)
        card.pack_start(row, False, False, 0)
        return card

    def _status_content(self) -> Gtk.Box:
        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        status = self.status or {}
        blocked = status.get("static_exit_blocked") or status.get("traffic_blocked")
        if blocked:
            warning = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
            warning.get_style_context().add_class("warning")
            warning.add(label("Трафик приостановлен", "heading"))
            warning.add(label(str(status.get("static_exit_error") or "Статический выход недоступен")))
            warning.add(label("Прямые и локальные правила Orbit продолжают работать. "
                              "Остальной трафик возобновится после восстановления выхода.", "muted"))
            actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
            retry = Gtk.Button(label="Проверить снова")
            retry.connect("clicked", lambda *_: self.retry_static_exit())
            panel = Gtk.Button(label="Открыть Orbit")
            panel.connect("clicked", lambda *_: self._open_discovered("/servers"))
            actions.add(retry)
            actions.add(panel)
            warning.add(actions)
            disable = Gtk.Button(label="Отключить статический выход")
            disable.get_style_context().add_class("danger")
            disable.connect("clicked", lambda *_: self.disable_static_exit())
            warning.add(disable)
            content.add(warning)
        if self.control_enabled:
            if self.protection == "trusted" or self._connection_state() == "pending":
                title = "Закрыть доступ" if self.protection == "trusted" else "Открыть доступ к этой сети?"
                approve = Gtk.Button(label=title)
                approve.connect("clicked", lambda *_: self.approve_network())
                content.add(approve)
            protection = Gtk.Button(label=CONTROL_TITLES[self.protection])
            protection.connect("clicked", lambda *_: self.open_settings())
            content.add(protection)
        summary = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        summary.get_style_context().add_class("card")
        code = str(status.get("country_code") or "").upper()
        for title, value in (
            ("Конечный адрес", str(status.get("final_ip") or "Не определён")),
            ("Регион", COUNTRIES.get(code, code or "Не определён")),
        ):
            row = Gtk.Box(spacing=8)
            row.pack_start(label(title, "muted"), False, False, 0)
            field = label(value, "value", xalign=1)
            field.set_selectable(True)
            row.pack_end(field, True, True, 0)
            summary.add(row)
        content.add(summary)
        content.add(self.route_card())
        if status.get("mac_changed"):
            content.add(label("Wi-Fi-адрес изменился. Orbit переносит настройки устройства.", "warning"))
        return content

    def route_card(self) -> Gtk.Box:
        route = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        route.get_style_context().add_class("card")
        steps = route_steps(self.status)
        caption = Gtk.Box(spacing=8)
        caption.pack_start(label("Маршрут", "heading"), True, True, 0)
        if steps:
            summary = "Остановлен" if self._connection_state() == "blocked" else node_count(len(steps))
            caption.pack_end(label(summary, "caption"), False, False, 0)
        route.pack_start(caption, False, False, 4)
        if not steps:
            route.pack_start(label("Маршрут пока не определён", "muted"), False, False, 4)
        for index, step in enumerate(steps):
            if index:
                arrow = Gtk.Image.new_from_icon_name("go-down-symbolic", Gtk.IconSize.MENU)
                arrow.set_halign(Gtk.Align.START)
                arrow.set_margin_start(9)
                arrow.get_style_context().add_class("accent")
                route.add(arrow)
            route.add(self._route_row(step))
        return route

    def _route_row(self, step: dict[str, str]) -> Gtk.Box:
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=9)
        row.get_style_context().add_class("route-row")
        role = step.get("role") or "route"
        icon_name = {
            "device": "computer-symbolic",
            "primary": "network-server-symbolic",
            "static_exit": "go-up-symbolic",
            "direct": "go-next-symbolic",
            "blocked": "action-unavailable-symbolic",
            "internet": "network-workgroup-symbolic",
        }.get(role, "network-transmit-receive-symbolic")
        icon = Gtk.Image.new_from_icon_name(icon_name, Gtk.IconSize.BUTTON)
        icon.get_style_context().add_class("route-icon")
        if role in {"static_exit", "direct", "internet", "blocked"}:
            icon.get_style_context().add_class(role)
        icon.set_valign(Gtk.Align.CENTER)
        row.pack_start(icon, False, False, 0)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1)
        title = step.get("label") or step.get("server") or "Маршрут"
        details = " · ".join(value for value in [step.get("protocol"), step.get("server"), step.get("country_code"), step.get("ip")] if value)
        for value, style in ((title, "heading"), (details, "caption")):
            if value:
                field = label(value, style)
                field.set_line_wrap(False)
                field.set_ellipsize(Pango.EllipsizeMode.END)
                field.set_tooltip_text(value)
                text.pack_start(field, False, False, 0)
        row.pack_start(text, True, True, 0)
        if role == "static_exit":
            state = self._connection_state()
            if state == "blocked":
                row.pack_end(label("Остановлен", "blocked"), False, False, 0)
            elif state in ("orbit", "trusted") and (self.status or {}).get("using_orbit") is True:
                row.pack_end(label("Активен", "trusted"), False, False, 0)
        return row

    def open_orbit(self) -> None:
        self._open_discovered("")

    def open_keenetic(self) -> None:
        gateway = default_gateway()
        if not gateway:
            self.error_message = "Не удалось определить локальный шлюз"
            self._render()
            return
        webbrowser.open(f"http://{gateway}")

    def _open_discovered(self, path: str) -> None:
        def work() -> str:
            return self.api.discover(self.base_url)

        def apply(base_url: str) -> None:
            self.base_url = base_url
            webbrowser.open(base_url.rstrip("/") + path)

        self._submit(work, apply)

    def restart(self) -> None:
        if self.updating or self.control_busy:
            return
        try:
            os.execv(sys.executable, [sys.executable, self.launcher, *sys.argv[1:]])
        except OSError:
            self.error_message = "Не удалось перезапустить Orbit Connect. Запустите приложение вручную."
            self._render()
            self._present_window()

    def _set_updating(self, active: bool) -> None:
        self.updating = active
        if self.settings_dialog:
            self.settings_dialog.refresh()
        if self.update_action:
            if self.qt_tray is not None:
                self.update_action.setEnabled(not active)
            else:
                self.update_action.set_sensitive(not active)

    def check_updates(self) -> None:
        if self.updating or self.control_busy:
            return
        self._set_updating(True)

        def completed(future: Any) -> bool:
            update = None
            try:
                candidate = future.result()
                if candidate and not is_trusted_update(candidate):
                    raise OrbitError("Источник обновления не прошёл проверку")
                update = candidate
                message = f"Доступна версия {update.version}" if update else "Установлена актуальная версия"
                kind = Gtk.MessageType.INFO
            except Exception as error:
                message = str(error) if isinstance(error, OrbitError) else "Не удалось проверить обновления"
                kind = Gtk.MessageType.WARNING
            dialog = Gtk.MessageDialog(
                transient_for=self.window, modal=True, message_type=kind,
                buttons=Gtk.ButtonsType.CANCEL if update else Gtk.ButtonsType.OK, text=message,
            )
            if update:
                dialog.add_button("Обновить", Gtk.ResponseType.APPLY)
            response = dialog.run()
            dialog.destroy()
            if response == Gtk.ResponseType.APPLY and update:
                self._install_update(update)
            else:
                self._set_updating(False)
            return False

        self.executor.submit(self.api.latest_update, self.install_kind).add_done_callback(
            lambda future: GLib.idle_add(completed, future)
        )

    def _install_update(self, update: ConnectUpdate) -> None:
        progress = Gtk.MessageDialog(
            transient_for=self.window,
            modal=True,
            message_type=Gtk.MessageType.INFO,
            buttons=Gtk.ButtonsType.NONE,
            text=f"Устанавливаем Orbit Connect v{update.version}",
        )
        progress.format_secondary_text("Загружаем и проверяем пакет обновления…")
        spinner = Gtk.Spinner()
        spinner.start()
        progress.get_message_area().pack_start(spinner, False, False, 6)
        progress.connect("delete-event", lambda *_: True)
        progress.show_all()

        def work() -> None:
            package = self.updater.download_and_verify(update)
            GLib.idle_add(
                progress.format_secondary_text,
                "Пакет проверен. Устанавливаем обновление…" if update.package_kind == "portable"
                else "Пакет проверен. Подтвердите установку в системном окне.",
            )
            self.updater.install(package)

        def completed(future: Any) -> None:
            try:
                future.result()
            except Exception as error:
                GLib.idle_add(self._finish_update_with_error, progress, update, str(error))
            else:
                GLib.idle_add(self._finish_update_successfully, progress)

        self.executor.submit(work).add_done_callback(completed)

    def _finish_update_successfully(self, progress: Gtk.MessageDialog) -> bool:
        progress.destroy()
        self._set_updating(False)
        self.restart()
        return False

    def _finish_update_with_error(
        self,
        progress: Gtk.MessageDialog,
        update: ConnectUpdate,
        message: str,
    ) -> bool:
        progress.destroy()
        self._set_updating(False)
        dialog = Gtk.MessageDialog(
            transient_for=self.window,
            modal=True,
            message_type=Gtk.MessageType.WARNING,
            buttons=Gtk.ButtonsType.CLOSE,
            text="Не удалось установить обновление",
        )
        dialog.format_secondary_text(message or "Текущая версия Orbit Connect не изменена.")
        if is_trusted_update(update):
            dialog.add_button("Скачать вручную", Gtk.ResponseType.APPLY)
        if dialog.run() == Gtk.ResponseType.APPLY and is_trusted_update(update):
            webbrowser.open(update.download_url)
        dialog.destroy()
        return False


def acquire_lock() -> Any:
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp"))
    lock_path = runtime / f"orbit-connect-{os.getuid()}.lock"
    descriptor = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    handle = os.fdopen(descriptor, "r+")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        return None
    return handle


def main() -> int:
    lock = acquire_lock()
    arguments, start_hidden = startup_arguments(sys.argv)
    if lock is None:
        if not start_hidden:
            # Delegate a manual launch to the existing tray instance, including
            # desktops that offer no system tray.
            remote = Gio.Application(application_id=APP_ID)
            if remote.register(None) and remote.get_is_remote():
                remote.activate()
        return 0
    application = OrbitConnectApplication(start_hidden=start_hidden)
    application._instance_lock = lock
    return application.run(arguments)


if __name__ == "__main__":
    raise SystemExit(main())
