from __future__ import annotations

import ast
import ctypes
import hashlib
import hmac
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from .core import ConnectUpdate, OrbitError


MAX_PACKAGE_BYTES = 128 * 1024 * 1024
MAX_CHECKSUM_BYTES = 1024 * 1024


class UpdateError(OrbitError):
    pass


def detect_install_kind(root: Path = Path("/")) -> str:
    executable = Path(sys.argv[0]).expanduser().resolve()
    if executable.name == "orbit-connect" and (executable.parent / "lib/orbit_connect/__init__.py").is_file():
        return "portable"
    if (root / "var/lib/dpkg/info/orbit-connect.list").exists():
        return "deb"
    pacman_root = root / "var/lib/pacman/local"
    if pacman_root.exists() and any(pacman_root.glob("orbit-connect-*")):
        return "arch"
    if executable == root / "usr/bin/orbit-connect":
        if shutil.which("pacman", path="/usr/bin:/bin"):
            return "arch"
        return "deb"
    return "portable"


def parse_checksum(content: str, filename: str) -> str:
    matches = []
    for raw_line in content.splitlines():
        parts = raw_line.strip().split()
        if len(parts) != 2:
            continue
        digest = parts[0].lower()
        candidate = parts[-1].lstrip("*")
        if candidate == filename and re.fullmatch(r"[a-f0-9]{64}", digest):
            matches.append(digest)
    if len(matches) != 1:
        raise UpdateError("В релизе отсутствует однозначная контрольная сумма пакета")
    return matches[0]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def _is_trusted_release_url(url: str) -> bool:
    parsed = urllib.parse.urlsplit(url)
    allowed_prefixes = (
        "/mas-plansis/orbit-connect/releases/download/",
        "/mas-plansis/orbit/releases/download/",
    )
    return (
        parsed.scheme == "https"
        and parsed.hostname == "github.com"
        and parsed.netloc == "github.com"
        and not parsed.query
        and not parsed.fragment
        and parsed.path.startswith(allowed_prefixes)
    )


def is_trusted_update(update: ConnectUpdate) -> bool:
    suffix = {"deb": ".deb", "arch": ".pkg.tar.zst", "portable": ".tar.gz"}.get(update.package_kind)
    if not suffix or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", update.version):
        return False
    name = f"OrbitConnect_Linux_v{update.version}{suffix}"
    if update.asset_name != name:
        return False
    for repo in ("orbit-connect", "orbit"):
        base = f"https://github.com/mas-plansis/{repo}/releases/download/connect-linux-v{update.version}/"
        if update.download_url == base + name and update.checksum_url == base + "SHA256SUMS":
            return True
    return False


class _AssetRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urllib.parse.urlsplit(newurl)
        if target.scheme != "https" or target.netloc not in {
            "release-assets.githubusercontent.com", "objects.githubusercontent.com",
        }:
            raise UpdateError("Недопустимый адрес загрузки пакета")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _download(url: str, destination: Path, limit: int) -> None:
    if not _is_trusted_release_url(url):
        raise UpdateError("Источник обновления не прошёл проверку")
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "OrbitConnect-Updater"},
    )
    try:
        opener = urllib.request.build_opener(_AssetRedirect())
        with opener.open(request, timeout=30) as response, destination.open("xb") as target:
            expected = response.headers.get("Content-Length")
            if expected and int(expected) > limit:
                raise UpdateError("Пакет обновления слишком большой")
            written = 0
            while chunk := response.read(1024 * 1024):
                written += len(chunk)
                if written > limit:
                    raise UpdateError("Пакет обновления слишком большой")
                target.write(chunk)
            if expected and written != int(expected):
                raise UpdateError("Не удалось загрузить обновление полностью")
    except UpdateError:
        raise
    except (OSError, ValueError, urllib.error.URLError) as error:
        raise UpdateError("Не удалось загрузить обновление") from error


