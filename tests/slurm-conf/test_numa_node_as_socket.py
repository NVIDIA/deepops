#!/usr/bin/env python3
"""Inert slurm.conf NUMA-as-socket regressions; run with Ansible's Python.

The role template is rendered in memory with fixture facts. No host is
contacted and nothing is written.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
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
FACT = ROOT / "roles/facts/files/topology.fact"
LSCPU = "Thread(s) per core:  1\nCore(s) per socket:  64\nSocket(s):           2\n"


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

    def test_option_given_as_a_string(self):
        # -e slurm_numa_node_as_socket=false passes the string "false".
        for value, enabled, expected in (("false", False, ("2", "64")), ("true", True, ("4", "32"))):
            with self.subTest(slurm_numa_node_as_socket=value):
                rendered = self.render(slurm_numa_node_as_socket=value)
                self.assertEqual("SlurmdParameters=numa_node_as_socket" in rendered, enabled)
                node = self.node(rendered)
                self.assertEqual((node["Sockets"], node["CoresPerSocket"]), expected)

    def test_smt2_numa_nodes_keep_every_cpu(self):
        topology = {**TOPOLOGY, "threads_per_core": "2", "logical_cpus": "256"}
        node = self.node(self.render(topology=topology, slurm_numa_node_as_socket=True))
        self.assertEqual((node["Sockets"], node["CoresPerSocket"], node["ThreadsPerCore"]),
                         ("4", "32", "2"))
        self.assertEqual(int(node["Sockets"]) * int(node["CoresPerSocket"])
                         * int(node["ThreadsPerCore"]), int(node["CPUs"]))

    def test_cores_not_divisible_by_numa_nodes_fails(self):
        # 16 cores over 3 NUMA nodes would give Sockets=3 CoresPerSocket=5,
        # dropping a core while CPUs still counts all 32 threads.
        topology = {"sockets": "2", "cores_per_socket": "8", "threads_per_core": "2",
                    "logical_cpus": "32", "numa_nodes": "3"}
        with self.assertRaisesRegex(AnsibleError, "16 cores of node01 do not divide evenly over its 3 NUMA nodes"):
            self.render(topology=topology, slurm_numa_node_as_socket=True)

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


class TopologyFact(unittest.TestCase):
    def numa_nodes(self, summary, nodes):
        """Run the fact with stubs: lscpu prints summary, or nodes for --parse=NODE."""
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp)
            (stubs / "summary").write_text(summary)
            (stubs / "parse").write_text("# Node\n" + "".join(f"{node}\n" for node in nodes))
            (stubs / "lscpu").write_text('#!/bin/sh\nd=$(dirname "$0")\n'
                                         '[ "$1" = --parse=NODE ] && exec cat "$d/parse"\n'
                                         'exec cat "$d/summary"\n')
            (stubs / "lspci").write_text("#!/bin/sh\n")
            for stub in ("lscpu", "lspci"):
                (stubs / stub).chmod(0o755)
            env = {**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}"}
            result = subprocess.run(["bash", str(FACT)], env=env, capture_output=True,
                                    text=True, check=True)
        return json.loads(result.stdout)["cpu_topology"]["numa_nodes"]

    def test_counts_the_numa_nodes_that_hold_cpus(self):
        # The summary also counts a NUMA node without CPUs (memory only, such
        # as CXL memory), which slurmd does not count as a socket.
        summary = LSCPU + "NUMA node(s):        5\n"
        nodes = [node for node in "0123" for _ in range(32)]
        self.assertEqual(self.numa_nodes(summary, nodes), "4")

    def test_no_numa_node_reported_gives_zero(self):
        self.assertEqual(self.numa_nodes(LSCPU, [""] * 128), "0")


if __name__ == "__main__":
    unittest.main()
