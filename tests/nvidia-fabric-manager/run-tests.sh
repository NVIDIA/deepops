#!/usr/bin/env bash
# Offline tests for roles/nvidia_fabric_manager and its playbook. Fake apt and
# systemd modules (library/), a fake nvidia-smi and other commands (bin/) and a
# stand-in for roles/facts (roles/) replace the host, so no GPU, root or
# package repository is needed. Needs ansible-playbook and python3.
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

converged; FAKE_SMI=attached-missing run
[ $rc -ne 0 ] && has "nvidia-smi -q reports no Attached GPUs count" && pass "one ready GPU without an attached GPU count fails" || bad "one ready GPU without an attached GPU count fails (rc=$rc)"

converged; FAKE_SMI=attached-malformed run
[ $rc -ne 0 ] && has "reports N/A attached GPUs, not a positive count" && pass "one ready GPU with a malformed attached GPU count fails" || bad "one ready GPU with a malformed attached GPU count fails (rc=$rc)"

converged; FAKE_SMI=duplicate-gpu run
[ $rc -ne 0 ] && has "lists GPU 00000000:18:00.0 more than once" && pass "the same GPU listed twice fails" || bad "the same GPU listed twice fails (rc=$rc)"

converged; FAKE_SMI=failed-while-training run
[ $rc -ne 0 ] && has "00000000:2A:00.0: Completed / Failure" && [ "$(count nvidia-smi)" = "1" ] && pass "a failed GPU stops the wait while another still trains" || bad "a failed GPU stops the wait while another still trains (rc=$rc, probes=$(count nvidia-smi))"

converged; FAKE_SMI=all-ready FAKE_SMI_RC=3 run
[ $rc -ne 0 ] && has "nvidia-smi -q exited with 3" && pass "nvidia-smi failure fails despite ready-looking output" || bad "nvidia-smi exit status checked (rc=$rc)"

converged; FAKE_SMI=training,all-ready run
[ $rc -eq 0 ] && [ "$(count nvidia-smi)" = "2" ] && pass "waits while training, then passes" || bad "waits while training, then passes (rc=$rc, probes=$(count nvidia-smi))"

converged; FAKE_SMI=training run
[ $rc -ne 0 ] && has "00000000:2A:00.0: In Progress / N/A" && [ "$(count nvidia-smi)" = "3" ] && pass "still training after all retries fails" || bad "still training after all retries fails (rc=$rc, probes=$(count nvidia-smi))"

echo "# readiness from an ssh session that cannot see the GPUs (Slurm login setup)"
converged; FAKE_SMI=all-ready FAKE_SSH_GUARD=1 run
[ $rc -eq 0 ] && has "NVSwitch fabric is ready" && [ "$(count systemd-run)" = "1" ] && pass "rerun from a session without the GPUs checks the fabric outside it" || bad "rerun from a session without the GPUs (rc=$rc, systemd-run=$(count systemd-run))"

converged; FAKE_SMI=one-failed FAKE_SSH_GUARD=1 run
[ $rc -ne 0 ] && has "00000000:2A:00.0: Completed / Failure" && pass "a failed GPU is still reported from a session without the GPUs" || bad "failed GPU from a session without the GPUs (rc=$rc)"

converged; FAKE_SMI=all-ready FAKE_SMI_RC=3 FAKE_SSH_GUARD=1 run
[ $rc -ne 0 ] && has "nvidia-smi -q exited with 3" && pass "the exit status of nvidia-smi survives the transient unit" || bad "exit status through the transient unit (rc=$rc)"

converged; FAKE_SMI=all-ready FAKE_SSH_GUARD=1 run --check
[ $rc -eq 0 ] && has "NVSwitch fabric is ready" && pass "dry run from a session without the GPUs checks the fabric" || bad "dry run from a session without the GPUs (rc=$rc)"

echo "# check mode: read-only probes run, nothing is required before it exists"
host -; FAKE_SMI=not-started run --check
[ $rc -eq 0 ] && has "no NVIDIA driver is loaded yet" && pass "dry run on a new host without a driver passes" || bad "dry run on a new host without a driver passes (rc=$rc)"

