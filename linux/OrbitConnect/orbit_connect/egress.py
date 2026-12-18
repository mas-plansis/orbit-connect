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

from .egress_agent import AGENT, ENV, LEASE, STATE, public_ip


class EgressError(RuntimeError):
    pass


@dataclass(frozen=True)
class Snapshot:
    state: str
    message: str
    installed: bool
    expected_ip: str = ""
    measured_ip: str = ""


def trusted_address(status: dict | None) -> str:
    if (status and status.get("using_orbit") is True
            and status.get("static_exit_enabled") is True
            and not any(status.get(key) for key in
                        ("mac_changed", "traffic_blocked", "static_exit_blocked"))):
        try:
            return public_ip(str(status.get("final_ip")))
        except ValueError:
            pass
    raise EgressError("Подключитесь к домашнему Orbit с рабочим статическим выходом IPv4.")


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
                    for tool in ("nft", "ip", "systemd-run", "systemctl", "pkexec")))


def authorize(*args: str) -> None:
    try:
        subprocess.run(["/usr/bin/pkexec", str(AGENT), *args], check=True,
                       capture_output=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as exc:
        raise EgressError("Действие отменено или системный агент не ответил. Проверьте состояние контроля выхода.") from exc


class EgressControl:
    @property
    def enabled(self) -> bool:
        return STATE.exists()

    @property
    def snapshot(self) -> Snapshot:
        ready = installed()
        messages = {
            "trusted": "Внешний IP совпадает с доверенным.",
            "checking": "Проверяем внешний IP. Доступ в интернет приостановлен.",
            "blocked": "Внешний IP не подтверждён. Доступ в интернет приостановлен.",
        }
        try:
            data = json.loads(STATE.read_text(encoding="utf-8"))
            age = time.clock_gettime(time.CLOCK_BOOTTIME) - data["updated"]
            if (not ready or not 0 <= age < LEASE - 1
                    or not Path("/proc", str(int(data["pid"]))).is_dir()):
                raise ValueError("Stale status")
            state = data["state"]
            return Snapshot(state, messages[state], ready, data["expected_ip"], data["measured_ip"])
        except FileNotFoundError:
            message = ("Контроль выхода выключен." if ready else
                       "Нужны системный пакет Orbit Connect, nftables, systemd и polkit.")
            return Snapshot("off", message, ready)
        except (OSError, KeyError, TypeError, ValueError, AttributeError):
            return Snapshot("error", "Системный агент не подтвердил состояние защиты.", ready)

    def enable(self, status: dict) -> None:
        expected = trusted_address(status)
        if not installed():
            raise EgressError("Для контроля выхода установите системный пакет, nftables, systemd и polkit.")
        authorize("enable", expected)
        snapshot = self.snapshot
        if snapshot.expected_ip != expected:
            raise EgressError("Системный агент не подтвердил применение правил.")

    def disable(self) -> None:
        if self.enabled:
            authorize("disable")
            if self.enabled:
                raise EgressError("Не удалось отключить контроль выхода.")
