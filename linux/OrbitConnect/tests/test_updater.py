import hashlib
import io
import json
import unittest
import urllib.error
from unittest import mock
from pathlib import Path
from tempfile import TemporaryDirectory

from orbit_connect.core import OrbitAPI
from orbit_connect.updater import (
    UpdateError,
    _is_trusted_release_url,
    detect_install_kind,
    parse_checksum,
    sha256_file,
)


class UpdaterTests(unittest.TestCase):
    @staticmethod
    def _release_response(releases):
        return io.BytesIO(json.dumps(releases).encode("utf-8"))

    def test_checksum_is_selected_by_exact_filename(self):
        expected = "a" * 64
        content = f"{'b' * 64}  other.deb\n{expected}  OrbitConnect.deb\n"

        self.assertEqual(parse_checksum(content, "OrbitConnect.deb"), expected)

    def test_missing_checksum_is_rejected(self):
        with self.assertRaises(UpdateError):
            parse_checksum(f"{'a' * 64}  another.deb\n", "OrbitConnect.deb")

    def test_file_digest_matches_sha256(self):
        with TemporaryDirectory() as temporary:
            path = Path(temporary) / "package"
            path.write_bytes(b"orbit-connect")

            self.assertEqual(
                sha256_file(path),
                hashlib.sha256(b"orbit-connect").hexdigest(),
            )

    def test_debian_install_is_detected_from_package_database(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            marker = root / "var/lib/dpkg/info/orbit-connect.list"
            marker.parent.mkdir(parents=True)
            marker.write_text("/usr/bin/orbit-connect\n", encoding="utf-8")

            self.assertEqual(detect_install_kind(root), "deb")

    def test_arch_install_is_detected_from_package_database(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            marker = root / "var/lib/pacman/local/orbit-connect-0.1.10-1"
            marker.mkdir(parents=True)

            self.assertEqual(detect_install_kind(root), "arch")

    def test_release_selects_package_for_current_install_kind(self):
        releases = [
            {
                "tag_name": "connect-linux-v0.1.11",
                "assets": [
                    {
                        "name": "OrbitConnect_Linux_v0.1.11.deb",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.11/OrbitConnect_Linux_v0.1.11.deb",
                    },
                    {
                        "name": "OrbitConnect_Linux_v0.1.11.pkg.tar.zst",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.11/OrbitConnect_Linux_v0.1.11.pkg.tar.zst",
                    },
                    {
                        "name": "SHA256SUMS",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.11/SHA256SUMS",
                    },
                ]
            }
        ]
        responses = [self._release_response([]), self._release_response(releases)]

        with mock.patch("urllib.request.urlopen", side_effect=responses):
            update = OrbitAPI("0.1.10").latest_update("arch")

        self.assertIsNotNone(update)
        assert update is not None
        self.assertEqual(update.version, "0.1.11")
        self.assertEqual(update.package_kind, "arch")
        self.assertTrue(update.asset_name.endswith(".pkg.tar.zst"))

    def test_release_without_checksums_is_ignored(self):
        releases = [
            {
                "tag_name": "connect-linux-v0.1.11",
                "assets": [
                    {
                        "name": "OrbitConnect_Linux_v0.1.11.deb",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.11/OrbitConnect_Linux_v0.1.11.deb",
                    }
                ]
            }
        ]
        responses = [self._release_response([]), self._release_response(releases)]

        with mock.patch("urllib.request.urlopen", side_effect=responses):
            update = OrbitAPI("0.1.10").latest_update("deb")

        self.assertIsNone(update)

    def test_release_check_uses_legacy_repository_when_new_repository_fails(self):
        releases = [
            {
                "tag_name": "connect-linux-v0.1.15",
                "assets": [
                    {
                        "name": "OrbitConnect_Linux_v0.1.15.deb",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.15/OrbitConnect_Linux_v0.1.15.deb",
                    },
                    {
                        "name": "SHA256SUMS",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-linux-v0.1.15/SHA256SUMS",
                    },
                ]
            }
        ]

        def open_repository(request, timeout):
            del timeout
            if "/orbit-connect/" in request.full_url:
                raise urllib.error.URLError("not published yet")
            return self._release_response(releases)

        with mock.patch("urllib.request.urlopen", side_effect=open_repository):
            update = OrbitAPI("0.1.14").latest_update("deb")

        self.assertIsNotNone(update)
        assert update is not None
        self.assertEqual(update.version, "0.1.15")
        self.assertIn("/mas-plansis/orbit/releases/", update.download_url)

    def test_release_check_selects_newest_update_from_both_repositories(self):
        def release(repository, version):
            return [
                {
                    "tag_name": f"connect-linux-v{version}",
                    "assets": [
                        {
                            "name": f"OrbitConnect_Linux_v{version}.deb",
                            "browser_download_url": f"https://github.com/mas-plansis/{repository}/releases/download/connect-linux-v{version}/OrbitConnect_Linux_v{version}.deb",
                        },
                        {
                            "name": "SHA256SUMS",
                            "browser_download_url": f"https://github.com/mas-plansis/{repository}/releases/download/connect-linux-v{version}/SHA256SUMS",
                        },
                    ]
                }
            ]

        def open_repository(request, timeout):
            del timeout
            repository = "orbit-connect" if "/orbit-connect/" in request.full_url else "orbit"
            version = "0.1.16" if repository == "orbit-connect" else "0.1.15"
            return self._release_response(release(repository, version))

        with mock.patch("urllib.request.urlopen", side_effect=open_repository):
            update = OrbitAPI("0.1.14").latest_update("deb")

        self.assertIsNotNone(update)
        assert update is not None
        self.assertEqual(update.version, "0.1.16")
        self.assertIn("/mas-plansis/orbit-connect/releases/", update.download_url)

    def test_only_exact_release_repositories_are_trusted(self):
        for repository in ("orbit-connect", "orbit"):
            self.assertTrue(
                _is_trusted_release_url(
                    f"https://github.com/mas-plansis/{repository}/releases/download/v1/file.deb"
                )
            )
        for url in (
            "https://github.com/another/orbit-connect/releases/download/v1/file.deb",
            "https://github.com/mas-plansis/orbit-connect-malicious/releases/download/v1/file.deb",
            "https://github.com@evil.example/mas-plansis/orbit-connect/releases/download/v1/file.deb",
            "https://github.com/mas-plansis/orbit-connect/releases/download/v1/file.deb?redirect=1",
        ):
            self.assertFalse(_is_trusted_release_url(url))


if __name__ == "__main__":
    unittest.main()
