#!/usr/bin/env bash
# Failure and recovery tests for slurm_build_once.
#
# The slurm role is excluded from the molecule CI because it needs systemd,
# and a real hwloc/PMIx/Slurm build takes far too long for a regression test.
# These cases run the role's own build-once task files with ansible-playbook
# on stand-in hosts that all use the local connection. A fake make "installs"
# the files listed in fake-make.conf, a stand-in apt module (library/apt.py)
# keeps the distribution packages of the other hosts as files in that tree,
# and every install path points into a scratch tree, so the tests need neither
# root nor network and touch nothing outside that tree.
#
# Usage: tests/slurm-build-once/run-tests.sh [case ...]
# DEEPOPS_TEST_ROOT runs the cases against another checkout's roles/.
# KEEP_WORK=1 keeps the scratch tree of passing cases too.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="${DEEPOPS_TEST_ROOT:-$(cd "$here/../.." && pwd)}"
passed=0
failed=0
case_failed=0

# ---------------------------------------------------------------- helpers

check() {
  local what=$1
  shift
  if "$@"; then
    printf '    ok    %s\n' "$what"
  else
    printf '    FAIL  %s\n' "$what"
    case_failed=1
  fi
}

contains() { grep -qF -- "$2" "$1"; }
not_contains() { ! grep -qF -- "$2" "$1"; }
missing() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
same_file() { cmp -s "$1" "$2"; }
sha256() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d' ' -f1; }
marker() { cat "$R/opt/deepops/build/slurm-build-once.sha256" 2>/dev/null; }
marker_is() { [ "$(marker)" = "$1" ]; }
leftovers() { find "$W/tmp" -maxdepth 1 -name 'deepops-slurm-*' | grep -q .; }
no_leftovers() { ! leftovers; }
# no_dir_entries <archive>: the archive holds no directory entries. awk reads
# the whole listing; grep -q would stop early and fail tar under pipefail.
no_dir_entries() { "$W/bin/tar" -tzf "$1" | awk '/\/$/ {found = 1} END {exit found}'; }
root_state() { ls -ldn / | awk '{print $1, $3, $4}'; }
# The distribution packages node1 runs on before the run.
distro_packages=(hwloc libhwloc-dev libhwloc5 pmix libpmix-dev libpmix5 slurm slurm-wlm slurmctld slurmdbd slurmd)
packages_kept() { [ "$(ls "$W/packages" | wc -l)" -eq ${#distro_packages[@]} ] && missing "$W/packages.log"; }
packages_removed() { [ -z "$(ls -A "$W/packages")" ]; }

# Host lines for the inventory, one "name: {vars}" per argument.
hosts=()

new_work() {
  W=$(mktemp -d "${TMPDIR:-/tmp}/slurm-build-once.XXXXXX")
  W=$(cd "$W" && pwd -P)
  R=$W/root
  P=$R/usr/local
  mkdir -p "$W/bin" "$W/tmp" "$W/fetch" "$W/builder/stage" "$R/usr/lib" \
    "$W/stub/facts/tasks" "$W/stub/rsyslog_client/tasks"
  # A merged-/usr style directory symlink that unpacking must keep.
  ln -s usr/lib "$R/lib"
  # The slurm role depends on these two; they have nothing to do here.
  echo '--- []' > "$W/stub/facts/tasks/main.yml"
  echo '--- []' > "$W/stub/rsyslog_client/tasks/main.yml"

  ln -s "$here/fake-make" "$W/bin/make"
  printf '#!/bin/sh\nexit 0\n' > "$W/bin/ldconfig"
  chmod +x "$W/bin/ldconfig"
  # The role needs GNU tar (macOS ships bsdtar as tar, GNU tar as gtar).
  # ansible's unarchive prefers gtar, so both names lead to GNU tar here. Any
  # error from it fails the run: as a regular user, an archive that would
  # reset the mode of /, or of any directory above the scratch tree, fails
  # with "Cannot change mode".
  ln -s "$(command -v gtar || command -v tar)" "$W/bin/gtar"
  ln -s gtar "$W/bin/tar"
  mkdir -p "$W/packages"
  local pkg
  for pkg in "${distro_packages[@]}"; do
    touch "$W/packages/$pkg"
  done

  local b=$R/opt/deepops/build
  mkdir -p "$b/slurm/etc" "$b/hwloc" "$b/pmix"
  for unit in slurmd slurmctld slurmdbd; do
    echo "[Unit] $unit" > "$b/slurm/etc/$unit.service"
  done
  {
    for f in sbin/slurmd sbin/slurmstepd sbin/slurmctld sbin/slurmdbd bin/srun bin/sbatch \
      bin/scontrol bin/sinfo bin/squeue lib/libslurm.so; do
      echo "install $P/$f"
    done
    for p in auth_munge accounting_storage_slurmdbd gres_gpu jobacct_gather_cgroup proctrack_cgroup \
      sched_backfill select_cons_tres task_affinity task_cgroup mpi_pmix gpu_nvml; do
      echo "install $P/lib/slurm/$p.so"
    done
    echo "install-contrib $P/bin/seff"
    echo "pam_slurm_adopt:install $R/lib/security/pam_slurm_adopt.so"
  } > "$b/slurm/fake-make.conf"
  printf 'install %s\n' "$R/opt/deepops/hwloc/bin/hwloc-info" "$R/opt/deepops/hwloc/lib/libhwloc.so" \
    > "$b/hwloc/fake-make.conf"
  printf 'install %s\n' "$R/opt/deepops/pmix/include/pmix_version.h" "$R/opt/deepops/pmix/lib/libpmix.so" \
    > "$b/pmix/fake-make.conf"

  # What node1 has installed before the run.
  mkdir -p "$P/lib/slurm" "$P/sbin"
  echo previous > "$P/lib/slurm/previous_plugin.so"
  echo previous > "$P/sbin/slurmd"

  cat > "$W/ansible.cfg" <<EOF
[defaults]
inventory = $W/inventory.yml
roles_path = $W/stub:$repo/roles
library = $here/library
host_key_checking = False
retry_files_enabled = False
deprecation_warnings = False
interpreter_python = auto_silent
local_tmp = $W/ansible-local
remote_tmp = $W/ansible-remote
stdout_callback = ansible.builtin.default
EOF
  hosts=("builder: {}" "node1: {}")
}

write_inventory() {
  {
    cat <<EOF
all:
  vars:
    ansible_connection: local
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
    ansible_distribution: Ubuntu
    ansible_os_family: Debian
    ansible_distribution_version: "24.04"
    ansible_architecture: x86_64
    test_work: $W
    slurm_build_once: true
    slurm_build_host: builder
    slurm_autodetect_nvml: true
    slurm_cuda_prefix: $W/cuda
    deepops_dir: $R/opt/deepops
    slurm_install_prefix: $P
    hwloc_install_prefix: $R/opt/deepops/hwloc
    pmix_install_prefix: $R/opt/deepops/pmix
    slurm_build_dir: $R/opt/deepops/build/slurm
    hwloc_build_dir: $R/opt/deepops/build/hwloc
    pmix_build_dir: $R/opt/deepops/build/pmix
    slurm_build_stage_dir: $W/builder/stage
    slurm_build_archive: $W/builder/slurm-build.tar.gz
    slurm_build_fetch_dir: $W/fetch
    slurm_build_symlink_guard: [$R/lib]
    is_compute: false
    is_controller: false
  hosts:
EOF
    local h
    for h in "${hosts[@]}"; do
      echo "    $h"
    done
  } > "$W/inventory.yml"
}

# play [ansible-playbook args...]: run the test playbook; the log is $W/log.
play() {
  write_inventory
  if [ -z "${NO_CUDA:-}" ]; then
    mkdir -p "$W/cuda/include" && touch "$W/cuda/include/nvml.h"
  fi
  # The slurm_pam_lib_dir of the role's vars/ files takes precedence over
  # inventory variables, so it goes in as an extra variable.
  ( cd "$W" && PATH="$W/bin:$PATH" TMPDIR="$W/tmp" ANSIBLE_CONFIG="$W/ansible.cfg" TEST_PACKAGES="$W/packages" \
      ansible-playbook "$here/playbook.yml" -e "slurm_pam_lib_dir=$R/lib/security" "$@" ) \
    > "$W/log" 2>&1
  rc=$?
}

stage() { play -e test_stage=true "$@"; }
stage_slurm() { stage -e '{"test_stage_components": ["slurm"]}' "$@"; }

run_case() {
  local name=$1
  case_failed=0
  echo "$name"
  new_work
  "case_$name"
  if [ "$case_failed" -eq 0 ]; then
    passed=$((passed + 1))
    [ -n "${KEEP_WORK:-}" ] || rm -rf "$W"
  else
    failed=$((failed + 1))
    echo "    log: $W/log"
    grep -E 'fatal:|ERROR' "$W/log" | cut -c1-400 | sed 's/^/    | /' | head -10
  fi
}

# ---------------------------------------------------------------- staging

case_stage_publishes_complete_stage() {
  stage
  check "the staging run succeeds" [ "$rc" -eq 0 ]
  check "slurmd is staged" [ -f "$W/builder/stage/slurm$P/sbin/slurmd" ]
  check "the units are staged" [ -f "$W/builder/stage/slurm$R/opt/deepops/build/slurm/etc/slurmd.service" ]
  check "hwloc is staged" [ -f "$W/builder/stage/hwloc$R/opt/deepops/hwloc/bin/hwloc-info" ]
  check "no unfinished stage is left" missing "$W/builder/stage/slurm.new"
}

# A previous run published a stage and packed an archive from it.
previous_stage() {
  stage
  echo previous-stage > "$W/builder/stage/slurm/previous"
  echo previous-archive > "$W/builder/slurm-build.tar.gz"
  cp "$W/builder/slurm-build.tar.gz" "$W/previous-archive"
}

case_failed_install_keeps_previous_stage() {
  previous_stage
  FAKE_MAKE_FAIL=install-contrib stage_slurm
  check "the staging run fails" [ "$rc" -ne 0 ]
  check "the previous stage is still published" [ -f "$W/builder/stage/slurm/previous" ]
  check "the previous archive is untouched" same_file "$W/builder/slurm-build.tar.gz" "$W/previous-archive"
  check "the partial stage is removed" missing "$W/builder/stage/slurm.new"
}

case_incomplete_install_keeps_previous_stage() {
  previous_stage
  # make exits 0 but pam_slurm_adopt was never installed.
  FAKE_MAKE_SKIP=pam_slurm_adopt:install stage_slurm
  check "the staging run fails" [ "$rc" -ne 0 ]
  check "the missing file is named" contains "$W/log" "not installed: $R/lib/security/pam_slurm_adopt.so"
  check "the previous stage is still published" [ -f "$W/builder/stage/slurm/previous" ]
  check "the previous archive is untouched" same_file "$W/builder/slurm-build.tar.gz" "$W/previous-archive"
}

case_new_stage_drops_the_old_archive() {
  previous_stage
  stage_slurm
  check "the staging run succeeds" [ "$rc" -eq 0 ]
  check "the archive packed from the old stage is removed" missing "$W/builder/slurm-build.tar.gz"
}

# ---------------------------------------------------------------- unpacking

case_complete_archive_replaces_install() {
  stage
  local root_before
  root_before=$(root_state)
  play -e test_distribute=true -e '{"test_needs_archive": ["node1"]}'
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "the archive has no directory entries" no_dir_entries "$W/builder/slurm-build.tar.gz"
  check "/ keeps its mode and owner" [ "$(root_state)" = "$root_before" ]
  check "the previous plugins are removed" missing "$P/lib/slurm/previous_plugin.so"
  check "slurmd comes from the build" contains "$P/sbin/slurmd" "install"
  check "the units arrived" [ -f "$R/opt/deepops/build/slurm/etc/slurmd.service" ]
  check "the directory symlink is kept" [ -L "$R/lib" ]
  check "the PAM module went through the symlink" [ -f "$R/usr/lib/security/pam_slurm_adopt.so" ]
  check "the installed digest is recorded" marker_is "$(sha256 "$W/builder/slurm-build.tar.gz")"
  check "the distribution packages are removed" packages_removed
  check "no transfer directory or private copy is left" no_leftovers
}

case_archive_with_directories_is_packed_again() {
  stage
  # An archive packed by the earlier version of the role, with "./" and every
  # other directory of the stages.
  "$W/bin/tar" -czf "$W/builder/slurm-build.tar.gz" -C "$W/builder/stage/hwloc" . \
    -C "$W/builder/stage/pmix" . -C "$W/builder/stage/slurm" .
  play -e test_distribute=true -e '{"test_needs_archive": ["node1"]}'
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "the archive is packed again without directory entries" no_dir_entries "$W/builder/slurm-build.tar.gz"
  check "slurmd comes from the build" contains "$P/sbin/slurmd" "install"
  check "the installed digest is the new archive's" marker_is "$(sha256 "$W/builder/slurm-build.tar.gz")"
}

case_incomplete_archive_keeps_install() {
  stage
  # An archive that lacks a plugin, as from a stage published without checks.
  rm "$W/builder/stage/slurm$P/lib/slurm/select_cons_tres.so"
  play -e test_distribute=true -e '{"test_needs_archive": ["node1"]}'
  check "the run fails" [ "$rc" -ne 0 ]
  check "the missing plugin is named" contains "$W/log" "select_cons_tres.so"
  check "the previous plugins are kept" [ -f "$P/lib/slurm/previous_plugin.so" ]
  check "the previous slurmd is kept" contains "$P/sbin/slurmd" previous
  check "the distribution packages are kept" packages_kept
  check "no private copy of the archive is left" no_leftovers
}

case_archive_from_other_inputs_is_packed_again() {
  stage
  distribute -e '{"test_needs_archive": ["node1"]}'
  check "the first run succeeds" [ "$rc" -eq 0 ]
  check "the first archive carries hwloc" contains <("$W/bin/tar" -tzf "$W/builder/slurm-build.tar.gz") "/hwloc/bin/hwloc-info"
  # hwloc is left out from now on; no stage is published again.
  distribute -e slurm_include_hwloc=false
  check "the second run succeeds" [ "$rc" -eq 0 ]
  check "the archive is packed again without hwloc" \
    not_contains <("$W/bin/tar" -tzf "$W/builder/slurm-build.tar.gz") "/hwloc/bin/hwloc-info"
  check "node1 installs the new archive" marker_is "$(sha256 "$W/builder/slurm-build.tar.gz")"
}

# ---------------------------------------------------------------- digests

distribute() { play -e test_distribute=true "$@"; }

# node1 installed build 1 in an earlier run; canary.so shows whether its
# plugin directory is replaced again.
installed_build_1() {
  stage
  distribute -e '{"test_needs_archive": ["node1"]}'
  check "build 1 is installed" [ "$rc" -eq 0 ]
  first_digest=$(marker)
  echo canary > "$P/lib/slurm/canary.so"
}

case_unchanged_rerun_skips_unpacking() {
  installed_build_1
  # The version checks find nothing to do.
  distribute
  check "the rerun succeeds" [ "$rc" -eq 0 ]
  check "the plugin directory is not replaced" [ -f "$P/lib/slurm/canary.so" ]
  check "the installed digest is unchanged" marker_is "$first_digest"
  check "no transfer directory or private copy is left" no_leftovers
}

case_rebuilt_same_version_is_delivered() {
  installed_build_1
  # Rebuilt with the same versions (slurm_force_rebuild, say), so the version
  # checks still find nothing to do, but the archive differs.
  FAKE_MAKE_BUILD=2 stage_slurm
  distribute
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "the plugin directory is replaced" missing "$P/lib/slurm/canary.so"
  check "slurmd is build 2" contains "$P/sbin/slurmd" "install 2"
  check "the new digest is recorded" marker_is "$(sha256 "$W/builder/slurm-build.tar.gz")"
  check "the new digest differs" [ "$(marker)" != "$first_digest" ]
}

case_failed_build_leaves_install_intact() {
  installed_build_1
  # The upgrade fails on the build host. An archive from the earlier run is
  # still where the code before this change fetched it to.
  cp "$W/builder/slurm-build.tar.gz" "$W/fetch/"
  FAKE_MAKE_BUILD=2 FAKE_MAKE_FAIL=install stage_slurm \
    -e test_distribute=true -e '{"test_needs_archive": ["node1"]}'
  check "the run fails" [ "$rc" -ne 0 ]
  check "node1 stops for want of this run's archive" contains "$W/log" "builder did not deliver a build archive in this run"
  check "the plugin directory is kept" [ -f "$P/lib/slurm/canary.so" ]
  check "slurmd is still build 1" contains "$P/sbin/slurmd" "install 1"
  check "the installed digest is unchanged" marker_is "$first_digest"
  check "no transfer directory or private copy is left" no_leftovers
}

# Upgrade from version 1 to version 2, where the build host's live install of
# version 2 succeeded but staging it failed. On the retry the build host
# reports version 2, so its version check finds nothing to build, while the
# published stage still holds version 1. The archive name carries the
# version, as the role's default does.
case_retry_after_failed_staging_sends_the_new_version() {
  local archive='{"slurm_build_archive": "'"$W"'/builder/slurm-{{ slurm_version }}.tar.gz"}'
  stage -e slurm_version=1 -e "$archive"
  distribute -e slurm_version=1 -e "$archive" -e '{"test_needs_archive": ["node1"]}'
  check "version 1 is installed on node1" contains "$P/sbin/slurmd" "install 1"

  FAKE_MAKE_BUILD=2 FAKE_MAKE_FAIL=install-contrib stage_slurm -e slurm_version=2 -e "$archive"
  check "staging version 2 fails" [ "$rc" -ne 0 ]
  check "the published stage is still version 1" contains "$W/builder/stage/slurm$P/sbin/slurmd" "install 1"

  FAKE_MAKE_BUILD=2 distribute -e slurm_version=2 -e "$archive" -e '{"test_needs_archive": ["node1"]}'
  check "the retry succeeds" [ "$rc" -eq 0 ]
  check "the build host stages version 2 again" contains "$W/builder/stage/slurm$P/sbin/slurmd" "install 2"
  check "the version 2 archive carries version 2" \
    contains <("$W/bin/tar" -xzOf "$W/builder/slurm-2.tar.gz" ".$P/sbin/slurmd") "install 2"
  check "node1 runs version 2" contains "$P/sbin/slurmd" "install 2"
  check "node1 records the version 2 archive" marker_is "$(sha256 "$W/builder/slurm-2.tar.gz")"
}

case_stage_of_other_inputs_is_not_packed() {
  stage
  # The build host skips building, as if its stage check were wrong: the
  # stage records version 1 while this run asks for version 2.
  play -e slurm_version=2 -e test_skip_restage=true -e test_distribute=true \
    -e '{"test_needs_archive": ["node1"]}'
  check "the run fails" [ "$rc" -ne 0 ]
  check "the reason is given" contains "$W/log" "was not built from this run's versions and settings"
  check "slurmd on node1 is kept" contains "$P/sbin/slurmd" previous
  check "the distribution packages are kept" packages_kept
}

# ---------------------------------------------------------------- stage inputs

# staged_build_is <component> <build>: the published stage of the component
# holds that build of fake make.
staged_build_is() {
  local file
  case $1 in
    hwloc) file=$W/builder/stage/hwloc$R/opt/deepops/hwloc/bin/hwloc-info ;;
    pmix) file=$W/builder/stage/pmix$R/opt/deepops/pmix/lib/libpmix.so ;;
    slurm) file=$W/builder/stage/slurm$P/sbin/slurmd ;;
  esac
  [ "$(cat "$file" 2>/dev/null)" = "install $2" ]
}

