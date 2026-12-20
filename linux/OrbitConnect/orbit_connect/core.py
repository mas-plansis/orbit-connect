from __future__ import annotations

import ipaddress
import hmac
import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

APP_ID = "io.orbit.Connect"
SECRET_SERVICE = "io.orbit.status"
SECRET_ACCOUNT = "device-link"
GITHUB_RELEASES_URLS = (
    "https://api.github.com/repos/mas-plansis/orbit-connect/releases?per_page=20",
    "https://api.github.com/repos/mas-plansis/orbit/releases?per_page=20",
)
DISCOVERY_RETRY_DELAYS = (
    15 * 60,
    30 * 60,
    60 * 60,
    2 * 60 * 60,
    4 * 60 * 60,
    8 * 60 * 60,
    16 * 60 * 60,
    24 * 60 * 60,
)


class OrbitError(RuntimeError):
    pass


class OrbitNotFound(OrbitError):
    pass


class DiscoveryRetrySchedule:
    attempts_per_round = 3

    def __init__(self) -> None:
        self.attempts_in_round = 0
        self.delay_index = 0
        self.retry_after: float | None = None

    def can_attempt(self, now: float | None = None) -> bool:
        current = time.monotonic() if now is None else now
        return self.retry_after is None or current >= self.retry_after

    def record_failure(self, now: float | None = None) -> int | None:
        current = time.monotonic() if now is None else now
        self.attempts_in_round += 1
        if self.attempts_in_round < self.attempts_per_round:
            return None

        self.attempts_in_round = 0
        delay = DISCOVERY_RETRY_DELAYS[self.delay_index]
        self.retry_after = current + delay
        self.delay_index = min(self.delay_index + 1, len(DISCOVERY_RETRY_DELAYS) - 1)
        return delay

    def reset(self) -> None:
        self.attempts_in_round = 0
        self.delay_index = 0
        self.retry_after = None


class TrafficPauseAlertTracker:
    def __init__(self) -> None:
        self.episode_acknowledged = False
        self.is_presented = False

    def update(self, *, is_blocked: bool) -> str:
        if is_blocked:
            if self.episode_acknowledged:
                return "none"
            self.episode_acknowledged = True
            self.is_presented = True
            return "present"

        self.episode_acknowledged = False
        if not self.is_presented:
            return "none"
        self.is_presented = False
        return "dismiss"

    def did_dismiss(self) -> None:
        self.is_presented = False


@dataclass(frozen=True)
class PairResult:
    token: str
    device: str


@dataclass(frozen=True)
class ConnectUpdate:
    version: str
    download_url: str
    checksum_url: str
    asset_name: str
    package_kind: str


def normalize_pairing_key(value: str) -> str:
    return "".join(character for character in value.upper() if character.isascii() and character.isalnum())


def version_key(value: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r"\d+", value))


def _run(command: list[str], timeout: float = 2.0) -> str:
    try:
        result = subprocess.run(
            command,
            capture_output=True,
            check=False,
            text=True,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return result.stdout.strip() if result.returncode == 0 else ""


def default_gateway() -> str | None:
    output = _run(["ip", "-4", "route", "show", "default"])
    for line in output.splitlines():
        parts = line.split()
        if "via" in parts:
            index = parts.index("via")
            if index + 1 < len(parts):
                return parts[index + 1]
    try:
        with open("/proc/net/route", encoding="utf-8") as routes:
            next(routes, None)
            for line in routes:
                parts = line.split()
                if len(parts) < 3 or parts[1] != "00000000":
                    continue
                raw = bytes.fromhex(parts[2])
                return ".".join(str(part) for part in reversed(raw))
    except (OSError, ValueError):
        return None
    return None


def default_interface() -> str | None:
    output = _run(["ip", "-4", "route", "show", "default"])
    for line in output.splitlines():
        parts = line.split()
        if "dev" in parts:
            index = parts.index("dev")
            if index + 1 < len(parts):
                return parts[index + 1]
    try:
        with open("/proc/net/route", encoding="utf-8") as routes:
            next(routes, None)
            for line in routes:
                parts = line.split()
                if len(parts) >= 2 and parts[1] == "00000000":
                    return parts[0]
    except OSError:
        return None
    return None


def network_fingerprint() -> str:
    active = _run(["nmcli", "-t", "-f", "NAME,TYPE,DEVICE", "connection", "show", "--active"])
    return f"{active}|{default_gateway() or ''}"


def private_gateway(value: str | None) -> bool:
    try:
        addr = ipaddress.IPv4Address(value or "")
    except ValueError:
        return False
    return any(addr in ipaddress.IPv4Network(net) for net in
               ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))