host 580.95.05; FAKE_SMI=not-started run --check
[ $rc -eq 0 ] && has "Fabric Manager would be installed or started" && pass "dry run with packages to install passes" || bad "dry run with packages to install passes (rc=$rc)"
[ "$(count systemd)" = "0" ] && [ "$(count nvidia-smi)" = "0" ] && pass "dry run does not start or probe a service it has not installed" || bad "dry run does not start or probe (systemd=$(count systemd), probes=$(count nvidia-smi))"
[ "$(cat "$STATE/dpkg.json")" = "{}" ] && [ ! -e "$STATE/service.json" ] && pass "dry run changes nothing" || bad "dry run changes nothing"

host 580.95.05; FAKE_SMI=not-started run --check -e nvidia_fabric_manager_nvlink5=true
[ $rc -eq 0 ] && grep -qE "libnvsdm=580\.95\.05-1ubuntu1( |$)" "$STATE/calls.log" && pass "NVLink 5 dry run asks for libnvsdm of the loaded driver" || bad "NVLink 5 dry run libnvsdm version (rc=$rc): $(grep libnvsdm "$STATE/calls.log")"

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

echo "# package versions: the full version of the loaded driver, nothing else"
installed_version() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "-"))' "$STATE/dpkg.json" "$1"; }
changed() { printf '%s' "$out" | awk '/PLAY RECAP/{f=1} f && /localhost/' | grep -o 'changed=[0-9]*' | cut -d= -f2; }

host 580.95.05; FAKE_SMI=all-ready run
[ $rc -eq 0 ] && [ "$(installed_version nvidia-fabricmanager-580)" = "580.95.05-0ubuntu0.24.04.1" ] && [ "$(installed_version libnvidia-nscq-580)" = "580.95.05-0ubuntu0.24.04.1" ] && pass "installs the loaded driver's version, not the newer candidate" || bad "installs the loaded driver's version (rc=$rc, fm=$(installed_version nvidia-fabricmanager-580), nscq=$(installed_version libnvidia-nscq-580))"

host 580.95.05; FAKE_SMI=all-ready run --check
grep -q "nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1 libnvidia-nscq-580=580.95.05-0ubuntu0.24.04.1 check=True" "$STATE/calls.log" && pass "dry run shows the exact versions it would install" || bad "dry run exact versions: $(grep '^apt' "$STATE/calls.log")"

converged; FAKE_SMI=all-ready run
[ $rc -eq 0 ] && [ "$(changed)" = "0" ] && pass "rerun with the matching packages installed changes nothing" || bad "converged rerun (rc=$rc, changed=$(changed))"

converged; printf '%s' '{"nvidia-fabricmanager-580": ["580.196.07-0ubuntu0.24.04.1"], "libnvidia-nscq-580": ["580.196.07-0ubuntu0.24.04.1"]}' > "$STATE/repo.json"; FAKE_SMI=all-ready run
[ $rc -eq 0 ] && [ "$(changed)" = "0" ] && [ "$(installed_version nvidia-fabricmanager-580)" = "580.95.05-0ubuntu0.24.04.1" ] && pass "rerun keeps matching packages the repository no longer offers" || bad "rerun after the repository moved on (rc=$rc, changed=$(changed), fm=$(installed_version nvidia-fabricmanager-580))"

host 580.95.05; printf '%s' '{"nvidia-fabricmanager-580": ["580.196.07-0ubuntu0.24.04.1"], "libnvidia-nscq-580": ["580.196.07-0ubuntu0.24.04.1"]}' > "$STATE/repo.json"; FAKE_SMI=all-ready run
[ $rc -ne 0 ] && has "no nvidia-fabricmanager-580 or nvidia-fabricmanager package matches driver 580.95.05" && pass "no matching version fails" || bad "no matching version fails (rc=$rc)"
[ "$(count systemd)" = "0" ] && [ "$(cat "$STATE/dpkg.json")" = "{}" ] && pass "no matching version fails before installing or starting anything" || bad "no matching version: nothing installed or started (systemd=$(count systemd))"

