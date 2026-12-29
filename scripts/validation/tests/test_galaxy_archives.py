"""Offline tests for the collection bundle verifier."""

import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "airgap/verify_galaxy_collections.py"


class TestCollectionArchives(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.script = root / "scripts/airgap" / SCRIPT.name
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(SCRIPT, self.script)
        (root / "roles").mkdir()
        (root / "roles/requirements.yml").write_text(
            "collections:\n- name: example.tools\n  version: 1.2.3\n"
        )
        self.bundle = root / "bundle"
        self.bundle.mkdir()
        self.archive = self.bundle / "example-tools-1.2.3.tar.gz"
        self.archive.write_bytes(b"approved fixture")
        self.sums = root / "SHA256SUMS"
        self.record = self.checksum(self.archive)
        self.sums.write_text(self.record)

    @staticmethod
    def checksum(path):
        return f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"

    def verify(self, error=None):
        proc = subprocess.run(
            [sys.executable, self.script, self.bundle, self.sums],
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 1 if error else 0, proc.stderr)
        if error:
            self.assertIn(error, proc.stderr)

    def test_includes_verified_dependency(self):
        extra = self.bundle / "example-helper-1.0.0.tar.gz"
        extra.write_bytes(b"dependency")
        self.sums.write_text(self.record + self.checksum(extra))
        self.verify()

    def test_changed_archive(self):
        self.archive.write_bytes(b"changed fixture")
        self.verify("SHA-256 mismatch")

    def test_missing_pin_even_when_all_supplied_hashes_match(self):
        older = self.archive.rename(self.bundle / "example-tools-1.0.0.tar.gz")
        self.sums.write_text(self.checksum(older))
        self.verify("example-tools-1.2.3.tar.gz")

    def test_unlisted_archive(self):
        (self.bundle / "extra.tar.gz").touch()
        self.verify("unlisted archive")

    def test_missing_file_or_symlink(self):
        target = self.archive.rename(self.bundle.parent / "target")
        self.verify("regular file")
        self.archive.symlink_to(target)
        self.verify("regular file")

    def test_ambiguous_or_invalid_records(self):
        self.sums.write_text(self.record * 2)
        self.verify("duplicate checksum")
        self.sums.write_text(self.record.replace("example-", "../example-"))
        self.verify("archive basename")
