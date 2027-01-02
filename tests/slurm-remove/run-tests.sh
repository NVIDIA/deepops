#!/usr/bin/env bash
# Regression tests for the shell in roles/slurm/tasks/remove.yml.
#
# The slurm role is excluded from the molecule CI because it needs systemd
# services a container cannot run. The removal runs as root and deletes files
# named by a list, so a mistake there removes the wrong things or hides that
# it failed. These cases run the shell tasks exactly as they appear in
# remove.yml (extract.py pulls them out) against a fake root under a temporary
# directory, and check that only the listed files and the directories Slurm
# owns are removed, that failures are reported, and that a stopped run can be
# repeated.
#
# Needs bash, GNU coreutils and findutils (xargs -d, rmdir
# --ignore-fail-on-non-empty), make, and python3 with PyYAML and Jinja2.
# The path checks also need ansible-playbook; they are skipped without it.
#
# Usage: tests/slurm-remove/run-tests.sh
#   REMOVE_YML=path/to/remove.yml runs the cases against another copy of the
#   task file, for example an older commit's.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
remove_yml="${REMOVE_YML:-$repo/roles/slurm/tasks/remove.yml}"
list_task='remove the files listed by the build archive'
make_task='uninstall Slurm and pam_slurm_adopt with the build tree'
guard_task='check the directories that are removed recursively'
services_task='stop and disable the Slurm services'
scope_task='stop the slurmstepd scope that slurmd leaves running'

work="$(mktemp -d)"
hostile=/tmp/slurm-remove-files
hostile_ours=0
cleanup() {
    chmod -R u+w "$work" 2>/dev/null
    rm -rf "$work"
    if [ "$hostile_ours" = 1 ]; then rm -f "$hostile"; fi
}
trap cleanup EXIT

pass=0
fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2-}"; fail=$((fail + 1)); }
skip() { printf '  skip %s (%s)\n' "$1" "$2"; }

case "$work" in
    *[Ss][Ll][Uu][Rr][Mm]*)
        # Every parent of every fixture path would then look like Slurm's.
        echo "temporary directory $work names slurm; set TMPDIR elsewhere" >&2
        exit 2 ;;
esac

json() {
    # json KEY VALUE ... -> a JSON object of strings
    python3 -c 'import json, sys; a = sys.argv[1:]; print(json.dumps(dict(zip(a[::2], a[1::2]))))' "$@"
}

# Write <case>/run.sh, the file list task as Ansible would run it.
# $1 = case directory, $2 = HWLOC prefix, $3 = PMIx prefix
prepare_list_task() {
    python3 "$here/extract.py" script "$remove_yml" "$list_task" "$(json \
        slurm_remove_file_list "$1/build/slurm/installed-files.txt" \
        hwloc_install_prefix "$2" pmix_install_prefix "$3")" > "$1/run.sh"
}

# Run <case>/run.sh with its own TMPDIR. Sets rc and out.
run_case() {
    mkdir -p "$1/tmp"
    out="$(TMPDIR="$1/tmp" bash "$1/run.sh" 2>&1)"
    rc=$?
}

snapshot() {
    # Every path under the fake root, relative to it, sorted.
    (cd "$1" && find . -mindepth 1 | sed 's|^\.||' | LC_ALL=C sort)
}

new_case() {
    # $1 = name; prints the case directory
    local d="$work/$1"
    mkdir -p "$d/root" "$d/build/slurm"
    printf '%s\n' "$d"
}

# Create the listed files (relative to the root) and write the file list:
# every one of them as an absolute path, the list itself (as the real list
# does), and lines without an absolute path that must be ignored.
# $1 = case directory, rest = files
make_listed() {
    local d="$1" f
    shift
    for f in "$@"; do
        mkdir -p "$(dirname "$d/root$f")"
        echo "$f" > "$d/root$f"
    done
    {
        for f in "$@"; do printf '%s\n' "$d/root$f"; done
        printf '%s\n' "$d/build/slurm/installed-files.txt"
        printf '\n# not a path\nrelative/ignored\n'
    } > "$d/build/slurm/installed-files.txt"
}

