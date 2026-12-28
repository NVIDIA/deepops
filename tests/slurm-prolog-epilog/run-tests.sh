#!/usr/bin/env bash
# Regression tests for the linux-tools tasks in roles/slurm/tasks/prolog_epilog.yml.
#
# The slurm role is excluded from the molecule CI because it needs systemd
# services a container cannot run. The prolog/epilog setup asks APT whether it
# has linux-tools for the running kernel, installs the package only when it
# does, and warns otherwise. These cases run the untagged tasks of
# prolog_epilog.yml with ansible-playbook on localhost, with ansible_kernel set
# to made-up kernels, against a local APT repository under a temporary
# directory, and check which of the APT task and the warning run.
#
# APT_CONFIG points apt-get, apt-cache and the apt module at that repository
# alone, and the cases that would install a package run under --check, so
# the host's APT sources and packages are not changed. It also replaces the
# host's apt.conf, apt.conf.d and preferences, so their settings and hooks
# (APT::Update::Pre-Invoke and the like) do not run.
#
# One case runs in a German locale, where apt-cache translates the labels of
# its output. It is skipped unless apt-cache prints German labels there
# (language-pack-de-base on Ubuntu).
#
# Needs a Debian or Ubuntu host with python3-apt, and ansible-playbook with the
# ansible.posix collection (the ansible package); the cases are skipped
# without them.
#
# Usage: tests/slurm-prolog-epilog/run-tests.sh
#   PROLOG_EPILOG_YML=path/to/prolog_epilog.yml runs the cases against another
#   copy of the task file, for example an older commit's.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
tasks_yml="${PROLOG_EPILOG_YML:-$repo/roles/slurm/tasks/prolog_epilog.yml}"
# Kernels whose linux-tools the repository has, does not name at all, and
# names only as a dependency, so APT knows it but has no candidate for it.
available=0.0.0-1-available
missing=0.0.0-2-missing
nocandidate=0.0.0-3-nocandidate

pass=0
fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2-}"; fail=$((fail + 1)); }
skip() { printf '  skip %s (%s)\n' "$1" "$2"; }
finish() { echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit; }
# The script runs without -e so that one failing case does not stop the
# others; a failed setup step must stop it before apt-get or ansible run.
setup_failed() { no "test setup" "$1"; finish; }

work="$(mktemp -d)" || setup_failed "mktemp -d failed"
trap 'rm -rf "$work"' EXIT

echo "prolog_epilog.yml: $tasks_yml"

if ! command -v apt-get > /dev/null || ! command -v apt-cache > /dev/null; then
    skip "linux-tools cases" "apt-get not found; needs a Debian or Ubuntu host"
    finish
fi
if ! command -v ansible-playbook > /dev/null; then
    skip "linux-tools cases" "ansible-playbook not found"
    finish
fi

mkdir -p "$work/repo" "$work/apt/lists/partial" "$work/apt/cache/archives/partial" \
    "$work/apt/sources.list.d" "$work/apt/preferences.d" "$work/apt/apt.conf.d" ||
    setup_failed "cannot create the APT directories under $work"
cat > "$work/repo/Packages" <<EOF || setup_failed "cannot write $work/repo/Packages"
Package: linux-tools-$available
Version: 1.0
Architecture: all
Maintainer: DeepOps tests <deepops-tests@example.invalid>
Filename: ./linux-tools-${available}_1.0_all.deb
Size: 1000
Description: stand-in for the linux-tools of a kernel

Package: linux-tools-referrer
Version: 1.0
Architecture: all
Maintainer: DeepOps tests <deepops-tests@example.invalid>
Depends: linux-tools-$nocandidate
Filename: ./linux-tools-referrer_1.0_all.deb
Size: 1000
Description: names linux-tools-$nocandidate, which no package provides

EOF
echo "deb [trusted=yes] file:$work/repo ./" > "$work/apt/sources.list" ||
    setup_failed "cannot write $work/apt/sources.list"
