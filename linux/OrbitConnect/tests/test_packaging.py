import hashlib
import io
import runpy
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from orbit_connect import __version__
from orbit_connect.updater import _validate_arch, _validate_deb, _validate_portable


ROOT = Path(__file__).resolve().parents[1]


def deb_members(package):
    members = {}
    with package.open("rb") as source:
        if source.read(8) != b"!<arch>\n":
            raise ValueError("Invalid archive")
        while header := source.read(60):
            name = header[:16].decode().strip()
            size = int(header[48:58])
            members[name] = source.read(size)
            if size % 2:
                source.read(1)
    return members


class PackagingTests(unittest.TestCase):
    def test_build_context(self):
        module = runpy.run_path(str(ROOT / "build-packages.py"))
        self.assertEqual(module["OUTPUT"], ROOT.parents[1] / "build/linux")
        self.assertEqual(module["VERSION"], __version__)

    @unittest.skipUnless(shutil.which("zstd"), "requires zstd")
    def test_build_and_validate_packages(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary).resolve()
            main = runpy.run_path(str(ROOT / "build-packages.py"))["main"]
            with patch.dict(main.__globals__, OUTPUT=output), redirect_stdout(io.StringIO()):
                main()
            prefix = f"OrbitConnect_Linux_v{__version__}"
            deb = output / (prefix + ".deb")
            arch = output / (prefix + ".pkg.tar.zst")
            portable = output / (prefix + ".tar.gz")
            sums = (output / "SHA256SUMS").read_text().splitlines()
            self.assertEqual(len(sums), 3)
            with patch.dict(main.__globals__, OUTPUT=output), redirect_stdout(io.StringIO()):
                main()
            self.assertEqual((output / "SHA256SUMS").read_text().splitlines(), sums)
            for package in (deb, arch, portable):
                digest = hashlib.sha256(package.read_bytes()).hexdigest()
                self.assertIn(f"{digest}  {package.name}", sums)
            _validate_portable(portable, __version__)
            if shutil.which("dpkg-deb"):
                _validate_deb(deb, __version__)
            if shutil.which("pacman"):
                _validate_arch(arch, __version__)
            members = deb_members(deb)
            self.assertEqual(list(members), ["debian-binary", "control.tar.gz", "data.tar.gz"])
            self.assertEqual(members["debian-binary"], b"2.0\n")
            raw = subprocess.check_output(["zstd", "-dc", str(arch)])
            for contents in (members["data.tar.gz"], raw):
                with tarfile.open(fileobj=io.BytesIO(contents)) as archive:
                    names = archive.getnames()
                    self.assertFalse(any("__pycache__" in item or ".pyc" in item for item in names))
                    library = "usr/lib/orbit-connect/orbit_connect/"
                    for item in (ROOT / "orbit_connect").glob("*.py"):
                        self.assertIn(library + item.name, names)
                    for name in (library + "egress_agent.py", "usr/bin/orbit-connect"):
                        member = archive.getmember(name)
                        self.assertEqual(member.mode, 0o755)
                        self.assertEqual(member.uid, 0)
                    self.assertIn("usr/share/orbit-connect/orbit-menu-icon.svg", names)
                    if contents is raw:
                        metadata = archive.extractfile(".PKGINFO").read().decode()
                        self.assertIn(f"pkgver = {__version__}-1\n", metadata)
