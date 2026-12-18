import hashlib
import io
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from orbit_connect import updater
from orbit_connect.core import ConnectUpdate
from orbit_connect.updater import LinuxUpdater, UpdateError, is_trusted_update


def release(repository="orbit-connect"):
    base = f"https://github.com/mas-plansis/{repository}/releases/download/connect-linux-v1.2.3/"
    name = "OrbitConnect_Linux_v1.2.3.tar.gz"
    return ConnectUpdate("1.2.3", base + name, base + "SHA256SUMS", name, "portable")


def portable(extra=None):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w:gz") as archive:
        for name, content in (
            ("orbit-connect", b"#!/usr/bin/python3\n"),
            ("lib/orbit_connect/__init__.py", b'__version__ = "1.2.3"\n'),
            ("lib/orbit_connect/app.py", b"pass\n"),
        ):
            member = tarfile.TarInfo("OrbitConnect/" + name)
            member.size = len(content)
            member.mode = 0o755
            archive.addfile(member, io.BytesIO(content))
        if extra:
            archive.addfile(extra)
    return raw.getvalue()


PORTABLE = portable()


def download(url, destination, limit):
    package = PORTABLE
    if url.endswith("/SHA256SUMS"):
        digest = hashlib.sha256(package).hexdigest()
        destination.write_text(f"{digest}  {release().asset_name}\n")
    else:
        destination.write_bytes(package)


class PackageUpdateTests(unittest.TestCase):
    def test_channel_tag_and_filename_must_match(self):
        for repo in ("orbit", "orbit-connect"):
            asset = release(repo)
            self.assertTrue(is_trusted_update(asset))
            for invalid in (
                replace(asset, checksum_url=asset.download_url),
                replace(asset, asset_name="../package"),
                replace(asset, version="1.2.2"),
                replace(asset, package_kind="deb"),
                replace(asset, download_url=asset.download_url + "?ref=other"),
            ):
                self.assertFalse(is_trusted_update(invalid))
        self.assertFalse(is_trusted_update(replace(release(), checksum_url=release("orbit").checksum_url)))

    def test_invalid_archive_entries(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "bundle.tar.gz"
            for name, kind in (
                ("OrbitConnect/../other", tarfile.REGTYPE),
                ("OrbitConnect/orbit-connect", tarfile.REGTYPE),
                ("OrbitConnect/fifo", tarfile.FIFOTYPE),
                ("OrbitConnect/link", tarfile.SYMTYPE),
                ("/absolute", tarfile.REGTYPE),
            ):
                extra = tarfile.TarInfo(name)
                extra.type = kind
                archive.write_bytes(portable(extra))
                with self.assertRaises(UpdateError):
                    updater._validate_portable(archive, "1.2.3")
            archive.write_bytes(portable())
            with self.assertRaises(UpdateError):
                updater._validate_portable(archive, "1.2.4")

    def test_deb_identity_and_architecture(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "package.deb"
            path.write_bytes(b"!<arch>\n")
            with patch.object(updater.shutil, "which", return_value="/usr/bin/dpkg-deb"), \
                    patch.object(subprocess, "run") as run:
                run.return_value.returncode = 0
                run.return_value.stdout = "orbit-connect\n1.2.3\nall\n"
                updater._validate_deb(path, "1.2.3")
                self.assertIn("--show", run.call_args.args[0])
                for field in ("other\n1.2.3\nall", "orbit-connect\n1.2.2\nall", "orbit-connect\n1.2.3\narm64"):
                    run.return_value.stdout = field
                    with self.assertRaises(UpdateError):
                        updater._validate_deb(path, "1.2.3")

    def test_system_installation_requires_confirmed_version(self):
        for kind, expected in (("arch", "orbit-connect 1.2.3-1"), ("deb", "install ok installed 1.2.3")):
            installer = LinuxUpdater(kind)
            with patch.object(subprocess, "run") as run:
                run.return_value.returncode = 0
                run.return_value.stdout = expected + "\n"
                installer._confirm_install("1.2.3")
                with self.assertRaises(UpdateError):
                    installer._confirm_install("1.2.4")

    def test_polkit_is_requested_for_native_upgrades(self):
        for kind, tool in (("deb", "apt-get"), ("arch", "pacman")):
            with patch.object(os, "geteuid", return_value=1000), patch.object(
                updater.shutil, "which", side_effect=lambda name, path: "/usr/bin/" + name
            ):
                command = LinuxUpdater(kind)._install_command(Path("/tmp/example"))
                self.assertEqual(command[:2], ["/usr/bin/pkexec", "/usr/bin/" + tool])

    def test_redirect_is_limited_to_github_assets(self):
        for url in ("http://release-assets.githubusercontent.com/file", "https://example.org/file"):
            with self.assertRaises(UpdateError):
                updater._AssetRedirect().redirect_request(None, None, 302, "", {}, url)

    def test_install_requires_verified_unchanged_files(self):
        installer = LinuxUpdater("portable")
        with patch.object(updater, "_download", side_effect=download):
            path = installer.download_and_verify(release())
            path.write_bytes(b"changed")
            with self.assertRaises(UpdateError):
                installer.install(path)
            self.assertFalse(path.parent.exists())
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "unverified"
            path.touch()
            with self.assertRaises(UpdateError):
                installer.install(path)
            self.assertTrue(path.exists())

    @unittest.skipUnless(sys.platform == "linux", "requires Linux renameat2")
    def test_portable_exchange_preserves_previous_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "OrbitConnect"
            module = root / "lib/orbit_connect"
            module.mkdir(parents=True)
            (module / "__init__.py").write_text("old")
            launcher = root / "orbit-connect"
            launcher.touch()
            with patch.object(sys, "argv", [str(launcher)]), patch.object(os, "geteuid", return_value=1000), \
                    patch.object(updater, "_download", side_effect=download):
                self.assertEqual(updater.detect_install_kind(), "portable")
                installer = LinuxUpdater()
                installer.install(installer.download_and_verify(release()))
            self.assertIn("1.2.3", (module / "__init__.py").read_text())
            backup = next(Path(temporary).glob("OrbitConnect-backup-*"))
            self.assertEqual((backup / "OrbitConnect/lib/orbit_connect/__init__.py").read_text(), "old")