# APT reads APT_CONFIG first and then Dir::Etc::parts and Dir::Etc::main, so
# pointing those at an empty directory and /dev/null keeps the host's out.
cat > "$work/apt/apt.conf" <<EOF || setup_failed "cannot write $work/apt/apt.conf"
Dir::Etc::main "/dev/null";
Dir::Etc::parts "$work/apt/apt.conf.d";
Dir::Etc::preferences "$work/apt/preferences";
Dir::Etc::sourcelist "$work/apt/sources.list";
Dir::Etc::sourceparts "$work/apt/sources.list.d";
Dir::Etc::preferencesparts "$work/apt/preferences.d";
Dir::State::lists "$work/apt/lists";
Dir::Cache "$work/apt/cache";
APT::Sandbox::User "root";
EOF
export APT_CONFIG="$work/apt/apt.conf"
if ! out="$(apt-get -q update 2>&1)"; then
    no "the local APT repository can be read" "$out"
    finish
fi

cat > "$work/play.yml" <<EOF || setup_failed "cannot write $work/play.yml"
- hosts: localhost
  connection: local
  tasks:
    - import_tasks: $tasks_yml
EOF

# run_play NAME LANG KERNEL [ansible-playbook options]: run the untagged tasks
# with that locale and ansible_kernel. Sets rc; writes NAME.json and NAME.err.
run_play() {
    local name="$1" lang="$2" kernel="$3"
    shift 3
    (cd "$work" && env -u LC_ALL -u LC_MESSAGES -u LANGUAGE LANG="$lang" \
        ANSIBLE_STDOUT_CALLBACK=ansible.posix.json ANSIBLE_NOCOLOR=1 \
        ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook -i localhost, --skip-tags prolog,epilog \
        -e "ansible_kernel=$kernel" "$@" "$work/play.yml" \
        > "$work/$name.json" 2> "$work/$name.err")
    rc=$?
}

# states NAME: one "action state" line per task in NAME.json, in order.
states() {
    python3 - "$work/$1.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        tasks = json.load(f)["plays"][0]["tasks"]
except (OSError, ValueError, KeyError, IndexError) as e:
    sys.exit(f"no play result: {e!r}")
for task in tasks:
    host = task["hosts"].get("localhost", {})
    if host.get("failed"):
        state = "failed"
    elif host.get("skipped"):
        state = "skipped"
    elif host.get("changed"):
        state = "changed"
    else:
        state = "ok"
    print(host.get("action", "?"), state)
PY
}

# expect LABEL NAME "action state"...: the play NAME exited 0 and the task of
# each action ended in the given state.
expect() {
    local label="$1" name="$2" got want
    shift 2
    got="$(states "$name" 2>&1)"
    for want in "$@"; do
        if [ "$rc" -ne 0 ] || ! printf '%s\n' "$got" | grep -qxF -- "$want"; then
            no "$label" "rc=$rc, wanted '$want'; tasks: $(printf '%s' "$got" | tr '\n' ',') $(tail -n 3 "$work/$name.err" | tr '\n' ' ')"
            return
        fi
    done
    ok "$label"
}

echo "linux-tools under --check"
run_play check-available C.UTF-8 "$available" --check
expect "available: the APT task runs and there is no warning" check-available \
    "command ok" "apt changed" "debug skipped"
run_play check-missing C.UTF-8 "$missing" --check
expect "missing: the APT task is skipped and the warning is printed" check-missing \
    "command ok" "apt skipped" "debug ok"
run_play check-nocandidate C.UTF-8 "$nocandidate" --check
expect "no candidate: the APT task is skipped and the warning is printed" check-nocandidate \
    "command ok" "apt skipped" "debug ok"

echo "linux-tools in a German locale"
# Read the whole output first: grep -q in a pipe can make apt-cache die of
# SIGPIPE, which pipefail reports as a failure.
de_policy="$(env -u LC_ALL -u LC_MESSAGES -u LANGUAGE LANG=de_DE.UTF-8 \
    apt-cache policy "linux-tools-$available" 2> /dev/null)"
if ! grep -q 'Installationskandidat:' <<< "$de_policy"; then
    skip "LANG=de_DE.UTF-8" "apt-cache prints no German labels; on Ubuntu install language-pack-de-base"
else
    run_play check-available-de de_DE.UTF-8 "$available" --check
    expect "available, LANG=de_DE.UTF-8: the APT task runs and there is no warning" check-available-de \
        "command ok" "apt changed" "debug skipped"
fi

echo "linux-tools in a normal run"
run_play run-missing C.UTF-8 "$missing"
expect "missing: the APT task is skipped and the warning is printed" run-missing \
    "command ok" "apt skipped" "debug ok"

finish