host 580.95.05; printf '%s' '{"nvidia-fabricmanager-580": "580.196.07-0ubuntu0.24.04.1", "libnvidia-nscq-580": "580.196.07-0ubuntu0.24.04.1"}' > "$STATE/dpkg.json"; echo '{"active": true, "enabled": true}' > "$STATE/service.json"; FAKE_SMI=all-ready run
restarts="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("restarts", 0))' "$STATE/service.json")"
[ $rc -eq 0 ] && [ "$(installed_version nvidia-fabricmanager-580)" = "580.95.05-0ubuntu0.24.04.1" ] && [ "$restarts" = "1" ] && pass "packages newer than the loaded driver are replaced and the service restarted" || bad "newer packages replaced (rc=$rc, fm=$(installed_version nvidia-fabricmanager-580), restarts=$restarts)"

# CUDA repository layout (driver 610.57.04 on an HGX B300): plain package
# names, and libnvsdm with a longer patch number that shares the prefix.
CUDA_REPO='{
  "nvidia-fabricmanager": ["610.57.04-1ubuntu1", "610.43.02-1ubuntu1"],
  "libnvidia-nscq": ["610.57.04-1ubuntu1", "610.43.02-1ubuntu1"],
  "libnvsdm": ["610.57.041-1ubuntu1", "610.57.04-1ubuntu1", "610.43.02-1ubuntu1"],
  "nvlsm": ["2025.12.211-1"]
}'
host 610.57.04; printf '%s' "$CUDA_REPO" > "$STATE/repo.json"; FAKE_SMI=all-ready run -e nvidia_fabric_manager_nvlink5=true
[ $rc -eq 0 ] && [ "$(installed_version nvidia-fabricmanager)" = "610.57.04-1ubuntu1" ] && [ "$(installed_version libnvidia-nscq)" = "610.57.04-1ubuntu1" ] && [ "$(installed_version nvlsm)" = "2025.12.211-1" ] && pass "CUDA repository package names resolve" || bad "CUDA repository names (rc=$rc, fm=$(installed_version nvidia-fabricmanager))"
[ "$(installed_version libnvsdm)" = "610.57.04-1ubuntu1" ] && pass "libnvsdm matches the full version, not a longer patch with the same prefix" || bad "libnvsdm version boundary (libnvsdm=$(installed_version libnvsdm))"

host 610.57.04; printf '%s' '{"nvidia-fabricmanager": ["610.57.04-1ubuntu1"], "libnvidia-nscq": ["610.57.04-1ubuntu1"], "libnvsdm": ["610.57.041-1ubuntu1", "610.43.02-1ubuntu1"], "nvlsm": ["2025.12.211-1"]}' > "$STATE/repo.json"; FAKE_SMI=all-ready run -e nvidia_fabric_manager_nvlink5=true
[ $rc -ne 0 ] && has "no libnvsdm-610 or libnvsdm package matches driver 610.57.04" && [ "$(count systemd)" = "0" ] && pass "libnvsdm of another driver version fails before starting" || bad "libnvsdm mismatch fails (rc=$rc)"

host 620.70.10; run
[ $rc -ne 0 ] && has "From driver branch 620" && [ "$(cat "$STATE/dpkg.json")" = "{}" ] && pass "branch 620 and later is refused" || bad "branch 620 refused (rc=$rc)"

