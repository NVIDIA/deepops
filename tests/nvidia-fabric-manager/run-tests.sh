#!/usr/bin/env bash
# Offline tests for roles/nvidia_fabric_manager. Fake apt and systemd modules
# (library/) and a fake nvidia-smi (bin/) stand in for the host, so no GPU,
# root or package repository is needed. Needs ansible-playbook and python3.
# Run from anywhere: bash tests/nvidia-fabric-manager/run-tests.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
export PATH="$HERE/bin:$PATH"
export ANSIBLE_LIBRARY="$HERE/library"
export ANSIBLE_ROLES_PATH="$ROOT/roles"
export ANSIBLE_CONFIG="$ROOT/ansible.cfg"
export ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False
passed=0
failed=0
pass() { passed=$((passed + 1)); echo "ok   - $1"; }
bad()  { failed=$((failed + 1)); echo "FAIL - $1"; }

# Ubuntu archive layout: the branch-named packages, and a newer patch release
# of the same branch next to the one the running driver needs.
# libnvsdm and nvlsm come from the CUDA repository.
REPO='{
  "nvidia-fabricmanager-580": ["580.196.07-0ubuntu0.24.04.1", "580.95.05-0ubuntu0.24.04.1"],
  "libnvidia-nscq-580": ["580.196.07-0ubuntu0.24.04.1", "580.95.05-0ubuntu0.24.04.1"],
  "libnvsdm": ["580.196.07-1ubuntu1", "580.95.05-1ubuntu1"],
  "nvlsm": ["2025.10.11-1"]
}'
INSTALLED='{
  "nvidia-fabricmanager-580": "580.95.05-0ubuntu0.24.04.1",
  "libnvidia-nscq-580": "580.95.05-0ubuntu0.24.04.1"
}'

# host <driver version or "-">: a new fake host; "-" means no driver is loaded.
host() {
  STATE="$(mktemp -d)"
  export FAKE_STATE="$STATE"
  [ "$1" = "-" ] || printf '%s\n' "$1" > "$STATE/driver_version"
  printf '%s' "$REPO" > "$STATE/repo.json"
  echo '{}' > "$STATE/dpkg.json"
}
# converged: driver 580.95.05 loaded, matching packages installed, service up.
converged() {
  host 580.95.05
  printf '%s' "$INSTALLED" > "$STATE/dpkg.json"
  echo '{"active": true, "enabled": true}' > "$STATE/service.json"
}
run() { out="$(ansible-playbook -i localhost, "$HERE/site.yml" "$@" 2>&1)"; rc=$?; }
has() { printf '%s' "$out" | grep -qF -- "$1"; }
count() { grep -cF -- "$1" "$STATE/calls.log" 2>/dev/null || true; }

echo "# readiness: every GPU must report Completed / Success"
converged; FAKE_SMI=all-ready run
[ $rc -eq 0 ] && has "NVSwitch fabric is ready" && pass "all GPUs ready passes" || bad "all GPUs ready passes (rc=$rc)"

converged; FAKE_SMI=one-failed run
[ $rc -ne 0 ] && has "00000000:2A:00.0: Completed / Failure" && pass "one GPU Completed / Failure fails" || bad "one GPU Completed / Failure fails (rc=$rc)"
[ "$(count nvidia-smi)" = "1" ] && pass "a failed GPU stops the wait at once" || bad "a failed GPU stops the wait at once (probes=$(count nvidia-smi))"

converged; FAKE_SMI=second-na run
[ $rc -ne 0 ] && has "00000000:2A:00.0: N/A / N/A" && pass "one GPU N/A / N/A fails" || bad "one GPU N/A / N/A fails (rc=$rc)"

converged; FAKE_SMI=one-missing-fabric run
[ $rc -ne 0 ] && has "00000000:2A:00.0: no Fabric section" && pass "one GPU without fabric data fails" || bad "one GPU without fabric data fails (rc=$rc)"

converged; FAKE_SMI=missing-fabric run
[ $rc -ne 0 ] && has "no Fabric section" && pass "no fabric data at all fails" || bad "no fabric data at all fails (rc=$rc)"

