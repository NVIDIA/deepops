"""Exercise the doctor's Galaxy check without a registry or live inventory."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


DOCTOR = Path(__file__).resolve().parents[1] / "deepops_doctor.py"


class TestGalaxyDependencies(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.role = self.root / "roles/galaxy/example.driver/meta/.galaxy_install_info"
        self.collection = self.root / "collections/ansible_collections/example/tools/MANIFEST.json"
        self.role.parent.mkdir(parents=True)
        self.collection.parent.mkdir(parents=True)
        self.requirements = self.root / "roles/requirements.yml"
        self.requirements.write_text(
            "roles:\n  - src: example.driver\n    version: v1.0.0\n"
            "collections:\n  - name: example.tools\n    version: 2.0.0\n"
        )
        for name in ("ansible.cfg", "config/inventory", "submodules/kubespray/cluster.yml"):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        (self.root / "playbooks").mkdir()
        for name in ("ansible", "ansible-playbook", "ansible-inventory"):
            path = self.root / name
            path.write_text('#!/bin/sh\necho \'{"all":{"hosts":["test"]}}\'\n')
            path.chmod(0o755)

    def run_doctor(self, expected):
        proc = subprocess.run(
            [sys.executable, str(DOCTOR), "--json"], cwd=self.root,
            env=dict(os.environ, PATH=str(self.root), DEEPOPS_CONFIG_DIR="config"),
            capture_output=True, text=True,
        )
        self.assertEqual(proc.returncode, 0 if expected else 1, proc.stdout + proc.stderr)
        result = json.loads(proc.stdout)
        self.assertEqual(result["ok"], expected)
        check = next(c for c in result["checks"] if c["name"] == "galaxy_dependencies_installed")
        self.assertEqual(check["ok"], expected)
        return check["detail"]

    def test_empty_role_directory_and_missing_collection(self):
        detail = self.run_doctor(False)
        self.assertIn("example.driver", detail)
        self.assertIn("example.tools", detail)

    def test_version_mismatch(self):
        self.role.write_text("version: v0.9.0\n")
        self.collection.write_text('{"collection_info": {"version": "1.5.0"}}')
        detail = self.run_doctor(False)
        for value in ("example.driver", "v1.0.0", "v0.9.0", "example.tools", "2.0.0", "1.5.0"):
            self.assertIn(value, detail)

    def test_matching_pins(self):
        self.role.write_text("version: v1.0.0\n")
        self.collection.write_text('{"collection_info": {"version": "2.0.0"}}')
        self.run_doctor(True)

    def test_missing_collection_with_installed_role(self):
        self.role.write_text("version: v1.0.0\n")
        detail = self.run_doctor(False)
        self.assertIn("example.tools", detail)
        self.assertNotIn("example.driver", detail)

    def test_bad_metadata(self):
        self.role.write_text("version: [")
        self.collection.write_text('{"collection_info": null}')
        detail = self.run_doctor(False)
        self.assertIn("example.driver", detail)
        self.assertIn("example.tools", detail)

    def test_invalid_requirements(self):
        for contents in ("roles: [", "roles: []\ncollections: []\n"):
            with self.subTest(contents=contents):
                self.requirements.write_text(contents)
                self.assertIn("requirements.yml", self.run_doctor(False))
