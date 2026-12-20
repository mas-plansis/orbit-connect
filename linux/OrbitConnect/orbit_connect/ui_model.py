"""Presentation rules shared by the tray, main window and settings."""
from __future__ import annotations

from typing import Any


APPEARANCES = {"system": "Системная", "light": "Светлая", "dark": "Тёмная"}
CONTROL_TITLES = {
    "off": "Контроль выключен",
    "checking": "Проверяем конечный адрес",
    "pending": "Сеть соответствует требованиям",
    "trusted": "Доверенный выход подтверждён",
    "blocked": "Внешний трафик приостановлен",
    "error": "Контроль выхода не подтверждён",
}


def control_state(enabled: bool, snapshot: Any) -> str:
    if not enabled:
        return "off"
    if not snapshot.installed or snapshot.state not in CONTROL_TITLES or snapshot.state == "off":
        return "error"
    return snapshot.state


def connection_state(status: dict[str, Any] | None, protection: str) -> str:
    if protection == "blocked" or (status and (
        status.get("traffic_blocked") or status.get("static_exit_blocked")
    )):
        return "blocked"
    if protection == "pending":
        return "pending"
    if protection in ("checking", "error"):
        return "unknown"
    if protection == "trusted":
        return "trusted"
    if not status or status.get("mac_changed"):
        return "unknown"
    if status.get("using_orbit") is True:
        return "orbit"
    if status.get("using_orbit") is False:
        return "direct"
    return "unknown"


def node_count(count: int) -> str:
    if 11 <= count % 100 <= 14:
        suffix = "узлов"
    elif count % 10 == 1:
        suffix = "узел"
    elif count % 10 in (2, 3, 4):
        suffix = "узла"
    else:
        suffix = "узлов"
    return f"{count} {suffix}"
