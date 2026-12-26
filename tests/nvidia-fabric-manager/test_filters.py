"""Unit tests for the nvidia_fabric_manager filters.

Run: python3 -m unittest discover -s tests/nvidia-fabric-manager -v
"""
import importlib.util
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))


def load_filters():
    path = os.path.join(ROOT, "roles/nvidia_fabric_manager/filter_plugins/nvidia_fabric_manager.py")
    spec = importlib.util.spec_from_file_location("nvidia_fabric_manager_filters", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


filters = load_filters()


def fixture(name):
    with open(os.path.join(HERE, "fixtures", name + ".txt")) as f:
        return f.read()


class TestFabricState(unittest.TestCase):
    def state(self, name, rc=0):
        return filters.nvidia_fm_fabric_state(fixture(name), rc)

    def test_all_ready(self):
        result = self.state("all-ready")
        self.assertTrue(result["ready"])
        self.assertTrue(result["final"])
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["gpus"], ["00000000:18:00.0: Completed / Success",
                                          "00000000:2A:00.0: Completed / Success"])

    def test_still_training_keeps_waiting(self):
        for name in ("training", "not-started"):
            result = self.state(name)
            self.assertFalse(result["ready"], name)
            self.assertFalse(result["final"], name)

    def test_one_failed_gpu(self):
        # The first GPU alone holds both "Completed" and "Success".
        result = self.state("one-failed")
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertEqual(result["problems"], ["00000000:2A:00.0: Completed / Failure"])

    def test_second_gpu_not_applicable(self):
        result = self.state("second-na")
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertEqual(result["problems"], ["00000000:2A:00.0: N/A / N/A"])

    def test_missing_fabric_data(self):
        for name in ("missing-fabric", "one-missing-fabric"):
            result = self.state(name)
            self.assertFalse(result["ready"], name)
            self.assertTrue(result["final"], name)
            self.assertIn("00000000:2A:00.0: no Fabric section", result["problems"], name)

    def test_gpu_count_must_match(self):
        result = self.state("count-mismatch")
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertIn("nvidia-smi -q reports 2 attached GPUs but 1 GPU sections", result["problems"])

    def test_attached_count_must_be_valid(self):
        # One ready GPU section must not pass for the whole host when the
        # count it is checked against is missing or not a number.
        for name, problem in (
                ("attached-missing", "nvidia-smi -q reports no Attached GPUs count"),
                ("attached-malformed", "nvidia-smi -q reports N/A attached GPUs, not a positive count")):
            result = self.state(name)
            self.assertFalse(result["ready"], name)
            self.assertTrue(result["final"], name)
            self.assertIn(problem, result["problems"], name)

    def test_attached_count_must_be_positive(self):
        text = re.sub(r"(?m)^(Attached GPUs\s*:\s*)2$", r"\g<1>0", fixture("count-mismatch"))
        result = filters.nvidia_fm_fabric_state(text, 0)
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertIn("nvidia-smi -q reports 0 attached GPUs, not a positive count", result["problems"])

    def test_gpu_ids_must_be_distinct(self):
        # Two sections for one bus ID must not stand in for two GPUs.
        result = self.state("duplicate-gpu")
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertIn("nvidia-smi -q lists GPU 00000000:18:00.0 more than once", result["problems"])

    def test_failed_gpu_ends_the_wait_while_another_trains(self):
        result = self.state("failed-while-training")
        self.assertFalse(result["ready"])
        self.assertTrue(result["final"])
        self.assertEqual(result["problems"], ["00000000:18:00.0: In Progress / N/A",
                                              "00000000:2A:00.0: Completed / Failure"])

    def test_nvidia_smi_exit_status(self):
        for rc in (1, "3", None):
            result = self.state("all-ready", rc)
            self.assertFalse(result["ready"], rc)
            self.assertFalse(result["final"], rc)

    def test_no_output(self):
        for text in ("", None, "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver."):
            result = filters.nvidia_fm_fabric_state(text, 0)
            self.assertFalse(result["ready"])
            self.assertTrue(result["final"])

    def test_nested_fields_do_not_count(self):
        # State and Status inside a nested section are not the fabric's own.
        text = (
            "Attached GPUs                             : 1\n"
            "GPU 00000000:18:00.0\n"
            "    Fabric\n"
            "        Health\n"
            "            State                         : Completed\n"
            "            Status                        : Success\n"
            "    Serial Number                         : 1\n"
        )
        result = filters.nvidia_fm_fabric_state(text, 0)
        self.assertFalse(result["ready"])
        self.assertEqual(result["problems"], ["00000000:18:00.0: Fabric State or Status missing"])