def discovery_candidates(preferred_url: str | None) -> list[str]:
    gateway = default_gateway()
    if not private_gateway(gateway):
        return []
    fallback = f"http://{gateway}:3000"
    try:
        parsed = urllib.parse.urlsplit((preferred_url or "").strip())
        if (parsed.scheme == "http" and private_gateway(parsed.hostname)
                and parsed.username is None and parsed.password is None
                and parsed.path in ("", "/") and not parsed.query and not parsed.fragment
                and parsed.port != 0):
            suffix = f":{parsed.port}" if parsed.port else ""
            return list(dict.fromkeys([f"http://{gateway}{suffix}", fallback]))
    except ValueError:
        pass
    return [fallback]


def gateway_hardware(host: str) -> str | None:
    if not private_gateway(host):
        return None
    rows = _run(["ip", "-4", "neigh", "show", "to", host]).splitlines()
    if len(rows) != 1:
        return None
    fields = rows[0].split()
    if not fields or fields[0] != host or "lladdr" not in fields:
        return None
    pos = fields.index("lladdr") + 1
    if pos >= len(fields) or not re.fullmatch(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", fields[pos], re.I):
        return None
    raw = bytes.fromhex(fields[pos].replace(":", ""))
    return raw.hex() if any(raw) and not raw[0] & 1 else None


class RouterConfirmation(OrbitError):
    def __init__(self, url: str, fingerprint: str):
        super().__init__("Роутер не подтверждён. Ключ не отправлен.")
        self.url = url
        self.fingerprint = fingerprint


class Settings:
    def __init__(self) -> None:
        config_root = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
        self.directory = config_root / "orbit-connect"
        self.path = self.directory / "settings.json"

    def load(self) -> dict[str, Any]:
        try:
            value = json.loads(self.path.read_text(encoding="utf-8"))
            return value if isinstance(value, dict) else {}
        except (OSError, json.JSONDecodeError):
            return {}

    def save(self, value: dict[str, Any]) -> None:
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=self.directory, delete=False) as fp:
            temporary = Path(fp.name)
            try:
                json.dump(value, fp, ensure_ascii=False, indent=2)
                fp.flush()
                temporary.replace(self.path)
            finally:
                temporary.unlink(missing_ok=True)


