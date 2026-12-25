#!/usr/bin/env python3
"""Inert slurm.conf NUMA-as-socket regressions; run with Ansible's Python.

The role template is rendered in memory with fixture facts. No host is
contacted and nothing is written.
"""
import os
from pathlib import Path
import unittest

from ansible.errors import AnsibleError
from ansible.parsing.dataloader import DataLoader
from ansible.template import Templar
import yaml

ROOT = Path(os.environ.get("DEEPOPS_TEST_ROOT", Path(__file__).resolve().parents[2]))
ROLE = ROOT / "roles/slurm"
DEFAULTS = yaml.safe_load((ROLE / "defaults/main.yml").read_text())
TEMPLATE = (ROLE / "templates" / DEFAULTS["slurm_conf_template"]).read_text()
# An HGX B300 node: 2 sockets of 64 cores, 4 NUMA nodes of 32 cores.
TOPOLOGY = {"sockets": "2", "cores_per_socket": "64", "threads_per_core": "1",
            "logical_cpus": "128", "numa_nodes": "4"}


class NumaNodeAsSocket(unittest.TestCase):
    def render(self, topology=TOPOLOGY, **overrides):
        facts = {"ansible_local": {"memory": {"total_mb": 1000},
                                   "topology": {"cpu_topology": topology,
                                                "gpu_topology": ["0-31"] * 8}}}
        variables = {**DEFAULTS,
                     "groups": {"slurm-master": ["login01"], "slurm-node": ["node01"]},
                     "hostvars": {"node01": facts}, **overrides}
        return Templar(loader=DataLoader(), variables=variables).template(TEMPLATE)

    def node(self, rendered):
        lines = [line.strip() for line in rendered.splitlines() if line.strip().startswith("NodeName=")]
        self.assertEqual(len(lines), 1, rendered)
        return dict(field.split("=", 1) for field in lines[0].split())

    def test_default_keeps_the_lscpu_sockets(self):
        rendered = self.render()
        self.assertNotIn("SlurmdParameters", rendered)
        node = self.node(rendered)
        self.assertEqual((node["Sockets"], node["CoresPerSocket"], node["Procs"]), ("2", "64", "128"))

    def test_numa_nodes_become_sockets(self):
        rendered = self.render(slurm_numa_node_as_socket=True)
        self.assertIn("\nSlurmdParameters=numa_node_as_socket\n", rendered)
        node = self.node(rendered)
        # What "slurmd -C --parameters=numa_node_as_socket" reported on those nodes.
        self.assertEqual((node["Sockets"], node["CoresPerSocket"], node["Procs"]), ("4", "32", "128"))

    def test_fact_without_numa_nodes_keeps_the_lscpu_sockets(self):
        topology = {k: v for k, v in TOPOLOGY.items() if k != "numa_nodes"}
        node = self.node(self.render(topology=topology))
        self.assertEqual((node["Sockets"], node["CoresPerSocket"]), ("2", "64"))

    def test_node_without_numa_node_count_fails(self):
        # SlurmdParameters applies to every node, so physical sockets for
        # one node would not match what its slurmd reports.
        missing = {k: v for k, v in TOPOLOGY.items() if k != "numa_nodes"}
        for topology in (missing, {**TOPOLOGY, "numa_nodes": "0"}):
            with self.subTest(numa_nodes=topology.get("numa_nodes")):
                with self.assertRaisesRegex(AnsibleError, "fact of node01 has no NUMA node count"):
                    self.render(topology=topology, slurm_numa_node_as_socket=True)


if __name__ == "__main__":
    unittest.main()