echo "# playbook entry point: the opt-in is read per host"
# Runs playbooks/nvidia-software/nvidia-fabric-manager.yml itself on two local
# hosts with 8 GPUs each: pcie01 keeps the default (no opt-in), hgx01 opts in.
# Each host has its own fake state, passed through proxy_env, which the play
# uses as its environment. roles/facts is replaced by the stand-in in roles/,
# which writes the custom facts into the fake state instead of /etc.
PLAYBOOK="$ROOT/playbooks/nvidia-software/nvidia-fabric-manager.yml"
# fleet <driver version on hgx01 or "-">: pcie01 always has driver 580.95.05.
fleet() {
  PCIE="$(mktemp -d)"
  HGX="$(mktemp -d)"
  for s in "$PCIE" "$HGX"; do
    printf '%s' "$REPO" > "$s/repo.json"
    echo '{}' > "$s/dpkg.json"
    echo 8 > "$s/gpus"
  done
  echo 580.95.05 > "$PCIE/driver_version"
  [ "$1" = "-" ] || printf '%s\n' "$1" > "$HGX/driver_version"
  INVENTORY="$(mktemp -d)/inventory.yml"
  cat > "$INVENTORY" <<EOF
all:
  vars:
    ansible_connection: local
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
    ansible_become: false
    ansible_distribution: Ubuntu
    ansible_os_family: Debian
    nvidia_driver_ubuntu_use_open_kernel_modules: true
    nvidia_fabric_manager_wait_retries: 3
    nvidia_fabric_manager_wait_delay: 0
    nvidia_fabric_manager_driver_version_file: "{{ fake_state }}/driver_version"
    proxy_env:
      FAKE_STATE: "{{ fake_state }}"
  hosts:
    pcie01:
      fake_state: $PCIE
    hgx01:
      fake_state: $HGX
      nvidia_fabric_manager_install: true
EOF
}
play() {
  out="$(ANSIBLE_ROLES_PATH="$HERE/roles:$ROOT/roles" ANSIBLE_GATHERING=explicit ANSIBLE_CACHE_PLUGIN=memory \
    ansible-playbook -i "$INVENTORY" "$PLAYBOOK" "$@" 2>&1)"
  rc=$?
}
# untouched <state>: no command or module ran and no file was written there.
untouched() { [ ! -e "$1/calls.log" ] && [ ! -e "$1/facts.d" ] && [ "$(cat "$1/dpkg.json")" = "{}" ] && [ ! -e "$1/service.json" ]; }
hgx_version() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "-"))' "$HGX/dpkg.json" "$1"; }

fleet 580.95.05; FAKE_SMI=all-ready play
[ $rc -eq 0 ] && untouched "$PCIE" && pass "a GPU host that did not opt in stays untouched" || bad "a GPU host that did not opt in stays untouched (rc=$rc, pcie01 calls: $(tr '\n' ';' < "$PCIE/calls.log" 2>/dev/null))"
[ "$(hgx_version nvidia-fabricmanager-580)" = "580.95.05-0ubuntu0.24.04.1" ] && pass "the host that opted in gets Fabric Manager in the same run" || bad "opted-in host in a mixed run (fm=$(hgx_version nvidia-fabricmanager-580))"

fleet -; FAKE_SMI=not-started play --check
[ $rc -eq 0 ] && has "no NVIDIA driver is loaded yet" && untouched "$PCIE" && [ ! -e "$HGX/facts.d" ] && [ "$(cat "$HGX/dpkg.json")" = "{}" ] && pass "dry run on a new host without custom facts reaches the role's dry run" || bad "dry run on a new host without custom facts (rc=$rc)"

fleet 580.95.05; FAKE_SMI=not-started play --check
[ $rc -eq 0 ] && has "Fabric Manager would be installed or started" && grep -q "nvidia-fabricmanager-580=580.95.05-0ubuntu0.24.04.1 libnvidia-nscq-580=580.95.05-0ubuntu0.24.04.1 check=True" "$HGX/calls.log" && pass "dry run without custom facts shows the packages it would install" || bad "dry run without custom facts, driver loaded (rc=$rc): $(grep '^apt' "$HGX/calls.log" 2>/dev/null)"
untouched "$PCIE" && [ ! -e "$HGX/facts.d" ] && [ "$(cat "$HGX/dpkg.json")" = "{}" ] && [ ! -e "$HGX/service.json" ] && pass "dry run without custom facts writes nothing" || bad "dry run without custom facts writes nothing"

fleet 580.95.05; FAKE_SMI=all-ready play -e '{"facts_stub_files": []}'
[ $rc -ne 0 ] && has "has no attribute 'gpus'" && [ "$(cat "$HGX/dpkg.json")" = "{}" ] && pass "a real run without the GPU fact fails instead of skipping the host" || bad "a real run without the GPU fact (rc=$rc)"

echo
echo "$passed passed, $failed failed"
[ $failed -eq 0 ]
