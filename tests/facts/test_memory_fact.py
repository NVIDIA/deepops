#!/usr/bin/env python3
"""memory.fact regressions; run with any Python 3.

The fact script runs against fixture copies of /proc/meminfo. Nothing on
the host is read or changed.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(os.environ.get("DEEPOPS_TEST_ROOT", Path(__file__).resolve().parents[2]))
SCRIPT = (ROOT / "roles/facts/files/memory.fact").read_text()


def total_mb(meminfo):
    with tempfile.NamedTemporaryFile("w", suffix=".meminfo") as fixture:
        fixture.write(meminfo)
        fixture.flush()
        script = SCRIPT.replace("/proc/meminfo", fixture.name)
        out = subprocess.run(["bash", "-c", script], check=True,
                             capture_output=True, text=True).stdout
    return json.loads(out)["total_mb"]


def meminfo(total_kb, hugetlb_kb=None, pages=0, pagesize_kb=2048):
    lines = [f"MemTotal:       {total_kb} kB",
             "MemFree:        1024 kB",
             f"HugePages_Total: {pages}",
             f"Hugepagesize:   {pagesize_kb} kB"]
    if hugetlb_kb is not None:
        lines.append(f"Hugetlb:        {hugetlb_kb} kB")
    return "\n".join(lines) + "\n"


class MemoryFact(unittest.TestCase):
    def test_no_huge_pages(self):
        self.assertEqual(total_mb(meminfo(16 * 1024 * 1024, hugetlb_kb=0)), int(16 * 1024 * 0.95))

    def test_huge_page_pool_is_left_out(self):
        # 72 HGX B300 nodes booted with hugepages=3600 (1 GiB pages):
        # free -m total 4,128,263 MiB, of which 3,686,400 MiB is the pool.
        info = meminfo(4128263 * 1024, hugetlb_kb=3600 * 1024 * 1024,
                       pages=3600, pagesize_kb=1024 * 1024)
        self.assertEqual(total_mb(info), int((4128263 - 3686400) * 0.95))

    def test_pool_of_a_non_default_page_size_is_left_out(self):
        # 1 GiB pages reserved while the default page size is 2 MiB:
        # HugePages_Total covers the default size only, Hugetlb covers both.
        info = meminfo(64 * 1024 * 1024, hugetlb_kb=8 * 1024 * 1024, pages=0)
        self.assertEqual(total_mb(info), int((64 - 8) * 1024 * 0.95))

    def test_kernels_without_hugetlb_use_the_default_page_size(self):
        info = meminfo(64 * 1024 * 1024, pages=4, pagesize_kb=1024 * 1024)
        self.assertEqual(total_mb(info), int((64 - 4) * 1024 * 0.95))


if __name__ == "__main__":
    unittest.main()
