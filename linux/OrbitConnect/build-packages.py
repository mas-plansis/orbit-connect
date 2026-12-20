#!/usr/bin/env python3
from __future__ import annotations

import gzip
import hashlib
import io
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parent
REPOSITORY = ROOT.parents[1]
VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
OUTPUT = REPOSITORY / "build" / "linux"
PACKAGE_NAME = f"OrbitConnect_Linux_v{VERSION}"


def copy_tree(source: Path, destination: Path) -> None:
    for item in source.rglob("*"):
        if item.is_symlink():
            raise ValueError(f"Unexpected symlink in package: {item.name}")
        if item.is_file() and item.suffix in {".py", ".svg"}:
            target = destination / item.relative_to(source)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(item, target)
            target.chmod(0o644)


def make_status_icons(destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    logo_path = ROOT / "packaging" / "orbit-menu-icon.svg"
    logo_text = logo_path.read_text(encoding="utf-8")
    window_logo = logo_text.replace("path,polygon,.cls-2,.cls-3{fill:#009ee3}", "path,polygon{fill:#1d1d1b}.cls-2,.cls-3{fill:#32bdb4}")
    sized_logo = window_logo.replace("<svg ", '<svg width="64" height="64" ', 1)
    (destination / "orbit-window-icon.svg").write_text(sized_logo, encoding="utf-8")
    logo_body = logo_text[logo_text.index(">") + 1 : logo_text.rindex("</svg>")]
    badges = {
        "unknown": "#94a3b8",
        "pending": "#f59e0b",
        "orbit": "#22c55e",
        "direct": "#ef4444",
        "blocked": "#ef4444",
    }
    tones = {"dark": "#172033", "light": "#f8fafc"}
    for state, badge_color in badges.items():
        for tone_name, tone_color in tones.items():
            monochrome_logo = logo_body.replace("#009ee3", tone_color)
            svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <g transform="scale(0.145)" fill="{tone_color}">{monochrome_logo}</g>
  <circle cx="50" cy="50" r="8" fill="{badge_color}"/>
</svg>
'''
            (destination / f"orbit-connect-{state}-{tone_name}.svg").write_text(
                svg, encoding="utf-8"
            )
    menu_icons = {
        "menu-keenetic.svg": '''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#2fc1b7" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 15h16v5H4z"/><path d="M8 18h.01M12 18h.01"/><path d="M8 12a6 6 0 0 1 8 0"/><path d="M5.5 9.5a9.5 9.5 0 0 1 13 0"/></svg>''',
        "menu-restart.svg": '''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#2fc1b7" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6v5h-5"/><path d="M18.5 15a8 8 0 1 1-.5-9l2 5"/></svg>''',
        "menu-update.svg": '''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#2fc1b7" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12"/><path d="m8 11 4 4 4-4"/><path d="M5 20h14"/></svg>''',
        "menu-unlink.svg": '''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#e24b59" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="m8 8-2-2M16 16l2 2M9 15l-1.5 1.5a3 3 0 0 1-4-4L7 9M15 9l1.5-1.5a3 3 0 0 1 4 4L17 15M9 12h6"/></svg>''',
        "menu-close.svg": '''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#e24b59" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M14 8V4H4v16h10v-4"/><path d="M10 12h10M17 9l3 3-3 3"/></svg>''',
    }
    for name, svg in menu_icons.items():
        (destination / name).write_text(svg, encoding="utf-8")
    shutil.copy2(logo_path, destination)


def add_bytes(archive: tarfile.TarFile, name: str, data: bytes, mode: int = 0o644) -> None:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.mtime = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    archive.addfile(info, io.BytesIO(data))


@contextmanager
def gzip_archive(path: Path):
    timestamp = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    with path.open("wb") as target, gzip.GzipFile(
        filename="", mode="wb", fileobj=target, mtime=timestamp
    ) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.GNU_FORMAT) as archive:
            yield archive


def create_control_archive(path: Path, installed_size: int) -> None:
    control = f"""Package: orbit-connect
Version: {VERSION}
Section: net
Priority: optional
Architecture: all
Installed-Size: {installed_size}
Maintainer: Orbit <noreply@orbit.local>
Depends: python3 (>= 3.10), python3-gi, python3-pyqt6, libqt6svg6, gir1.2-gtk-3.0, gir1.2-ayatanaappindicator3-0.1 | gir1.2-appindicator3-0.1, libsecret-tools, iproute2, pkexec | policykit-1, polkitd | policykit-1
Suggests: nftables, systemd
Description: Orbit Connect for Linux
 Показывает состояние подключения, конечный адрес и маршрут устройства через Orbit.
"""
    with gzip_archive(path) as archive:
        add_bytes(archive, "control", control.encode("utf-8"))


def populate_install_root(root: Path, assets: Path) -> None:
    library = root / "usr" / "lib" / "orbit-connect"
    share = root / "usr" / "share"
    binary = root / "usr" / "bin"
    copy_tree(ROOT / "orbit_connect", library / "orbit_connect")
    (library / "orbit_connect/egress_agent.py").chmod(0o755)
    units = root / "usr/lib/systemd/system"
    units.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / "packaging/orbit-connect-egress.service", units / "orbit-connect-egress.service")
    copy_tree(assets, share / "orbit-connect")
    binary.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "packaging" / "orbit-connect", binary / "orbit-connect")
    (binary / "orbit-connect").chmod(0o755)
    applications = share / "applications"
    applications.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "packaging" / "io.orbit.Connect.desktop", applications)
    autostart = root / "etc" / "xdg" / "autostart"
    autostart.mkdir(parents=True, exist_ok=True)
    shutil.copy2(
        ROOT / "packaging" / "io.orbit.Connect-autostart.desktop",
        autostart / "io.orbit.Connect.desktop",
    )
    icons = share / "icons" / "hicolor" / "scalable" / "apps"
    icons.mkdir(parents=True, exist_ok=True)
    shutil.copy2(assets / "orbit-menu-icon.svg", icons / "orbit-connect.svg")
    docs = share / "doc" / "orbit-connect"
    docs.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "README.md", docs / "README.md")