class TokenStore:
    """Migrate legacy credentials once, never create new plaintext files."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.fallback_path = settings.directory / "credential"

    def load(self) -> str | None:
        if shutil.which("secret-tool"):
            value = _run(
                ["secret-tool", "lookup", "service", SECRET_SERVICE, "account", SECRET_ACCOUNT],
                timeout=4,
            )
            if value:
                return value
        try:
            info = self.fallback_path.lstat()
            if not self.fallback_path.is_file() or self.fallback_path.is_symlink() or info.st_uid != os.getuid():
                raise OrbitError("Проверьте права на старый файл привязки")
            token = self.fallback_path.read_text(encoding="utf-8").strip()
        except FileNotFoundError:
            return None
        except (OSError, UnicodeError) as error:
            raise OrbitError("Не удалось прочитать старую привязку") from error
        if token:
            self.save(token)
        return token or None

    def save(self, token: str) -> None:
        if shutil.which("secret-tool"):
            try:
                result = subprocess.run(
                    [
                        "secret-tool",
                        "store",
                        "--label=Orbit Connect",
                        "service",
                        SECRET_SERVICE,
                        "account",
                        SECRET_ACCOUNT,
                    ],
                    input=token,
                    capture_output=True,
                    check=False,
                    text=True,
                    timeout=10,
                )
                if result.returncode == 0:
                    self._delete_fallback()
                    return
            except (OSError, subprocess.TimeoutExpired):
                pass
        raise OrbitError("Разблокируйте системную связку ключей и проверьте доступность Secret Service")

    def delete(self) -> None:
        self._delete_fallback()
        try:
            subprocess.run(
                ["secret-tool", "clear", "service", SECRET_SERVICE, "account", SECRET_ACCOUNT],
                capture_output=True, check=True, timeout=5,
            )
        except (OSError, subprocess.SubprocessError) as error:
            raise OrbitError("Не удалось удалить ключ из системного хранилища") from error

    def _delete_fallback(self) -> None:
        try:
            self.fallback_path.unlink()
        except FileNotFoundError:
            pass


class _NoRouterRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise OrbitError("Orbit вернула перенаправление вместо ответа")


class OrbitAPI:
    def __init__(self, version: str, timeout: float = 12.0, *, settings: Settings | None = None) -> None:
        self.version = version
        self.timeout = timeout
        self.settings = settings or Settings()

    def fingerprint(self, base_url: str, token: str) -> str:
        parsed = urllib.parse.urlsplit(base_url)
        if not token or base_url not in discovery_candidates(base_url) or not parsed.hostname:
            raise OrbitError("Адрес панели не совпадает с текущим шлюзом.")
        hardware = gateway_hardware(parsed.hostname)
        if not hardware:
            raise OrbitError("Не удалось определить роутер. Ключ не отправлен.")
        value = f"router/v1/{hardware}/{parsed.port or 80}".encode()
        return hmac.digest(token.encode(), value, "sha256").hex()

    def remember(self, fingerprint: str) -> None:
        self.settings.save({**self.settings.load(), "home_router": fingerprint})

    def discover(self, preferred_url: str | None) -> str:
        for candidate in discovery_candidates(preferred_url):
            try:
                health = self._request(candidate, "/api/v1/health", timeout=2.0)
                if isinstance(health, dict) and str(health.get("orbit_version") or ""):
                    return candidate
            except OrbitError:
                continue
        raise OrbitNotFound("Orbit не найдена в локальной сети")

    def pair(self, base_url: str, key: str) -> PairResult:
        payload = self._request(
            base_url,
            "/api/v1/client/pair",
            method="POST",
            body={"key": normalize_pairing_key(key)},
        )
        token = payload.get("token")
        if not isinstance(token, str) or not token.strip() or not token.isprintable():
            raise OrbitError("Orbit не подтвердила привязку")
        return PairResult(token=token, device=str(payload.get("device", "")))

    def status(self, base_url: str, token: str) -> dict[str, Any]:
        return self._request(base_url, "/api/v1/client/status", token=token)

    def rebind(self, base_url: str, token: str) -> dict[str, Any]:
        return self._request(base_url, "/api/v1/client/rebind", method="POST", token=token)

    def revoke(self, base_url: str, token: str, *, just_paired: str | None = None) -> None:
        self._request(base_url, "/api/v1/client/link", method="DELETE", token=token, just_paired=just_paired)

    def retry_static_exit(self, base_url: str, token: str) -> dict[str, Any]:
        return self._request(base_url, "/api/v1/client/static-exit/retry", method="POST", token=token)

    def disable_static_exit(self, base_url: str, token: str) -> dict[str, Any]:
        return self._request(base_url, "/api/v1/client/static-exit", method="DELETE", token=token)

    def latest_update(self, package_kind: str = "deb") -> ConnectUpdate | None:
        releases: list[tuple[str, dict[str, Any]]] = []
        successful_sources = 0
        last_error: Exception | None = None
        for url in GITHUB_RELEASES_URLS:
            request = urllib.request.Request(
                url,
                headers={
                    "Accept": "application/vnd.github+json",
                    "User-Agent": f"OrbitConnect/{self.version}",
                },
            )
            try:
                with urllib.request.urlopen(request, timeout=self.timeout) as response:
                    payload = json.load(response)
                if not isinstance(payload, list):
                    raise ValueError("Invalid release list")
                repository = urllib.parse.urlsplit(url).path.split("/")[-2]
                releases.extend((repository, item) for item in payload if isinstance(item, dict))
                successful_sources += 1
            except (OSError, ValueError, urllib.error.URLError) as error:
                last_error = error
        if successful_sources == 0:
            raise OrbitError("Не удалось проверить обновления") from last_error
        suffixes = {
            "deb": ".deb",
            "arch": ".pkg.tar.zst",
            "portable": ".tar.gz",
        }
        suffix = suffixes.get(package_kind)
        if suffix is None:
            raise OrbitError("Не удалось определить формат установленного Orbit Connect")
        from .updater import is_trusted_update

        updates: list[ConnectUpdate] = []
        for repository, release in releases:
            if release.get("draft") or release.get("prerelease"):
                continue
            tag = str(release.get("tag_name", ""))
            match = re.fullmatch(r"connect-linux-v([0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9})", tag)
            assets = release.get("assets")
            if not match or not isinstance(assets, list):
                continue
            version = match.group(1)
            name = f"OrbitConnect_Linux_v{version}{suffix}"
            urls = {
                asset["name"]: asset["browser_download_url"]
                for asset in assets if isinstance(asset, dict)
                and isinstance(asset.get("name"), str)
                and isinstance(asset.get("browser_download_url"), str)
            }
            update = ConnectUpdate(version, urls.get(name, ""), urls.get("SHA256SUMS", ""), name, package_kind)
            if update.download_url.startswith(f"https://github.com/mas-plansis/{repository}/") and is_trusted_update(update):
                updates.append(update)
        if not updates:
            return None
        newest = max(updates, key=lambda item: version_key(item.version))
        return newest if version_key(newest.version) > version_key(self.version) else None

    def _request(
        self,
        base_url: str,
        path: str,
        *,
        method: str = "GET",
        token: str | None = None,
        just_paired: str | None = None,
        body: dict[str, Any] | None = None,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        headers = {"Accept": "application/json", "User-Agent": f"OrbitConnect/{self.version}"}
        interface = default_interface()
        if interface:
            headers["X-Orbit-Adapter-ID"] = f"linux:{interface}"
            headers["X-Orbit-Adapter-Name"] = interface
        if token:
            fingerprint = self.fingerprint(base_url, token)
            rollback = method == "DELETE" and path == "/api/v1/client/link" and fingerprint == just_paired
            if not rollback and fingerprint != self.settings.load().get("home_router"):
                raise RouterConfirmation(base_url, fingerprint)
            headers["Authorization"] = f"Bearer {token}"
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        request = urllib.request.Request(
            base_url.rstrip("/") + path,
            method=method,
            headers=headers,
            data=data,
        )
        try:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRouterRedirect())
            with opener.open(request, timeout=timeout or self.timeout) as response:
                raw = response.read()
        except urllib.error.HTTPError as error:
            try:
                payload = json.loads(error.read().decode("utf-8"))
                message = payload.get("error") if isinstance(payload, dict) else None
            except (ValueError, UnicodeDecodeError):
                message = None
            raise OrbitError(message or "Orbit отклонил запрос") from error
        except (OSError, urllib.error.URLError) as error:
            raise OrbitError("Orbit недоступна") from error
        if not raw:
            return {}
        try:
            payload = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as error:
            raise OrbitError("Orbit вернула неожиданный ответ") from error
        if not isinstance(payload, dict):
            raise OrbitError("Orbit вернула неожиданный ответ")
        return payload


def route_steps(status: dict[str, Any] | None) -> list[dict[str, str]]:
    if not status:
        return []
    steps = status.get("route_steps")
    if isinstance(steps, list):
        result = []
        for step in steps:
            if not isinstance(step, dict):
                continue
            result.append({
                "role": str(step.get("role") or ""),
                "label": str(step.get("label") or ""),
                "server": str(step.get("server") or ""),
                "protocol": str(step.get("protocol") or ""),
                "ip": str(step.get("ip") or ""),
                "country_code": str(step.get("country_code") or ""),
            })
        return result
    chain = status.get("chain")
    if not isinstance(chain, list):
        return []
    return [
        {"role": "route", "label": str(label), "server": "", "protocol": "", "ip": "", "country_code": ""}
        for label in chain
    ]

