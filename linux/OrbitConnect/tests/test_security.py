import io
import json
import subprocess
import unittest
from tempfile import TemporaryDirectory
from unittest.mock import patch

from orbit_connect.core import OrbitAPI, OrbitError, Settings, TokenStore, _NoRouterRedirect


class SecurityTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        with patch.dict("os.environ", XDG_CONFIG_HOME=directory.name):
            self.store = TokenStore(Settings())
        self.store.settings.directory.mkdir()

    def test_secret_store_unavailable(self):
        with patch("shutil.which", return_value=None), self.assertRaises(OrbitError):
            self.store.save("example")
        self.assertFalse(self.store.fallback_path.exists())

    def test_migrate_only_after_confirmation(self):
        file = self.store.fallback_path
        file.write_text("example")
        with patch("shutil.which", return_value=None), self.assertRaises(OrbitError):
            self.store.load()
        self.assertTrue(file.exists())
        with (patch("shutil.which", return_value="secret-tool"),
              patch("orbit_connect.core._run", return_value=""),
              patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0))):
            self.assertEqual(self.store.load(), "example")
        self.assertFalse(file.exists())

    def test_reject_redirect(self):
        with self.assertRaises(OrbitError):
            _NoRouterRedirect().redirect_request(None, None, 302, "", {}, "https://example.test/")

    def test_failed_unlink_is_reported(self):
        with patch("subprocess.run", side_effect=OSError), self.assertRaises(OrbitError):
            self.store.delete()

    def test_reject_mismatched_release(self):
        tag = "connect-linux-v0.1.15"
        base = f"https://github.com/mas-plansis/orbit-connect/releases/download/{tag}/"
        assets = [dict(name=name, browser_download_url=base + name)
                  for name in ("SHA256SUMS", "OrbitConnect_Linux_v0.1.15.deb")]
        release = dict(tag_name=tag, assets=assets)
        for override in (dict(assets=None), dict(assets=[None]), dict(draft=True),
                         dict(prerelease=True), dict(tag_name="connect-macos-v0.1.15")):
            data = json.dumps([{**release, **override}]).encode()
            with patch("urllib.request.urlopen", side_effect=[io.BytesIO(data), io.BytesIO(b"[]")]):
                self.assertIsNone(OrbitAPI("0.1.14").latest_update())
        data = json.dumps([release]).encode()
        with patch("urllib.request.urlopen", side_effect=[io.BytesIO(b"[]"), io.BytesIO(data)]):
            self.assertIsNone(OrbitAPI("0.1.14").latest_update())
