"""Native GTK settings for the Linux tray client."""
from __future__ import annotations

from typing import Any

from gi.repository import Gtk

from .egress import EgressError, trusted_address
from .ui_model import APPEARANCES, CONTROL_TITLES


def card() -> Gtk.Box:
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
    box.get_style_context().add_class("card")
    return box


def text(value: str, style: str) -> Gtk.Label:
    item = Gtk.Label(label=value, xalign=0)
    item.set_line_wrap(True)
    item.set_max_width_chars(48)
    item.get_style_context().add_class(style)
    return item


class SettingsDialog(Gtk.Dialog):
    def __init__(self, app: Any) -> None:
        super().__init__(title="Настройки Orbit Connect", transient_for=app.window)
        self.app = app
        self.set_default_size(640, 740)
        self.add_button("Готово", Gtk.ResponseType.CLOSE)
        self.connect("response", lambda *_: self.destroy())
        content = self.get_content_area()
        content.set_border_width(16)
        content.set_spacing(12)
        stack = Gtk.Stack()
        stack.set_homogeneous(False)
        switcher = Gtk.StackSwitcher(stack=stack)
        switcher.set_halign(Gtk.Align.CENTER)
        content.pack_start(switcher, False, False, 0)
        content.pack_start(stack, True, True, 0)
        for name, title in (("control", "Контроль выхода"), ("application", "Приложение")):
            page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
            page.set_border_width(4)
            scroll = Gtk.ScrolledWindow()
            scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            scroll.add(page)
            stack.add_titled(scroll, name, title)
            if name == "control":
                self._build_control(page)
            else:
                self._build_application(page)
        self.refresh()

    def _build_control(self, page: Gtk.Box) -> None:
        panel = card()
        panel.add(text("Только через доверенный выход", "heading"))
        panel.add(text(
            "Connect сверяет внешний IP с адресом статического выхода Orbit. "
            "При смене сети внешний трафик компьютера блокируется до подтверждения адреса. "
            "Локальная сеть остаётся доступной.", "muted",
        ))
        self.control_title = text("", "heading")
        self.control_message = text("", "muted")
        self.addresses = text("", "caption")
        self.addresses.set_selectable(True)
        self.action = Gtk.Button()
        self.action.connect("clicked", lambda *_: self.app.toggle_control())
        for widget in (self.control_title, self.control_message, self.addresses, self.action):
            panel.add(widget)
        page.add(panel)
        self.route = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        page.add(self.route)
        self.last_route = None

    def refresh(self) -> None:
        app = self.app
        snapshot = app.control_snapshot
        style = self.control_title.get_style_context()
        style.remove_class("blocked")
        style.remove_class("trusted")
        if app.protection in ("blocked", "trusted"):
            style.add_class(app.protection)
        self.control_title.set_text(CONTROL_TITLES[app.protection])
        try:
            eligible = bool(app.token and trusted_address(app.status))
        except EgressError:
            eligible = False
        message = app.control_error or snapshot.message
        if app.control_busy:
            message = "Ожидаем подтверждения системного агента…"
        elif not eligible and not app.control_error and not app.control_enabled and snapshot.installed:
            message = "Для включения подключитесь к домашнему Orbit с рабочим статическим выходом IPv4."
        self.control_message.set_text(message or "")
        self.addresses.set_text(
            f"Доверенный IP   {snapshot.expected_ip or 'Не получен'}\n"
            f"Текущий IP        {snapshot.measured_ip or 'Не определён'}"
        )
        self.action.set_label("Отключить контроль" if app.control_enabled else "Включить контроль")
        self.action.set_sensitive(not app.control_busy and not app.updating and (app.control_enabled or (
            snapshot.installed and eligible
        )))
        route = (app.status, app._connection_state())
        if self.last_route != route:
            self.last_route = route
            for child in self.route.get_children():
                child.destroy()
            self.route.add(app.route_card())
            self.route.show_all()

    def _build_application(self, page: Gtk.Box) -> None:
        panel = card()
        panel.add(text("Оформление", "heading"))
        panel.add(text("Используйте тему системы или выберите оформление Connect.", "muted"))
        theme = Gtk.ComboBoxText()
        for code, name in APPEARANCES.items():
            theme.append(code, name)
        theme.set_active_id(self.app.appearance)
        theme.connect("changed", self.change_theme)
        panel.add(theme)
        page.add(panel)
        startup = card()
        row = Gtk.Box(spacing=8)
        row.pack_start(text("Запускать при входе в систему", "heading"), True, True, 0)
        switch = Gtk.Switch()
        switch.set_active(self.app.autostart.is_enabled())
        switch.connect("state-set", self.change_autostart)
        row.pack_end(switch, False, False, 0)
        startup.add(row)
        startup.add(text("При автозапуске открывается только значок в области уведомлений.", "muted"))
        page.add(startup)
        self.error = text("", "error")
        self.error.set_no_show_all(True)
        page.add(self.error)

    def change_theme(self, widget: Gtk.ComboBoxText) -> None:
        theme = widget.get_active_id()
        if theme not in APPEARANCES or theme == self.app.appearance:
            return
        try:
            self.app.set_appearance(theme)
            self.error.hide()
        except OSError:
            widget.set_active_id(self.app.appearance)
            self.error.set_text("Не удалось сохранить оформление")
            self.error.show()

    def change_autostart(self, switch: Gtk.Switch, enabled: bool) -> bool:
        try:
            self.app.autostart.set_enabled(enabled)
            self.error.hide()
            return False
        except OSError:
            switch.set_state(self.app.autostart.is_enabled())
            self.error.set_text("Не удалось изменить автозапуск")
            self.error.show()
            return True
