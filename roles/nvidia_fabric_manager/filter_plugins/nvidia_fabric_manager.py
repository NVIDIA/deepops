"""Filters for the nvidia_fabric_manager role.

Plain Python with no Ansible imports, so tests/nvidia-fabric-manager can call
them directly against recorded nvidia-smi output.
"""
import re

_GPU_HEADER = re.compile(r"^GPU ([0-9A-Fa-f]{4,8}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-9A-Fa-f])\s*$")
_ATTACHED = re.compile(r"^Attached GPUs\s*:\s*(\d+)\s*$")
_FIELD = re.compile(r"^\s*([^:]+?)\s*:\s*(.*?)\s*$")

# Fabric states that mean Fabric Manager is still bringing the fabric up.
_TRAINING_STATES = ("Not Started", "In Progress")


def _indent(line):
    return len(line) - len(line.lstrip(" "))


def _fabric_fields(block):
    """Return the direct fields of the Fabric section of one GPU block.

    Nested sections such as "Health" are skipped, so their keys cannot stand in
    for the State and Status of the fabric itself. Returns None when the block
    has no Fabric section.
    """
    for i, line in enumerate(block):
        if line.strip() != "Fabric":
            continue
        base = _indent(line)
        child = None
        fields = {}
        for sub in block[i + 1:]:
            if not sub.strip():
                continue
            indent = _indent(sub)
            if indent <= base:
                break
            if child is None:
                child = indent
            if indent != child:
                continue
            match = _FIELD.match(sub)
            if match:
                fields.setdefault(match.group(1), match.group(2))
        return fields
    return None


def _split_gpus(text):
    """Split "nvidia-smi -q" output into (attached count, [(bus id, lines)])."""
    attached = None
    gpus = []
    for line in (text or "").splitlines():
        match = _ATTACHED.match(line)
        if match:
            attached = int(match.group(1))
            continue
        match = _GPU_HEADER.match(line)
        if match:
            gpus.append((match.group(1), []))
        elif gpus:
            gpus[-1][1].append(line)
    return attached, gpus


def _gpu_verdict(bus_id, block):
    """Classify one GPU as ready, training or failed, with a short reason."""
    fields = _fabric_fields(block)
    if fields is None:
        return "failed", "%s: no Fabric section" % bus_id
    state = fields.get("State")
    status = fields.get("Status")
    if state is None or status is None:
        return "failed", "%s: Fabric State or Status missing" % bus_id
    if state == "Completed" and status == "Success":
        return "ready", "%s: %s / %s" % (bus_id, state, status)
    if state in _TRAINING_STATES:
        return "training", "%s: %s / %s" % (bus_id, state, status)
    return "failed", "%s: %s / %s" % (bus_id, state, status)


def nvidia_fm_fabric_state(text, rc=0):
    """Judge NVSwitch fabric readiness from "nvidia-smi -q" output.

    Every GPU that nvidia-smi reports must have its own Fabric section with
    State "Completed" and Status "Success". Returns a dict:

    ready     every attached GPU is Completed / Success
    final     waiting longer cannot change the answer (ready, or a GPU failed,
              lacks fabric data, or the GPU count does not add up)
    gpus      one "bus id: State / Status" line per GPU
    problems  why the fabric is not ready
    """
    result = {"ready": False, "final": False, "gpus": [], "problems": []}
    try:
        rc = int(rc)
    except (TypeError, ValueError):
        rc = -1
    if rc != 0:
        # nvidia-smi can fail while the driver settles; keep waiting.
        result["problems"].append("nvidia-smi -q exited with %s" % rc)
        return result

    attached, gpus = _split_gpus(text)
    if not gpus:
        result["final"] = True
        result["problems"].append("nvidia-smi -q reported no GPUs")
        return result
    if attached is not None and attached != len(gpus):
        result["final"] = True
        result["problems"].append(
            "nvidia-smi -q reports %d attached GPUs but %d GPU sections" % (attached, len(gpus)))

    verdicts = [_gpu_verdict(bus_id, block) for bus_id, block in gpus]
    result["gpus"] = [reason for _, reason in verdicts]
    result["problems"].extend(reason for verdict, reason in verdicts if verdict != "ready")
    training = any(verdict == "training" for verdict, _ in verdicts)
    failed = any(verdict == "failed" for verdict, _ in verdicts)

    result["ready"] = not result["problems"]
    result["final"] = result["ready"] or result["final"] or (failed and not training)
    return result


class FilterModule(object):
    def filters(self):
        return {
            "nvidia_fm_fabric_state": nvidia_fm_fabric_state,
        }