def _validate_deb(path: Path, version: str) -> None:
    with path.open("rb") as source:
        header = source.read(8)
    if header != b"!<arch>\n":
        raise UpdateError("Загруженный DEB-пакет повреждён")
    tool = shutil.which("dpkg-deb", path="/usr/bin:/bin")
    if not tool:
        raise UpdateError("Для проверки пакета требуется dpkg-deb")
    result = subprocess.run(
        [tool, "--show", r"--showformat=${Package}\n${Version}\n${Architecture}\n", str(path)],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    values = result.stdout.splitlines()
    if result.returncode != 0 or values != ["orbit-connect", version, "all"]:
        raise UpdateError("DEB-пакет не соответствует Orbit Connect")


def _validate_arch(path: Path, version: str) -> None:
    with path.open("rb") as source:
        header = source.read(4)
    if header != bytes.fromhex("28b52ffd"):
        raise UpdateError("Загруженный пакет Arch повреждён")
    tool = shutil.which("tar", path="/usr/bin:/bin")
    if not tool:
        raise UpdateError("Для проверки пакета требуется tar")
    result = subprocess.run(
        [tool, "--zstd", "-xOf", str(path), ".PKGINFO"],
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )
    if result.returncode != 0:
        raise UpdateError("Не удалось проверить пакет Arch")
    metadata = dict(
        line.split(" = ", 1)
        for line in result.stdout.splitlines()
        if " = " in line
    )
    if (metadata.get("pkgname"), metadata.get("pkgver"), metadata.get("arch")) != ("orbit-connect", f"{version}-1", "any"):
        raise UpdateError("Пакет Arch не соответствует Orbit Connect")


def _validate_portable(path: Path, version: str, destination: Path | None = None) -> None:
    seen: set[str] = set()
    launcher = "OrbitConnect/orbit-connect"
    module = "OrbitConnect/lib/orbit_connect/"
    required = {launcher, module + "__init__.py", module + "app.py"}
    total = 0
    try:
        with tarfile.open(path, "r|gz") as archive:
            for member in archive:
                name = member.name
                if (
                    not (member.isdir() or member.isfile())
                    or len(seen) >= 2048 or name in seen
                    or Path(name).parts[:1] != ("OrbitConnect",)
                    or any(part in {"", ".", ".."} for part in name.split("/"))
                    or member.size < 0 or member.size > 16 * 1024 * 1024
                ):
                    raise UpdateError("Переносимый архив содержит недопустимые файлы")
                seen.add(name)
                total += member.size
                if total > MAX_PACKAGE_BYTES:
                    raise UpdateError("Распакованный архив слишком большой")
                if member.isdir():
                    continue
                stream = archive.extractfile(member)
                if stream is None:
                    raise UpdateError("Не удалось прочитать файл из архива")
                data = stream.read()
                if name == launcher and not (member.mode & 0o100 and data.startswith(b"#!")):
                    raise UpdateError("В архиве отсутствует исполняемый файл")
                if name.endswith(".py") or name == launcher:
                    tree = ast.parse(data, filename=name)
                    if name == module + "__init__.py":
                        versions = [
                            node.value.value for node in tree.body
                            if isinstance(node, ast.Assign) and isinstance(node.value, ast.Constant)
                            and any(isinstance(t, ast.Name) and t.id == "__version__" for t in node.targets)
                        ]
                        if versions != [version]:
                            raise UpdateError("Неверная версия переносимого приложения")
                required.discard(name)
                if destination:
                    target = destination / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with target.open("xb") as output:
                        output.write(data)
                    target.chmod(0o755 if name == launcher else 0o644)
        if required:
            raise UpdateError("Переносимый архив не соответствует Orbit Connect")
    except (OSError, EOFError, SyntaxError, ValueError, tarfile.TarError) as error:
        raise UpdateError("Переносимый архив повреждён") from error


def _install_portable(package: Path, version: str) -> None:
    executable = Path(sys.argv[0]).resolve()
    root = executable.parent
    if (
        executable.name != "orbit-connect"
        or not (root / "lib/orbit_connect/__init__.py").is_file()
        or root in {Path.home(), Path("/")}
        or root.stat().st_uid != os.getuid()
        or root.parent.stat().st_mode & 0o022
        or os.geteuid() == 0
    ):
        raise UpdateError("Установите переносимую версию вручную в отдельный каталог пользователя")
    # Keep the previous version intact. Atomic exchange avoids a gap on crash.
    exchange = getattr(ctypes.CDLL(None, use_errno=True), "renameat2", None)
    if exchange is None:
        raise UpdateError("Эта система не поддерживает замену каталога. Обновите приложение вручную")
    staging = Path(tempfile.mkdtemp(prefix="OrbitConnect-backup-", dir=root.parent))
    try:
        _validate_portable(package, version, staging)
        new_root = staging / "OrbitConnect"
        at_fdcwd, rename_exchange = -100, 2
        if exchange(at_fdcwd, os.fsencode(root), at_fdcwd, os.fsencode(new_root), rename_exchange):
            raise UpdateError("Не удалось заменить каталог приложения")
    except Exception:
        shutil.rmtree(staging, ignore_errors=True)
        raise
    sys.argv[0] = str(executable)


class LinuxUpdater:
    def __init__(self, install_kind: str | None = None) -> None:
        self.install_kind = install_kind or detect_install_kind()
        self._verified: dict[Path, tuple[str, str]] = {}

    def download_and_verify(self, update: ConnectUpdate) -> Path:
        if update.package_kind != self.install_kind or not is_trusted_update(update):
            raise UpdateError("Пакет обновления не соответствует способу установки")
        directory = Path(tempfile.mkdtemp(prefix="orbit-connect-update-"))
        package = directory / update.asset_name
        checksum_file = directory / "SHA256SUMS"
        try:
            _download(update.download_url, package, MAX_PACKAGE_BYTES)
            _download(update.checksum_url, checksum_file, MAX_CHECKSUM_BYTES)
            expected = parse_checksum(
                checksum_file.read_text(encoding="utf-8"),
                update.asset_name,
            )
            if not hmac.compare_digest(sha256_file(package), expected):
                raise UpdateError("Контрольная сумма обновления не совпала")
            if self.install_kind == "deb":
                _validate_deb(package, update.version)
            elif self.install_kind == "arch":
                _validate_arch(package, update.version)
            else:
                _validate_portable(package, update.version)
            self._verified[package] = (update.version, expected)
            return package
        except Exception:
            shutil.rmtree(directory, ignore_errors=True)
            raise

    def install(self, package: Path) -> None:
        verified = self._verified.pop(package, None)
        if verified is None:
            raise UpdateError("Пакет не проверен")
        version, digest = verified
        try:
            if package.is_symlink() or not hmac.compare_digest(sha256_file(package), digest):
                raise UpdateError("Пакет изменился после проверки")
            if self.install_kind == "portable":
                _install_portable(package, version)
                return
            command = self._install_command(package)
            result = subprocess.run(command, check=False)
            if result.returncode != 0:
                raise UpdateError("Установка обновления отменена или завершилась с ошибкой")
            self._confirm_install(version)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise UpdateError("Не удалось выполнить системную установку") from error
        finally:
            shutil.rmtree(package.parent, ignore_errors=True)

    def _confirm_install(self, version: str) -> None:
        if self.install_kind == "deb":
            command = ["/usr/bin/dpkg-query", "-W", "--showformat=${Status} ${Version}", "orbit-connect"]
            expected = f"install ok installed {version}"
        else:
            command = ["/usr/bin/pacman", "-Q", "orbit-connect"]
            expected = f"orbit-connect {version}-1"
        result = subprocess.run(command, check=False, capture_output=True, text=True, timeout=15)
        if result.returncode or result.stdout.strip() != expected:
            raise UpdateError("Менеджер пакетов не подтвердил установку новой версии")

    def _install_command(self, package: Path) -> list[str]:
        if self.install_kind == "deb":
            installer = shutil.which("apt-get", path="/usr/bin:/bin")
            arguments = [installer, "install", "-y", str(package)] if installer else []
        else:
            installer = shutil.which("pacman", path="/usr/bin:/bin")
            arguments = [installer, "-U", "--noconfirm", str(package)] if installer else []
        if not arguments or not installer:
            raise UpdateError("Системный менеджер пакетов не найден")
        if os.geteuid() == 0:
            return arguments
        pkexec = shutil.which("pkexec", path="/usr/bin:/bin")
        if not pkexec:
            raise UpdateError("Для установки требуется системный запрос прав администратора")
        return [pkexec, *arguments]