# Only PMIx changes. Its install prefix, and so Slurm's configure line, stay
# the same, but Slurm's mpi_pmix plugin was built against the old PMIx.
case_new_pmix_restages_slurm_but_not_hwloc() {
  stage
  FAKE_MAKE_BUILD=2 play -e pmix_version=4.2.9
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "PMIx is staged again" staged_build_is pmix 2
  check "Slurm is staged again" staged_build_is slurm 2
  check "hwloc is not staged again" staged_build_is hwloc 1
}

case_new_hwloc_restages_pmix_and_slurm() {
  stage
  FAKE_MAKE_BUILD=2 play -e hwloc_version=2.11.2
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "hwloc is staged again" staged_build_is hwloc 2
  check "PMIx is staged again" staged_build_is pmix 2
  check "Slurm is staged again" staged_build_is slurm 2
}

# The same Slurm version from a site-patched tarball.
case_new_source_of_the_same_version_restages() {
  stage
  FAKE_MAKE_BUILD=2 play -e slurm_src_url=https://mirror.example/slurm-site-patched.tar.bz2
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "Slurm is staged again" staged_build_is slurm 2
  check "hwloc is not staged again" staged_build_is hwloc 1
  check "PMIx is not staged again" staged_build_is pmix 1
}

# One object path in an object store at two object revisions, selected by
# the query. The query is not recorded, so pmix_src_revision names the
# revision.
case_new_revision_of_the_same_source_restages_pmix_and_slurm() {
  local url='https://store.example/pmix.tar.bz2?versionId='
  stage -e '{"pmix_src_url": "'"$url"'A", "pmix_src_revision": "A"}'
  FAKE_MAKE_BUILD=2 play -e '{"pmix_src_url": "'"$url"'B", "pmix_src_revision": "B"}'
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "PMIx is staged again" staged_build_is pmix 2
  check "Slurm is staged again" staged_build_is slurm 2
  check "hwloc is not staged again" staged_build_is hwloc 1
}