# Check that exactly the given paths (relative to the root) disappeared.
# $1 = case name, $2 = case directory, $3 = snapshot before, rest = removed
expect_removed() {
    local name="$1" d="$2" before="$3"
    shift 3
    printf '%s\n' "$@" | LC_ALL=C sort > "$d/removed"
    LC_ALL=C comm -23 "$before" "$d/removed" > "$d/expected"
    snapshot "$d/root" > "$d/after"
    if cmp -s "$d/expected" "$d/after"; then
        ok "$name"
    else
        no "$name" "tree differs (< expected, > actual): $(diff "$d/expected" "$d/after" | grep '^[<>]' | tr '\n' ' ')"
    fi
}

tmp_is_empty() {
    # $1 = case name, $2 = case directory
    if [ -z "$(ls -A "$2/tmp")" ]; then ok "$1"; else no "$1" "left in TMPDIR: $(ls -A "$2/tmp")"; fi
}

echo "remove.yml: $remove_yml"

echo "static checks"
body="$(python3 "$here/extract.py" body "$remove_yml" "$list_task")" || exit 2
case "$body" in
    *'{{'*|*'{%'*) no "file list task renders no Jinja into the shell" "found {{ or {% in the shell body" ;;
    *) ok "file list task renders no Jinja into the shell" ;;
esac
keys="$(python3 "$here/extract.py" env-keys "$remove_yml" "$list_task" | tr '\n' ' ')"
if [ "$keys" = "SLURM_REMOVE_FILE_LIST HWLOC_PREFIX PMIX_PREFIX " ]; then
    ok "file list task passes the list and prefixes through environment:"
else
    no "file list task passes the list and prefixes through environment:" "environment keys: '$keys'"