def add_path(archive: tarfile.TarFile, source: Path, target: str) -> None:
    archive.add(source, arcname=target, recursive=True, filter=normalize_tar_info)


def normalize_tar_info(info: tarfile.TarInfo) -> tarfile.TarInfo:
    info.mode = 0o755 if info.isdir() or info.mode & 0o100 else 0o644
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    return info


def build_deb(work: Path, assets: Path) -> Path:
    root = work / "deb-root"
    populate_install_root(root, assets)

    data_archive = work / "data.tar.gz"
    with gzip_archive(data_archive) as archive:
        for child in sorted(root.iterdir()):
            add_path(archive, child, child.name)
    installed_size = max(1, sum(item.stat().st_size for item in root.rglob("*") if item.is_file()) // 1024)
    control_archive = work / "control.tar.gz"
    create_control_archive(control_archive, installed_size)
    debian_binary = work / "debian-binary"
    debian_binary.write_text("2.0\n", encoding="ascii")

    destination = OUTPUT / f"{PACKAGE_NAME}.deb"
    # Debian uses three short ar members. Avoid BSD/GNU filename extensions.
    with destination.open("wb") as target:
        target.write(b"!<arch>\n")
        for member in (debian_binary, control_archive, data_archive):
            size = member.stat().st_size
            header = f"{member.name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{size:<10}`\n"
            target.write(header.encode("ascii"))
            with member.open("rb") as source:
                shutil.copyfileobj(source, target)
            if size % 2:
                target.write(b"\n")
    return destination


def build_arch_package(work: Path, assets: Path) -> Path:
    root = work / "arch-root"
    populate_install_root(root, assets)
    installed_size = sum(
        item.stat().st_size for item in root.rglob("*") if item.is_file()
    )
    package_info = f"""pkgname = orbit-connect
pkgbase = orbit-connect
pkgver = {VERSION}-1
pkgdesc = Состояние подключения устройства через Orbit
url = https://github.com/mas-plansis/orbit-connect
builddate = {int(os.environ.get('SOURCE_DATE_EPOCH', '0'))}
packager = Orbit
size = {installed_size}
arch = any
license = LicenseRef-Orbit
depend = python>=3.10
depend = python-gobject
depend = python-pyqt6
depend = qt6-svg
depend = gtk3
depend = libayatana-appindicator
depend = libsecret
depend = iproute2
depend = polkit
optdepend = nftables: trusted exit protection
optdepend = systemd: trusted exit protection
"""
    (root / ".PKGINFO").write_text(package_info, encoding="utf-8")

    raw_archive = work / "orbit-connect-arch.tar"
    with tarfile.open(raw_archive, "w", format=tarfile.GNU_FORMAT) as archive:
        add_path(archive, root / ".PKGINFO", ".PKGINFO")
        for child in sorted(root.iterdir()):
            if child.name == ".PKGINFO":
                continue
            add_path(archive, child, child.name)

    destination = OUTPUT / f"{PACKAGE_NAME}.pkg.tar.zst"
    subprocess.run(
        ["zstd", "-q", "-19", "-f", str(raw_archive), "-o", str(destination)],
        check=True,
    )
    return destination


def build_portable(work: Path, assets: Path) -> Path:
    root = work / "portable" / "OrbitConnect"
    copy_tree(ROOT / "orbit_connect", root / "lib" / "orbit_connect")
    copy_tree(assets, root / "lib" / "orbit_connect" / "assets")
    shutil.copy2(ROOT / "packaging" / "orbit-connect-portable", root / "orbit-connect")
    (root / "orbit-connect").chmod(0o755)
    shutil.copy2(ROOT / "packaging" / "PORTABLE-README.txt", root / "README.txt")
    destination = OUTPUT / f"{PACKAGE_NAME}.tar.gz"
    with gzip_archive(destination) as archive:
        add_path(archive, root, "OrbitConnect")
    return destination


def main() -> None:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", VERSION):
        raise ValueError("Invalid Linux version")
    if OUTPUT.resolve() != OUTPUT or any(item.is_symlink() for item in ROOT.rglob("*")):
        raise ValueError("Unexpected symlink in packaging paths")
    version_line = f'__version__ = "{VERSION}"'
    if version_line not in (ROOT / "orbit_connect/__init__.py").read_text().splitlines():
        raise ValueError("Linux version mismatch")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for name in (PACKAGE_NAME + ".deb", PACKAGE_NAME + ".pkg.tar.zst", PACKAGE_NAME + ".tar.gz", "SHA256SUMS"):
        path = OUTPUT / name
        if path.is_symlink() or (path.exists() and (not path.is_file() or path.stat().st_nlink != 1)):
            raise ValueError("Unsafe output path")
    with tempfile.TemporaryDirectory(prefix="orbit-connect-linux-") as temporary:
        work = Path(temporary)
        assets = work / "assets"
        make_status_icons(assets)
        deb = build_deb(work, assets)
        arch = build_arch_package(work, assets)
        portable = build_portable(work, assets)
    checksums = "".join(
        f"{hashlib.sha256(package.read_bytes()).hexdigest()}  {package.name}\n"
        for package in (deb, arch, portable)
    )
    (OUTPUT / "SHA256SUMS").write_text(checksums, encoding="utf-8")
    print(deb)
    print(arch)
    print(portable)


if __name__ == "__main__":
    main()