# The same object revision through a URL signed again with other credentials.
case_rotated_source_credentials_keep_the_stages() {
  local url='https://site:s3cret@store.example/pmix.tar.bz2?versionId=A&X-Amz-Signature='
  stage -e '{"pmix_src_url": "'"$url"'s3cret1#s3cret1", "pmix_src_revision": "A"}'
  FAKE_MAKE_BUILD=2 distribute -e '{"test_needs_archive": ["node1"]}' \
    -e '{"pmix_src_url": "'"$url"'s3cret2#s3cret2", "pmix_src_revision": "A"}'
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "PMIx is not staged again" staged_build_is pmix 1
  check "Slurm is not staged again" staged_build_is slurm 1
  check "the stage records the source and its revision" \
    contains "$W/builder/stage/pmix.inputs" '"https://store.example/pmix.tar.bz2", "A"'
  check "the stages and the archive record no credentials" \
    not_contains <(cat "$W"/builder/stage/*.inputs "$W/builder/slurm-build.tar.gz.inputs") s3cret
}

# ---------------------------------------------------------------- packages

# node1 runs the distribution's packages and has never had the archive. It
# runs the role's own hwloc.yml and pmix.yml before the build host delivers.
case_failed_build_host_leaves_package_install() {
  play -e test_builder_fails=true -e test_receiver_tasks=true -e test_distribute=true
  check "the run fails" [ "$rc" -ne 0 ]
  check "node1 stops for want of this run's archive" contains "$W/log" "builder did not deliver a build archive in this run"
  check "node1 keeps its distribution packages" packages_kept
  check "the previous slurmd is kept" contains "$P/sbin/slurmd" previous
}

case_package_install_is_replaced_after_the_checks() {
  stage
  play -e test_receiver_tasks=true -e test_distribute=true
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "node1 removed its distribution packages" packages_removed
  check "slurmd comes from the build" contains "$P/sbin/slurmd" "install"
  check "the installed digest is recorded" marker_is "$(sha256 "$W/builder/slurm-build.tar.gz")"
}

# The stand-in play cannot run build.yml, which needs root. Check that it,
# hwloc.yml and pmix.yml remove packages only through remove-packages.yml,
# and only on the build host (every host without slurm_build_once).
case_only_the_build_host_removes_packages_before_building() {
  local py
  py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
  "$py" - "$repo/roles/slurm/tasks" > "$W/log" 2>&1 <<'EOF'
import os, sys, yaml
removers = {m + s for m in ("", "ansible.builtin.", "ansible.legacy.")
            for s in ("apt", "yum", "dnf", "package")}
def walk(tasks):
    for task in tasks or []:
        yield task
        for key in ("block", "rescue", "always"):
            yield from walk(task.get(key))
for name in ("build.yml", "hwloc.yml", "pmix.yml"):
    includes = 0
    for task in walk(yaml.safe_load(open(os.path.join(sys.argv[1], name)))):
        for module in removers & task.keys():
            args = task[module]
            assert not (isinstance(args, dict) and args.get("state") == "absent"), (name, task.get("name"))
        if task.get("include_tasks") == "remove-packages.yml":
            includes += 1
            assert task.get("when") == "slurm_is_build_host", (name, task)
    assert includes == 1, (name, includes)
EOF
  rc=$?
  check "build.yml, hwloc.yml and pmix.yml leave the other hosts' packages to build-once.yml" [ "$rc" -eq 0 ]
}

# ---------------------------------------------------------------- preflight

reached_none() {
  ! ls "$W"/reached-* >/dev/null 2>&1
}

# preflight_fails <message>: the run stops on every host before any change.
preflight_fails() {
  check "the run fails" [ "$rc" -ne 0 ]
  check "no host gets past the check" reached_none
  check "the reason is given" contains "$W/log" "$1"
}

case_preflight_passes_matching_hosts() {
  hosts+=("node2: {}")
  play
  check "the run succeeds" [ "$rc" -eq 0 ]
  check "every host gets past the check" \
    test -e "$W/reached-builder" -a -e "$W/reached-node1" -a -e "$W/reached-node2"
}

case_preflight_build_host_left_out() {
  hosts+=("node2: {}")
  play --limit node1,node2
  preflight_fails "The build host builder is not in this run"
}

case_preflight_build_host_differs() {
  hosts+=("node2: {slurm_build_host: node2}")
  play
  preflight_fails "slurm_build_host differs between the hosts of the play"
}

case_preflight_architecture_differs() {
  hosts+=("node2: {ansible_architecture: aarch64}")
  play
  preflight_fails "node2: architecture aarch64 instead of x86_64"
}

case_preflight_release_differs() {
  hosts+=("node2: {ansible_distribution_version: '22.04'}")
  play
  preflight_fails "node2: distribution_version 22.04 instead of 24.04"
}

case_preflight_nvml_differs() {
  # NVML off on the build host but on for node1: node1 would get a build
  # without the GPU plugin.
  hosts=("builder: {slurm_autodetect_nvml: false}" "node1: {}")
  play
  preflight_fails "node1: "
  check "NVML is named as the difference" contains "$W/log" "nvml True instead of False"
}

case_preflight_source_differs() {
  hosts+=("node2: {slurm_src_url: 'https://site:s3cret@mirror.example/slurm-site-patched.tar.bz2'}")
  play
  preflight_fails "node2: slurm_source"
}

# Two hosts ask for two revisions of one object.
case_preflight_source_revision_differs() {
  local url='https://store.example/pmix.tar.bz2?versionId='
  hosts=("builder: {pmix_src_url: '${url}A', pmix_src_revision: A}"
    "node1: {pmix_src_url: '${url}B', pmix_src_revision: B}")
  play
  preflight_fails "node1: pmix"
}

case_preflight_query_without_revision() {
  play -e '{"pmix_src_url": "https://store.example/pmix.tar.bz2?versionId=A"}'
  preflight_fails "pmix_src_url has a query"
}

case_preflight_missing_nvml_header_stops_every_host() {
  NO_CUDA=1 play
  preflight_fails "has no $W/cuda/include/nvml.h"
}

case_build_yml_runs_preflight_first() {
  local py
  py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
  "$py" - "$repo/roles/slurm/tasks/build.yml" > "$W/log" 2>&1 <<'EOF'
import sys, yaml
first = yaml.safe_load(open(sys.argv[1]))[0]
assert first.get("include_tasks") == "build-preflight.yml", first
assert first.get("when") == "slurm_build_once", first
EOF
  rc=$?
  check "the first task of build.yml is the preflight" [ "$rc" -eq 0 ]
}

# ---------------------------------------------------------------- main

all_cases=$(declare -F | awk '{print $3}' | sed -n 's/^case_//p')
cases=("$@")
if [ ${#cases[@]} -eq 0 ]; then
  while IFS= read -r c; do cases+=("$c"); done <<< "$all_cases"
fi

for c in "${cases[@]}"; do
  run_case "$c"
done

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