converged; FAKE_SMI=count-mismatch run
[ $rc -ne 0 ] && has "2 attached GPUs but 1 GPU sections" && pass "a GPU missing from the report fails" || bad "a GPU missing from the report fails (rc=$rc)"

converged; FAKE_SMI=all-ready FAKE_SMI_RC=3 run
[ $rc -ne 0 ] && has "nvidia-smi -q exited with 3" && pass "nvidia-smi failure fails despite ready-looking output" || bad "nvidia-smi exit status checked (rc=$rc)"

converged; FAKE_SMI=training,all-ready run
[ $rc -eq 0 ] && [ "$(count nvidia-smi)" = "2" ] && pass "waits while training, then passes" || bad "waits while training, then passes (rc=$rc, probes=$(count nvidia-smi))"

converged; FAKE_SMI=training run
[ $rc -ne 0 ] && has "00000000:2A:00.0: In Progress / N/A" && [ "$(count nvidia-smi)" = "3" ] && pass "still training after all retries fails" || bad "still training after all retries fails (rc=$rc, probes=$(count nvidia-smi))"

echo "# check mode: read-only probes run, nothing is required before it exists"
host -; FAKE_SMI=not-started run --check
[ $rc -eq 0 ] && has "no NVIDIA driver is loaded yet" && pass "dry run on a new host without a driver passes" || bad "dry run on a new host without a driver passes (rc=$rc)"

host 580.95.05; FAKE_SMI=not-started run --check
[ $rc -eq 0 ] && has "Fabric Manager would be installed or started" && pass "dry run with packages to install passes" || bad "dry run with packages to install passes (rc=$rc)"
[ "$(count systemd)" = "0" ] && [ "$(count nvidia-smi)" = "0" ] && pass "dry run does not start or probe a service it has not installed" || bad "dry run does not start or probe (systemd=$(count systemd), probes=$(count nvidia-smi))"
[ "$(cat "$STATE/dpkg.json")" = "{}" ] && [ ! -e "$STATE/service.json" ] && pass "dry run changes nothing" || bad "dry run changes nothing"

host 580.95.05; FAKE_SMI=not-started run --check -e nvidia_fabric_manager_nvlink5=true
[ $rc -eq 0 ] && grep -q "^apt nvlsm libnvsdm=580\.95\.05" "$STATE/calls.log" && pass "NVLink 5 dry run asks for libnvsdm of the loaded driver" || bad "NVLink 5 dry run libnvsdm version (rc=$rc): $(grep libnvsdm "$STATE/calls.log")"

converged; FAKE_SMI=all-ready run --check
[ $rc -eq 0 ] && has "NVSwitch fabric is ready" && [ "$(count nvidia-smi)" = "1" ] && pass "dry run on a converged host checks the fabric" || bad "dry run on a converged host checks the fabric (rc=$rc, probes=$(count nvidia-smi))"

converged; FAKE_SMI=one-failed run --check
[ $rc -ne 0 ] && has "00000000:2A:00.0: Completed / Failure" && pass "dry run on a converged host reports a failed fabric" || bad "dry run on a converged host reports a failed fabric (rc=$rc)"

host 580.95.05; printf '%s' "$INSTALLED" > "$STATE/dpkg.json"; FAKE_SMI=not-started run --check
[ $rc -eq 0 ] && [ "$(count nvidia-smi)" = "0" ] && pass "dry run with the service still to start skips the fabric check" || bad "dry run with the service still to start (rc=$rc, probes=$(count nvidia-smi))"

host 580.95.05; FAKE_SMI=all-ready run
[ $rc -eq 0 ] && pass "real run on a new host installs, starts and checks" || bad "real run on a new host (rc=$rc)"

host "not-a-version"; run
[ $rc -ne 0 ] && has "Could not read the NVIDIA driver version" && pass "a malformed driver version is refused" || bad "a malformed driver version is refused (rc=$rc)"

host -; run
[ $rc -ne 0 ] && has "Could not read the NVIDIA driver version" && pass "a real run without a driver is refused" || bad "a real run without a driver is refused (rc=$rc)"

echo
echo "$passed passed, $failed failed"
[ $failed -eq 0 ]
