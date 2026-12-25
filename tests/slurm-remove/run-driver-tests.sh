#!/usr/bin/env bash
# Tests for the NVIDIA driver play of playbooks/slurm-cluster/slurm-remove.yml.
#
# The play checks and deletes fixed paths (/usr/bin/nvidia-smi,
# /etc/dgx-release, /etc/modprobe.d/nvidia.conf and
# /etc/systemd/system/nvidia-persistenced.service.d) and calls
# nvidia.nvidia_driver to purge packages. These cases run the real playbook
# against localhost with a stub of that role (roles/nvidia.nvidia_driver next
# to this script) and a systemctl that only logs its arguments.
# --start-at-task skips the two plays that remove Slurm. The operating system
# is set per case with -e ansible_distribution and ansible_os_family, so the
# container's own distribution does not matter.
#
# Run it as root in a throwaway container: it creates and deletes the paths
# above. It refuses to run outside a container or where any of them exists.
# Needs bash, python3 and ansible-playbook.
#
# Usage: tests/slurm-remove/run-driver-tests.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
playbook="$repo/playbooks/slurm-cluster/slurm-remove.yml"
start_task='look for the driver and for DGX OS'
smi=/usr/bin/nvidia-smi
dgx=/etc/dgx-release
modfile=/etc/modprobe.d/nvidia.conf
override=/etc/systemd/system/nvidia-persistenced.service.d

if [ "$(id -u)" -ne 0 ]; then
    echo "run this as root in a throwaway container" >&2
    exit 2
fi
if [ ! -e /.dockerenv ] && [ ! -e /run/.containerenv ]; then
    echo "not in a container: this deletes $smi and files under /etc" >&2
    exit 2
fi
for p in "$smi" "$dgx" "$modfile" "$override"; do
    if [ -e "$p" ] || [ -L "$p" ]; then
        echo "$p already exists; run this in a throwaway container" >&2
        exit 2
    fi
done
if ! command -v ansible-playbook > /dev/null; then
    echo "ansible-playbook not found" >&2
    exit 2
fi

work="$(mktemp -d)"
cleanup() {
    rm -f "$smi" "$dgx" "$modfile"
    rm -rf "$override" "$work"
}
trap cleanup EXIT

mkdir -p "$work/bin" /etc/modprobe.d
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/systemctl.log"\n' "$work" > "$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
printf '[slurm-cluster]\nlocalhost ansible_connection=local ansible_python_interpreter=%s\n' \
    "$(command -v python3)" > "$work/inventory"

pass=0
fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2-}"; fail=$((fail + 1)); }

# A host as the install left it: nvidia-smi, the module options and the
# persistenced override.
installed() {
    printf '#!/bin/sh\n' > "$smi"
    chmod +x "$smi"
    echo 'options nvidia NVreg_EnableGpuFirmware=0' > "$modfile"
    mkdir -p "$override"
    printf '[Service]\n' > "$override/override.conf"
}

reset() {
    rm -f "$smi" "$dgx" "$modfile" "$work/stub.json" "$work/systemctl.log"
    rm -rf "$override"
}

# Run the driver play on localhost as Ubuntu with the Canonical packages,
# unless the arguments say otherwise. Sets rc and out.
play() {
    out="$(cd "$work" && PATH="$work/bin:$PATH" ANSIBLE_ROLES_PATH="$here/roles" \
        ANSIBLE_NOCOLOR=1 ANSIBLE_LOCALHOST_WARNING=False \
        ANSIBLE_TRANSFORM_INVALID_GROUP_CHARS=ignore \
        ansible-playbook -i "$work/inventory" "$playbook" --start-at-task "$start_task" \
        -e ansible_become=false -e stub_driver_log="$work/stub.json" \
        -e ansible_distribution=Ubuntu -e ansible_os_family=Debian "$@" 2>&1)"
    rc=$?
}

last() { printf '%s' "$out" | tail -n 8 | tr '\n' ' '; }

# $1 = case name, $2 = text the output must contain
expect_said() {
    case "$out" in
        *"$2"*) ok "$1" ;;
        *) no "$1" "$(last)" ;;
    esac
}

# $1 = case name, $2 = text the output must not contain
expect_not_said() {
    case "$out" in
        *"$2"*) no "$1" "$(last)" ;;
        *) ok "$1" ;;
    esac
}

# $1 = case name, $2 = yes when systemctl daemon-reload must have run
expect_reload() {
    local ran=no
    grep -qx daemon-reload "$work/systemctl.log" 2> /dev/null && ran=yes
    if [ "$ran" = "$2" ]; then ok "$1"; else no "$1" "daemon-reload ran: $ran"; fi
}

