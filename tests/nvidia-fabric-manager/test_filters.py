"""Unit tests for the nvidia_fabric_manager filters.

Run: python3 -m unittest discover -s tests/nvidia-fabric-manager -v
"""
import importlib.util
import os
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


if __name__ == "__main__":
    unittest.main()
