"""Nonprivileged interface for the Linux egress controller."""
from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import time

from .egress_agent import AGENT, CONFIG, ENV, LEASE, PROTOCOL, STATE, endpoint_rule, public_ip


class EgressError(RuntimeError):
    pass


@dataclass(frozen=True)
class Snapshot:
    state: str
    message: str
    installed: bool
    expected_ip: str = ""
    measured_ip: str = ""
    challenge: str = ""
    endpoint: str = ""


def trusted_address(status: dict | None) -> str:
    if (status and status.get("using_orbit") is True
            and status.get("static_exit_enabled") is True
            and not any(status.get(key) for key in
                        ("mac_changed", "traffic_blocked", "static_exit_blocked"))):
        try:
            return public_ip(str(status.get("final_ip")))
        except ValueError:
            pass
    raise EgressError("Подключитесь к привязанному Orbit с рабочим статическим выходом IPv4.")


def installed() -> bool:
    if Path(__file__).resolve().with_name("egress_agent.py") != AGENT:
        return False
    try:
        for path in (AGENT, *AGENT.parents):
            info = path.lstat()
            if info.st_uid != 0 or info.st_mode & 0o022 or stat.S_ISLNK(info.st_mode):
                return False
    except OSError:
        return False
    return (os.access(AGENT, os.X_OK) and Path("/run/systemd/system").is_dir()
            and all(shutil.which(tool, path=ENV["PATH"])
                    for tool in ("nft", "ip", "systemctl", "pkexec")))


def authorize(*args: str) -> None:
    try:
        subprocess.run(["/usr/bin/pkexec", str(AGENT), *args], check=True,
                       capture_output=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as exc:
        raise EgressError("Действие отменено или системный агент не ответил. Проверьте состояние контроля выхода.") from exc


class EgressControl:
    @property
    def enabled(self) -> bool:
        return CONFIG.exists() or STATE.exists()

    @property
    def snapshot(self) -> Snapshot:
        ready = installed()
        messages = {
            "pending": "Сеть соответствует требованиям. Открыть доступ к этой сети?",
            "trusted": "Внешний IP совпадает с доверенным.",
            "checking": "Проверяем внешний IP. Доступ в интернет приостановлен.",
            "blocked": "Внешний IP не подтверждён. Доступ в интернет приостановлен.",
        }
        try:
            data = json.loads(STATE.read_text(encoding="utf-8"))
            if data.get("protocol") != PROTOCOL:
                return Snapshot("error", "Прежний агент не поддерживает строгую проверку. "
                                "Отключите контроль и включите его заново в сети привязанного Orbit.", ready)
            age = time.clock_gettime(time.CLOCK_BOOTTIME) - data["updated"]
            if (not ready or not 0 <= age < LEASE - 1
                    or not Path("/proc", str(int(data["pid"]))).is_dir()):
                raise ValueError("Stale status")
            state = data["state"]
            if state in ("pending", "trusted") and public_ip(data["expected_ip"]) != data["measured_ip"]:
                raise ValueError("Invalid address")
            if state == "pending" and not data.get("challenge"):
                raise ValueError("Missing challenge")
            return Snapshot(state, messages[state], ready, data["expected_ip"], data["measured_ip"],
                            data.get("challenge", ""), data.get("endpoint", ""))
        except FileNotFoundError:
            if CONFIG.exists():
                return Snapshot("error", "Защита настроена, но агент не подтвердил блокировку.", ready)
            message = ("Контроль выхода выключен." if ready else
                       "Нужны системный пакет Orbit Connect, nftables, systemd и polkit.")
            return Snapshot("off", message, ready)
        except (OSError, KeyError, TypeError, ValueError, AttributeError):
            return Snapshot("error", "Системный агент не подтвердил состояние защиты.", ready)

    def close_network(self) -> None:
        if not self.enabled or not installed():
            raise EgressError("Системный агент недоступен. Проверьте состояние защиты.")
        authorize("close")

    def approve(self, challenge: str) -> None:
        snapshot = self.snapshot
        if not challenge or snapshot.state != "pending" or snapshot.challenge != challenge:
            raise EgressError("Сеть изменилась. Дождитесь повторной проверки.")
        authorize("approve", challenge)

    def enable(self, status: dict, endpoint: str = "") -> None:
        expected = trusted_address(status)
        if not installed():
            raise EgressError("Для контроля выхода установите системный пакет, nftables, systemd и polkit.")
        try:
            endpoint_rule(endpoint)
        except ValueError as exc:
            raise EgressError("Укажите до 8 исключений через запятую в формате tcp:192.0.2.1:443.") from exc
        authorize("enable", expected, endpoint)
        snapshot = self.snapshot
        if snapshot.expected_ip != expected:
            raise EgressError("Системный агент не подтвердил применение правил.")

    def update_exceptions(self, endpoint: str) -> None:
        if not installed() or not CONFIG.exists():
            raise EgressError("Системный агент недоступен.")
        try:
            endpoint_rule(endpoint)
        except ValueError as exc:
            raise EgressError("Укажите до 8 исключений через запятую в формате tcp:192.0.2.1:443.") from exc
        authorize("exceptions", endpoint)
        for _ in range(25):
            current = self.snapshot
            if current.state in ("checking", "blocked", "pending") and current.endpoint == endpoint:
                return
            time.sleep(0.2)
        raise EgressError("Агент не подтвердил новые исключения.")

    def disable(self) -> None:
        if self.enabled:
            authorize("disable")
            if self.enabled:
                raise EgressError("Не удалось отключить контроль выхода.")
