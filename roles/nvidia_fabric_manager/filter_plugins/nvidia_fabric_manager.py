"""Filters for the nvidia_fabric_manager role.

Plain Python with no Ansible imports, so tests/nvidia-fabric-manager can call
them directly against recorded nvidia-smi output.
"""
import re

_GPU_HEADER = re.compile(r"^GPU ([0-9A-Fa-f]{4,8}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-9A-Fa-f])\s*$")
_ATTACHED = re.compile(r"^Attached GPUs\s*:\s*(.*?)\s*$")
_COUNT = re.compile(r"^[0-9]+$")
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
    """Split "nvidia-smi -q" output into (attached, [(bus id, lines)]).

    attached is the "Attached GPUs" value as printed, or None without one.
    """
    attached = None
    gpus = []
    for line in (text or "").splitlines():
        match = _ATTACHED.match(line)
        if match:
            attached = match.group(1)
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

    nvidia-smi must report a positive "Attached GPUs" count and that many
    distinct GPUs, each with its own Fabric section with State "Completed" and
    Status "Success". Returns a dict:

    ready     every attached GPU is Completed / Success
    final     waiting longer cannot change the answer (ready, or a GPU failed
              or lacks fabric data, even while another GPU is still training,
              or the GPU count is missing or does not add up)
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

    raw, gpus = _split_gpus(text)
    if not gpus:
        result["final"] = True
        result["problems"].append("nvidia-smi -q reported no GPUs")
        return result
    # Without a positive count, one ready section could pass for every GPU.
    attached = int(raw) if raw is not None and _COUNT.match(raw) else 0
    if raw is None:
        result["problems"].append("nvidia-smi -q reports no Attached GPUs count")
    elif attached < 1:
        result["problems"].append("nvidia-smi -q reports %s attached GPUs, not a positive count" % raw)
    elif attached != len(gpus):
        result["problems"].append(
            "nvidia-smi -q reports %d attached GPUs but %d GPU sections" % (attached, len(gpus)))
    # Two sections for one bus ID must not count as two GPUs.
    seen = set()
    for bus_id, _ in gpus:
        if bus_id.upper() in seen:
            result["problems"].append("nvidia-smi -q lists GPU %s more than once" % bus_id)
        seen.add(bus_id.upper())
    result["final"] = bool(result["problems"])

    verdicts = [_gpu_verdict(bus_id, block) for bus_id, block in gpus]
    result["gpus"] = [reason for _, reason in verdicts]
    result["problems"].extend(reason for verdict, reason in verdicts if verdict != "ready")
    # A failed GPU stays failed while another one finishes training.
    failed = any(verdict == "failed" for verdict, _ in verdicts)

    result["ready"] = not result["problems"]
    result["final"] = result["ready"] or result["final"] or failed
    return result


def _upstream(version):
    """Upstream part of a Debian version: no epoch, no distribution revision."""
    if re.match(r"^[0-9]+:", version):
        version = version.split(":", 1)[1]
    return version.rsplit("-", 1)[0]


def _alternatives(entry):
    if isinstance(entry, str):
        return [entry]
    if isinstance(entry, (list, tuple)) and entry and all(isinstance(n, str) for n in entry):
        return list(entry)
    raise TypeError("each package entry must be a name or a list of names, got %r" % (entry,))


def nvidia_fm_match_packages(text, wanted, driver):
    """Pick the package version that matches the loaded driver exactly.

    text is what the role's probe prints, one line per known version:
    "installed <name> <version> <dpkg status>" and "candidate <name> <version>"
    (apt-cache madison order, newest first). wanted lists the packages; an
    entry can be a list of alternative names, tried in order.

    A version matches when its upstream part equals the driver version, so
    580.95.05 matches 580.95.05-0ubuntu0.24.04.1 and 580.95.05-1ubuntu1 but
    not 580.95.051 or 580.196.07. An installed match is kept even when no
    repository offers it any more. Returns one dict per entry with "spec"
    ("name=version", or "" when nothing matches) and "message".
    """
    driver = str(driver).strip()
    installed = {}
    offered = {}
    for line in (text or "").splitlines():
        parts = line.split()
        if len(parts) == 4 and parts[0] == "installed" and parts[3] == "installed":
            installed[parts[1]] = parts[2]
        elif len(parts) == 3 and parts[0] == "candidate":
            offered.setdefault(parts[1], []).append(parts[2])

    result = []
    for entry in wanted:
        names = _alternatives(entry)
        spec = ""
        kept = False
        for name in names:
            version = installed.get(name)
            if version and _upstream(version) == driver:
                spec, kept = "%s=%s" % (name, version), True
                break
        for name in names:
            if spec:
                break
            for version in offered.get(name, []):
                if _upstream(version) == driver:
                    spec = "%s=%s" % (name, version)
                    break
        seen = []
        for name in names:
            versions = ([installed[name]] if name in installed else []) + offered.get(name, [])
            for version in versions:
                if "%s %s" % (name, version) not in seen:
                    seen.append("%s %s" % (name, version))
        message = "" if spec else "no %s package matches driver %s (found: %s)" % (
            " or ".join(names), driver, ", ".join(seen) or "none")
        result.append({"names": names, "spec": spec, "installed": kept, "message": message})
    return result


class FilterModule(object):
    def filters(self):
        return {
            "nvidia_fm_fabric_state": nvidia_fm_fabric_state,
            "nvidia_fm_match_packages": nvidia_fm_match_packages,
        }