fi
case "$body" in
    */tmp/*) no "file list task uses no fixed path under /tmp" "found /tmp/ in the shell body" ;;
    *) ok "file list task uses no fixed path under /tmp" ;;
esac

echo "file list removal"

# A full layout. Bystanders: files nobody listed, a directory that is not
# Slurm's and becomes empty, an empty Slurm-named directory that no listed
# file is in, and a directory whose name only starts like the hwloc prefix.
d="$(new_case layout)"
make_listed "$d" \
    /usr/local/bin/sinfo /usr/local/sbin/slurmd /usr/local/lib/libslurm.so.42 \
    /usr/local/lib/slurm/auth_munge.so /usr/local/lib/slurm/src/sattach/sattach.wrapper.c \
    /usr/local/include/slurm/slurm.h /usr/local/share/doc/slurm-26.05/html/index.html \
    /opt/deepops/hwloc/lib/libhwloc.so /opt/deepops/hwloc/bin/lstopo \
    /opt/deepops/hwloc-extra/lib/libextra.so /opt/deepops/pmix/lib/libpmix.so
ln -s libslurm.so.42 "$d/root/usr/local/lib/libslurm.so"
echo "$d/root/usr/local/lib/libslurm.so" >> "$d/build/slurm/installed-files.txt"
echo keep > "$d/root/usr/local/bin/other-tool"
echo keep > "$d/root/usr/local/lib/libother.so"
echo keep > "$d/root/usr/local/include/slurm/site-local.h"
mkdir -p "$d/root/var/spool/slurm-unrelated"
snapshot "$d/root" > "$d/before"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix/"
run_case "$d"
if [ "$rc" -eq 0 ]; then ok "layout: exits 0"; else no "layout: exits 0" "rc=$rc: $out"; fi
expect_removed "layout: only the listed files and the empty Slurm, hwloc and PMIx directories go" "$d" "$d/before" \
    /usr/local/bin/sinfo /usr/local/sbin/slurmd /usr/local/lib/libslurm.so.42 /usr/local/lib/libslurm.so \
    /usr/local/lib/slurm /usr/local/lib/slurm/auth_munge.so /usr/local/lib/slurm/src \
    /usr/local/lib/slurm/src/sattach /usr/local/lib/slurm/src/sattach/sattach.wrapper.c \
    /usr/local/include/slurm/slurm.h \
    /usr/local/share/doc/slurm-26.05 /usr/local/share/doc/slurm-26.05/html \
    /usr/local/share/doc/slurm-26.05/html/index.html \
    /opt/deepops/hwloc /opt/deepops/hwloc/lib /opt/deepops/hwloc/lib/libhwloc.so \
    /opt/deepops/hwloc/bin /opt/deepops/hwloc/bin/lstopo \
    /opt/deepops/hwloc-extra/lib/libextra.so \
    /opt/deepops/pmix /opt/deepops/pmix/lib /opt/deepops/pmix/lib/libpmix.so
if [ ! -e "$d/build/slurm/installed-files.txt" ]; then
    ok "layout: the file list is removed at the end"
else
    no "layout: the file list is removed at the end" "still there"
fi
tmp_is_empty "layout: the temporary list is removed" "$d"

# An empty list and a list without absolute paths change nothing and succeed.
d="$(new_case empty)"
make_listed "$d"
: > "$d/build/slurm/installed-files.txt"
mkdir -p "$d/root/usr/local/lib/slurm"
snapshot "$d/root" > "$d/before"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
run_case "$d"
if [ "$rc" -eq 0 ]; then ok "empty list: exits 0"; else no "empty list: exits 0" "rc=$rc: $out"; fi
expect_removed "empty list: nothing under the root is removed" "$d" "$d/before"

d="$(new_case norelative)"
make_listed "$d"
printf 'usr/local/lib/slurm/x.so\n\n# comment\n' > "$d/build/slurm/installed-files.txt"
mkdir -p "$d/root/usr/local/lib/slurm"
snapshot "$d/root" > "$d/before"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
run_case "$d"
if [ "$rc" -eq 0 ]; then ok "list without absolute paths: exits 0"; else no "list without absolute paths: exits 0" "rc=$rc: $out"; fi
expect_removed "list without absolute paths: nothing is removed" "$d" "$d/before"

# A prefix of / or "" must not make every parent directory Slurm's.
for prefix in / ''; do
    label="prefix '${prefix}'"
    d="$(new_case "prefix-${prefix:+root}${prefix:-empty}")"
    make_listed "$d" /usr/local/sbin/slurmd /usr/local/bin/sinfo /usr/local/lib/slurm/a.so
    snapshot "$d/root" > "$d/before"
    prepare_list_task "$d" "$prefix" "$prefix"
    run_case "$d"
    if [ "$rc" -eq 0 ]; then ok "$label: exits 0"; else no "$label: exits 0" "rc=$rc: $out"; fi
    expect_removed "$label: empty non-Slurm directories stay" "$d" "$d/before" \
        /usr/local/sbin/slurmd /usr/local/bin/sinfo /usr/local/lib/slurm /usr/local/lib/slurm/a.so
done

# Prefixes are literal: regex characters and quotes are only characters.
n=0
for dir in 'hw.loc+(1' "o'hw"; do
    n=$((n + 1))
    d="$(new_case "prefix-chars-$n")"
    make_listed "$d" "/opt/$dir/lib/x.so" /opt/hwXloc/lib/y.so
    snapshot "$d/root" > "$d/before"
    prepare_list_task "$d" "$d/root/opt/$dir" "$d/root/opt/deepops/pmix"
    run_case "$d"
    if [ "$rc" -eq 0 ]; then ok "prefix '$dir': exits 0"; else no "prefix '$dir': exits 0" "rc=$rc: $out"; fi
    expect_removed "prefix '$dir': matched as a literal string" "$d" "$d/before" \
        "/opt/$dir" "/opt/$dir/lib" "/opt/$dir/lib/x.so" /opt/hwXloc/lib/y.so
done

# A failing rm must fail the task, keep the list for the next run, and still
# clean up the temporary file. rm without -r refuses a directory, even as root.
d="$(new_case rmfails)"
make_listed "$d" /usr/local/lib/slurm/a.so /usr/local/lib/slurm/plugdir/b.so
echo "$d/root/usr/local/lib/slurm/plugdir" >> "$d/build/slurm/installed-files.txt"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
run_case "$d"
if [ "$rc" -ne 0 ]; then ok "rm fails: the task fails"; else no "rm fails: the task fails" "rc=0: $out"; fi
if [ -d "$d/root/usr/local/lib/slurm/plugdir" ]; then
    ok "rm fails: the listed directory is not removed"
else
    no "rm fails: the listed directory is not removed" "it is gone"
fi
if [ -f "$d/build/slurm/installed-files.txt" ]; then
    ok "rm fails: the file list is kept for the next run"
else
    no "rm fails: the file list is kept for the next run" "it is gone"
fi
tmp_is_empty "rm fails: the temporary list is removed" "$d"

# A permission error, then the same run again after it is fixed. Root ignores
# the mode bits, so this case needs an unprivileged user.
if [ "$(id -u)" -eq 0 ]; then
    skip "permission error, then a rerun" "running as root"
else
    d="$(new_case eacces)"
    make_listed "$d" /usr/local/sbin/slurmd /usr/local/lib/slurm/a.so
    chmod a-w "$d/root/usr/local/lib/slurm"
    prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
    run_case "$d"
    if [ "$rc" -ne 0 ]; then ok "permission error: the task fails"; else no "permission error: the task fails" "rc=0: $out"; fi
    if [ -f "$d/build/slurm/installed-files.txt" ]; then
        ok "permission error: the file list is kept"
    else
        no "permission error: the file list is kept" "it is gone"
    fi
    chmod u+w "$d/root/usr/local/lib/slurm"
    run_case "$d"
    if [ "$rc" -eq 0 ] && [ ! -e "$d/root/usr/local/lib/slurm" ] \
        && [ ! -e "$d/build/slurm/installed-files.txt" ]; then
        ok "permission error: a rerun finishes the removal"
    else
        no "permission error: a rerun finishes the removal" "rc=$rc: $out"
    fi
fi

# A run repeated after an interrupted one: some listed files and directories
# are already gone.
d="$(new_case rerun)"
make_listed "$d" /usr/local/lib/slurm/a.so /usr/local/lib/slurm/sub/b.so /usr/local/bin/sinfo
rm -rf "$d/root/usr/local/lib/slurm"
snapshot "$d/root" > "$d/before"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
run_case "$d"
if [ "$rc" -eq 0 ]; then ok "rerun: exits 0 when listed paths are already gone"; else no "rerun: exits 0 when listed paths are already gone" "rc=$rc: $out"; fi
expect_removed "rerun: the rest is removed" "$d" "$d/before" /usr/local/bin/sinfo

# A Slurm-named directory that is a symlink is left alone, and so is the
# directory it points to.
d="$(new_case symlink)"
mkdir -p "$d/root/data/real"
make_listed "$d" /usr/local/bin/sinfo
mkdir -p "$d/root/usr/local/lib"
ln -s ../../../data/real "$d/root/usr/local/lib/slurm"
echo x > "$d/root/data/real/a.so"
echo "$d/root/usr/local/lib/slurm/a.so" >> "$d/build/slurm/installed-files.txt"
snapshot "$d/root" > "$d/before"
prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
run_case "$d"
if [ "$rc" -eq 0 ]; then ok "symlinked directory: exits 0"; else no "symlinked directory: exits 0" "rc=$rc: $out"; fi
expect_removed "symlinked directory: the link and its target stay" "$d" "$d/before" \
    /usr/local/bin/sinfo /data/real/a.so

# Another user created /tmp/slurm-remove-files first, as a symlink to a file
# they want overwritten. The task must not write through it.
if [ -e "$hostile" ] || [ -L "$hostile" ]; then
    skip "pre-created $hostile" "it already exists on this host"
else
    d="$(new_case hostile)"
    make_listed "$d" /usr/local/bin/sinfo
    echo precious > "$d/victim"
    ln -s "$d/victim" "$hostile" && hostile_ours=1
    prepare_list_task "$d" "$d/root/opt/deepops/hwloc" "$d/root/opt/deepops/pmix"
    run_case "$d"
    if [ "$(cat "$d/victim")" = precious ]; then
        ok "pre-created $hostile: the file it points to is untouched"
    else
        no "pre-created $hostile: the file it points to is untouched" "victim now holds: $(head -c 200 "$d/victim" | tr '\n' ' ')"
    fi
    rm -f "$hostile"
    hostile_ours=0
fi

echo "make uninstall"
# $1 = case directory, $2 = exit status of the top-level "make uninstall"
make_build_tree() {
    mkdir -p "$1/build/slurm/contribs/pam_slurm_adopt"
    printf 'uninstall:\n\techo top >> %s; exit %s\n' "$1/log" "$2" > "$1/build/slurm/Makefile"
    printf 'uninstall:\n\techo pam >> %s\n' "$1/log" > "$1/build/slurm/contribs/pam_slurm_adopt/Makefile"
    python3 "$here/extract.py" script "$remove_yml" "$make_task" \
        "$(json slurm_build_dir "$1/build/slurm")" > "$1/run.sh"
}
d="$(new_case make-fails)"
make_build_tree "$d" 1
run_case "$d"
if [ "$rc" -ne 0 ]; then ok "make uninstall fails: the task fails"; else no "make uninstall fails: the task fails" "rc=0; ran: $(tr '\n' ' ' < "$d/log")"; fi
d="$(new_case make-ok)"
make_build_tree "$d" 0
run_case "$d"
if [ "$rc" -eq 0 ] && [ "$(tr '\n' ' ' < "$d/log")" = "top pam " ]; then
    ok "make uninstall succeeds: both uninstalls run"
else
    no "make uninstall succeeds: both uninstalls run" "rc=$rc; ran: $(tr '\n' ' ' < "$d/log")"
fi

echo "slurmstepd scope"
# With cgroup v2, slurmd keeps a "slurmstepd infinity" process in a systemd
# scope of its own, and stopping slurmd leaves that scope running. A fake
# systemctl on PATH stands in for systemd: $FAKE_UNITS lists the loaded units,
# one per line; "list-units" prints those that match its last argument (a
# glob, as systemctl reads it); "stop" appends the unit to $FAKE_LOG and
# removes it from $FAKE_UNITS, or exits with $FAKE_STOP_RC when that is set.
mkdir -p "$work/bin"
cat > "$work/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
case "$1" in
    list-units)
        pattern="${!#}"
        while IFS= read -r unit; do
            # shellcheck disable=SC2254
            case "$unit" in
                $pattern) printf '%s loaded active running %s\n' "$unit" "$unit" ;;
            esac
        done < "$FAKE_UNITS"
        ;;
    stop)
        unit="${!#}"
        echo "$unit" >> "$FAKE_LOG"
        if [ -n "${FAKE_STOP_RC-}" ]; then exit "$FAKE_STOP_RC"; fi
        grep -vxF -- "$unit" "$FAKE_UNITS" > "$FAKE_UNITS.new"
        mv "$FAKE_UNITS.new" "$FAKE_UNITS"
        ;;
    *)
        echo "fake systemctl: unexpected arguments: $*" >&2
        exit 64
        ;;
esac
EOF
chmod +x "$work/bin/systemctl"

# $1 = case name, rest = the loaded units; prints the case directory
new_scope_case() {
    local d="$work/scope-$1"
    shift
    mkdir -p "$d"
    : > "$d/units"
    if [ "$#" -gt 0 ]; then printf '%s\n' "$@" > "$d/units"; fi
    : > "$d/log"
    printf '%s\n' "$d"
}

# Run the scope task against the fake systemctl. Sets rc and out.
# $1 = case directory, $2 = exit status of "systemctl stop" (optional)
run_scope() {
    out="$(PATH="$work/bin:$PATH" FAKE_UNITS="$1/units" FAKE_LOG="$1/log" \
        FAKE_STOP_RC="${2-}" bash "$work/scope-task.sh" 2>&1)"
    rc=$?
}

# $1 = file; its lines joined with spaces
joined() { tr '\n' ' ' < "$1"; }

if ! python3 "$here/extract.py" script "$remove_yml" "$scope_task" '{}' \
        > "$work/scope-task.sh" 2> "$work/scope-task.err"; then
    no "scope: remove.yml stops the slurmstepd scope" "$(cat "$work/scope-task.err")"
else
    ok "scope: remove.yml stops the slurmstepd scope"

    names="$(python3 "$here/extract.py" names "$remove_yml")"
    position() { printf '%s\n' "$names" | grep -nxF -- "$1" | cut -d: -f1; }
    services_at="$(position "$services_task")"
    scope_at="$(position "$scope_task")"
    list_at="$(position "$list_task")"
    if [ "${services_at:-0}" -gt 0 ] && [ "${services_at:-0}" -lt "$scope_at" ] \
        && [ "$scope_at" -lt "${list_at:-0}" ]; then
        ok "scope: stopped after slurmd and before the Slurm files are removed"
    else
        no "scope: stopped after slurmd and before the Slurm files are removed" \
            "task positions: services ${services_at:-none}, scope $scope_at, file list ${list_at:-none}"
    fi

    d="$(new_scope_case running slurmstepd.scope session-3.scope docker-0123.scope)"
    run_scope "$d"
    if [ "$rc" -eq 0 ] && [ "$(joined "$d/log")" = "slurmstepd.scope " ]; then
        ok "running scope: it is stopped"
    else
        no "running scope: it is stopped" "rc=$rc; stopped: $(joined "$d/log"); $out"
    fi
    if [ "$(joined "$d/units")" = "session-3.scope docker-0123.scope " ]; then
        ok "running scope: other scopes are left alone"
    else
        no "running scope: other scopes are left alone" "left: $(joined "$d/units")"
    fi
    if [ "$out" = slurmstepd.scope ]; then
        ok "running scope: the stopped unit is printed, so the task reports a change"
    else
        no "running scope: the stopped unit is printed, so the task reports a change" "printed: $out"
    fi
    : > "$d/log"
    run_scope "$d"
    if [ "$rc" -eq 0 ] && [ ! -s "$d/log" ] && [ -z "$out" ]; then
        ok "running scope: a rerun stops nothing and prints nothing"
    else
        no "running scope: a rerun stops nothing and prints nothing" "rc=$rc; stopped: $(joined "$d/log"); $out"
    fi

    # Slurm built with --enable-multiple-slurmd names the scope after the node.
    d="$(new_scope_case multiple node1_slurmstepd.scope node2_slurmstepd.scope session-3.scope)"
    run_scope "$d"
    if [ "$rc" -eq 0 ] && [ "$(joined "$d/log")" = "node1_slurmstepd.scope node2_slurmstepd.scope " ]; then
        ok "multiple slurmd: every node's scope is stopped"
    else
        no "multiple slurmd: every node's scope is stopped" "rc=$rc; stopped: $(joined "$d/log"); $out"
    fi

    # cgroup v1, or a host that never ran slurmd.
    d="$(new_scope_case none session-3.scope)"
    run_scope "$d"
    if [ "$rc" -eq 0 ] && [ ! -s "$d/log" ] && [ -z "$out" ]; then
        ok "no scope: nothing is stopped and the task succeeds"
    else
        no "no scope: nothing is stopped and the task succeeds" "rc=$rc; stopped: $(joined "$d/log"); $out"
    fi

    d="$(new_scope_case stopfails slurmstepd.scope)"
    run_scope "$d" 1
    if [ "$rc" -ne 0 ]; then
        ok "stop fails: the task fails"
    else
        no "stop fails: the task fails" "rc=0; $out"
    fi
fi

echo "paths removed recursively"
if ! command -v ansible-playbook > /dev/null; then
    skip "path checks" "ansible-playbook not found"
elif ! python3 "$here/extract.py" task "$remove_yml" "$guard_task" > "$work/guard-task.yml" 2> /dev/null; then
    no "path checks: remove.yml checks the paths it removes recursively" "no task named '$guard_task'"
else
    {
        echo '- hosts: localhost'
        echo '  connection: local'
        echo '  gather_facts: false'
        echo '  tasks:'
        sed 's/^/    /' "$work/guard-task.yml"
    } > "$work/guard.yml"
    guard() {
        # $1 = value for hwloc_install_prefix; returns ansible-playbook's status
        json slurm_build_dir /opt/deepops/build/slurm pmix_build_dir /opt/deepops/build/pmix \
            hwloc_build_dir /opt/deepops/build/hwloc slurm_remove_stage_dir /opt/deepops/build/stage \
            pmix_install_prefix /opt/deepops/pmix hwloc_install_prefix "$1" \
            slurm_config_dir /etc/slurm slurm_user_home /local/slurm > "$work/guard-vars.json"
        (cd "$work" && ANSIBLE_NOCOLOR=1 ANSIBLE_LOCALHOST_WARNING=False \
            ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
            ansible-playbook -i localhost, -e @"$work/guard-vars.json" "$work/guard.yml" > "$work/guard.log" 2>&1)
    }
    for bad in '' / // relative/path; do
        if guard "$bad"; then
            no "path checks: '$bad' is refused" "the play passed"
        else
            ok "path checks: '$bad' is refused"
        fi
    done
    if guard /opt/deepops/hwloc; then
        ok "path checks: the defaults pass"
    else
        no "path checks: the defaults pass" "$(tail -5 "$work/guard.log")"
    fi
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
