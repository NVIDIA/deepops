#!/usr/bin/env python3
"""Inert slurm.conf health check regressions; run with Ansible's Python.

The role template is rendered in memory with fixture facts. No host is
contacted and nothing is written.
"""
import os
from pathlib import Path
import unittest

from ansible.parsing.dataloader import DataLoader
from ansible.template import Templar
import yaml

ROOT = Path(os.environ.get("DEEPOPS_TEST_ROOT", Path(__file__).resolve().parents[2]))
ROLE = ROOT / "roles/slurm"
DEFAULTS = yaml.safe_load((ROLE / "defaults/main.yml").read_text())
TEMPLATE = (ROLE / "templates" / DEFAULTS["slurm_conf_template"]).read_text()
FACTS = {"ansible_local": {
    "memory": {"total_mb": 1000},
    "topology": {"cpu_topology": {"sockets": "1", "cores_per_socket": "4",
                                  "threads_per_core": "2", "logical_cpus": "8"},
                 "gpu_topology": ["0-7"]}}}


class HealthCheck(unittest.TestCase):
    def render(self, **overrides):
        variables = {**DEFAULTS,
                     "groups": {"slurm-master": ["login01"], "slurm-node": ["node01"]},
                     "hostvars": {"node01": FACTS}, **overrides}
        return Templar(loader=DataLoader(), variables=variables).template(TEMPLATE)

    def test_program_is_configured(self):
        # config.example/group_vars/slurm-cluster.yml sets it to /usr/sbin/nhc.
        rendered = self.render(slurm_health_check_program="/usr/sbin/nhc")
        self.assertIn("\nHealthCheckProgram=/usr/sbin/nhc\n", rendered)
        self.assertIn("\nHealthCheckInterval=", rendered)

    def test_empty_program_leaves_the_health_check_out(self):
        self.assertNotIn("HealthCheck", self.render(slurm_health_check_program=""))

    def test_undefined_program_leaves_the_health_check_out(self):
        self.assertNotIn("HealthCheck", self.render())

    def test_null_program_leaves_the_health_check_out(self):
        # An override written as "slurm_health_check_program:" with no value.
        self.assertNotIn("HealthCheck", self.render(slurm_health_check_program=None))


if __name__ == "__main__":
    unittest.main()