expect_rc() {
    # $1 = case name, $2 = 0 or nonzero
    if { [ "$2" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$2" != 0 ] && [ "$rc" -ne 0 ]; }; then
        ok "$1"
    else
        no "$1" "rc=$rc: $(last)"
    fi
}

expect_not_called() {
    if [ ! -e "$work/stub.json" ]; then ok "$1"; else no "$1" "nvidia.nvidia_driver ran with $(cat "$work/stub.json")"; fi
}

# $1 = case name, $2 = Python expression over the recorded variables v
expect_called() {
    if [ ! -e "$work/stub.json" ]; then
        no "$1" "nvidia.nvidia_driver did not run: $(last)"
    elif python3 -c 'import json, sys; v = json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)' \
        "$work/stub.json" "$2"; then
        ok "$1"
    else
        no "$1" "nvidia.nvidia_driver ran with $(cat "$work/stub.json")"
    fi
}

# $1 = case name, rest = paths that must exist
expect_kept() {
    local name="$1" p missing=''
    shift
    for p in "$@"; do [ -e "$p" ] || missing="$missing $p"; done
    if [ -z "$missing" ]; then ok "$name"; else no "$name" "gone:$missing"; fi
}

# $1 = case name, rest = paths that must not exist
expect_gone() {
    local name="$1" p left=''
    shift
    for p in "$@"; do [ -e "$p" ] && left="$left $p"; done
    if [ -z "$left" ]; then ok "$name"; else no "$name" "still there:$left"; fi
}

reboot_notice='kernel modules stay loaded until the host reboots'

echo "playbook: $playbook"

echo "driver removal off"
reset; installed
play -e slurm_remove_confirm=true
expect_rc "option unset: exits 0" 0
expect_not_called "option unset: nvidia.nvidia_driver does not run"
expect_kept "option unset: the driver and its files stay" "$smi" "$modfile" "$override"

echo "removal not confirmed"
# The Slurm plays stop unconfirmed hosts, but --start-at-task skips them.
for confirm in unset false; do
    reset; installed
    if [ "$confirm" = unset ]; then
        play -e slurm_remove_driver=true
    else
        play -e slurm_remove_driver=true -e slurm_remove_confirm=false
    fi
    expect_not_called "slurm_remove_confirm $confirm: nvidia.nvidia_driver does not run"
    expect_kept "slurm_remove_confirm $confirm: the driver and its files stay" "$smi" "$modfile" "$override"
done

echo "Ubuntu with the Canonical packages"
reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true
expect_rc "installed driver: exits 0" 0
expect_called "installed driver: the role gets state absent, no repos and no reboot" \
    "v['state'] == 'absent' and v['add_repos'] is False and v['skip_reboot'] is True and v['packages'] is None"
expect_gone "installed driver: the driver, the module options and the override are gone" \
    "$smi" "$modfile" "$override"
expect_said "installed driver: says that a reboot is needed" "$reboot_notice"
expect_reload "installed driver: systemd is reloaded after the override is removed" yes

reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true \
    -e nvidia_driver_ubuntu_use_open_kernel_modules=true
expect_rc "open kernel modules: exits 0" 0
expect_called "open kernel modules: the role gets the -open packages of the install" \
    "v['packages'] == ['nvidia-headless-580-server-open', 'nvidia-utils-580-server', 'nvidia-headless-no-dkms-580-server-open', 'nvidia-kernel-source-580-server-open']"

echo "driver still there after the role"
# nvidia.nvidia_driver removes only the packages of the configured branch and
# flavor, and reports ok when those are not installed.
left="$smi is still on localhost"
reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true -e stub_driver_matches=false
expect_rc "another branch installed: fails" nonzero
expect_said "another branch installed: says nvidia-smi is still there" "$left"
expect_kept "another branch installed: the module options and the override stay" \
    "$smi" "$modfile" "$override"
expect_not_said "another branch installed: does not say the driver is removed" "$reboot_notice"
expect_reload "another branch installed: systemd is not reloaded" no

# In check mode the role removes nothing, so the driver is always still there.
reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true --check
expect_rc "check mode: exits 0" 0
expect_kept "check mode: the driver and its files stay" "$smi" "$modfile" "$override"
expect_not_said "check mode: does not say the driver is removed" "$reboot_notice"

echo "hosts without a driver to remove"
reset
echo 'options nvidia NVreg_EnableGpuFirmware=0' > "$modfile"
play -e slurm_remove_confirm=true -e slurm_remove_driver=true
expect_rc "no nvidia-smi: exits 0" 0
expect_not_called "no nvidia-smi: nvidia.nvidia_driver does not run"
expect_kept "no nvidia-smi: the module options stay" "$modfile"

reset; installed
echo 'DGX_NAME="DGX Server"' > "$dgx"
play -e slurm_remove_confirm=true -e slurm_remove_driver=true
expect_rc "DGX OS: exits 0" 0
expect_not_called "DGX OS: nvidia.nvidia_driver does not run"
expect_kept "DGX OS: the driver and its files stay" "$smi" "$modfile" "$override"

echo "hosts where nvidia.nvidia_driver would install packages"
# The role runs its install prerequisites (kernel packages, dkms, apt
# update, the nouveau blacklist) even in state absent, except on Ubuntu with
# the Canonical packages.
unsupported='removes only a driver installed from the Ubuntu (Canonical) packages'
reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true \
    -e ansible_distribution=Rocky -e ansible_os_family=RedHat
expect_rc "Red Hat family: fails" nonzero
expect_said "Red Hat family: says why" "$unsupported"
expect_not_called "Red Hat family: nvidia.nvidia_driver does not run"
expect_kept "Red Hat family: the driver and its files stay" "$smi" "$modfile" "$override"

reset; installed
play -e slurm_remove_confirm=true -e slurm_remove_driver=true \
    -e nvidia_driver_ubuntu_install_from_cuda_repo=true
expect_rc "Ubuntu with the CUDA repo: fails" nonzero
expect_said "Ubuntu with the CUDA repo: says why" "$unsupported"
expect_not_called "Ubuntu with the CUDA repo: nvidia.nvidia_driver does not run"
expect_kept "Ubuntu with the CUDA repo: the driver and its files stay" "$smi" "$modfile" "$override"

reset
play -e slurm_remove_confirm=true -e slurm_remove_driver=true \
    -e ansible_distribution=Rocky -e ansible_os_family=RedHat
expect_rc "Red Hat family without nvidia-smi: exits 0" 0
expect_not_called "Red Hat family without nvidia-smi: nvidia.nvidia_driver does not run"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