class TestMatchPackages(unittest.TestCase):
    WANTED = [["nvidia-fabricmanager-580", "nvidia-fabricmanager"],
              ["libnvidia-nscq-580", "libnvidia-nscq"]]

    def match(self, lines, driver="580.95.05", wanted=None):
        return filters.nvidia_fm_match_packages("\n".join(lines), wanted or self.WANTED, driver)

    def test_newer_candidate_is_not_picked(self):
        result = self.match([
            "candidate nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1",
            "candidate nvidia-fabricmanager-580 580.95.05-0ubuntu0.24.04.1",
            "candidate libnvidia-nscq-580 580.196.07-0ubuntu0.24.04.1",
            "candidate libnvidia-nscq-580 580.95.05-0ubuntu0.24.04.1",
        ])
        self.assertEqual([r["spec"] for r in result],
                         ["nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1",
                          "libnvidia-nscq-580=580.95.05-0ubuntu0.24.04.1"])

    def test_installed_match_is_kept_without_a_candidate(self):
        result = self.match([
            "installed nvidia-fabricmanager-580 580.95.05-0ubuntu0.24.04.1 installed",
            "candidate nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1",
            "installed libnvidia-nscq-580 580.95.05-0ubuntu0.24.04.1 installed",
        ])
        self.assertEqual([r["spec"] for r in result],
                         ["nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1",
                          "libnvidia-nscq-580=580.95.05-0ubuntu0.24.04.1"])
        self.assertTrue(all(r["installed"] for r in result))

    def test_installed_mismatch_is_replaced(self):
        result = self.match([
            "installed nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1 installed",
            "candidate nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1",
            "candidate nvidia-fabricmanager-580 580.95.05-0ubuntu0.24.04.1",
        ], wanted=[self.WANTED[0]])
        self.assertEqual(result[0]["spec"], "nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1")
        self.assertFalse(result[0]["installed"])

    def test_removed_package_does_not_count(self):
        result = self.match(["installed nvidia-fabricmanager-580 580.95.05-0ubuntu0.24.04.1 config-files"],
                            wanted=[self.WANTED[0]])
        self.assertEqual(result[0]["spec"], "")

    def test_version_boundary(self):
        wanted = [["libnvsdm-610", "libnvsdm"]]
        result = self.match(["candidate libnvsdm 610.57.041-1ubuntu1", "candidate libnvsdm 610.57.04-1ubuntu1"],
                            driver="610.57.04", wanted=wanted)
        self.assertEqual(result[0]["spec"], "libnvsdm=610.57.04-1ubuntu1")
        result = self.match(["candidate libnvsdm 610.57.041-1ubuntu1", "candidate libnvsdm 610.57.0-1ubuntu1",
                             "candidate libnvsdm 610.43.02-1ubuntu1"], driver="610.57.04", wanted=wanted)
        self.assertEqual(result[0]["spec"], "")
        self.assertIn("610.57.041-1ubuntu1", result[0]["message"])

    def test_alternative_names_in_order(self):
        result = self.match([
            "candidate nvidia-fabricmanager 580.95.05-1ubuntu1",
            "candidate nvidia-fabricmanager-580 580.95.05-0ubuntu0.24.04.1",
        ], wanted=[self.WANTED[0]])
        self.assertEqual(result[0]["spec"], "nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1")
        result = self.match(["candidate nvidia-fabricmanager 580.95.05-1ubuntu1"], wanted=[self.WANTED[0]])
        self.assertEqual(result[0]["spec"], "nvidia-fabricmanager=580.95.05-1ubuntu1")

    def test_epoch_and_plain_name(self):
        result = self.match(["candidate libnvsdm 1:580.95.05-1"], wanted=["libnvsdm"])
        self.assertEqual(result[0]["spec"], "libnvsdm=1:580.95.05-1")

    def test_no_match_message(self):
        result = self.match(["candidate nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1"], wanted=[self.WANTED[0]])
        self.assertEqual(result[0]["message"],
                         "no nvidia-fabricmanager-580 or nvidia-fabricmanager package matches driver 580.95.05 "
                         "(found: nvidia-fabricmanager-580 580.196.07-0ubuntu0.24.04.1)")
        result = self.match([], wanted=[self.WANTED[0]])
        self.assertTrue(result[0]["message"].endswith("(found: none)"))

    def test_bad_entry(self):
        with self.assertRaises(TypeError):
            self.match([], wanted=[5])


if __name__ == "__main__":
    unittest.main()
