#!/usr/bin/env bash
# Regression tests for scripts/airgap/bundle.sh and scripts/airgap/serve.sh.
#
# Neither script can run for real here: bundle.sh downloads tens of GB and
# serve.sh installs Docker. Commands that would reach the network or change the
# host are replaced by stubs on PATH, and each script runs from a copy of the
# repository layout under a temporary directory, so what runs is the real
# script.
#
# The bundle.sh cases need neither root nor Docker. The serve.sh cases need
# root on Ubuntu (the _apt user and /etc/os-release), so run them in a
# throwaway container:
#
#   tests/airgap/run-tests.sh
#   docker run --rm --network none -v "$PWD:/src:ro" ubuntu:24.04 bash /src/tests/airgap/run-tests.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pass=0
fail=0
skip=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2-}"; fail=$((fail + 1)); }
skipped() { printf '  skip %s (%s)\n' "$1" "$2"; skip=$((skip + 1)); }

# ---------------------------------------------------------------------------
# bundle.sh: where the bundle is written
# ---------------------------------------------------------------------------
# Step 1 of bundle.sh copies the checkout into OUT_DIR/deepops. The stubs let
# the script get past that copy and stop at the first container run (exit 42),
# which is far enough to tell whether the copy worked.
echo "bundle.sh -- OUT_DIR"

bundle_stubs() {
    # $1 = directory to place bin/ in
    mkdir -p "$1/bin"
    cat > "$1/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    info) exit 0 ;;
    run) echo "stub: docker run reached" >&2; exit 42 ;;
    *) exit 0 ;;
esac
STUB
    cat > "$1/bin/gpg" <<'STUB'
#!/usr/bin/env bash
case " $* " in
    *" --list-keys "*) echo "fpr:::::::::0123456789ABCDEF0123456789ABCDEF01234567:" ;;
    *" --export "*) echo "stub key" ;;
esac
exit 0
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' > "$1/bin/git"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$1/bin/curl"
    chmod +x "$1/bin/"*
}

# new_checkout DIR: a copy of the airgap scripts laid out as in the repository
new_checkout() {
    mkdir -p "$1/scripts/airgap"
    cp "$repo/scripts/airgap/"*.sh "$1/scripts/airgap/"
    echo marker > "$1/CHECKOUT_MARKER"
}

# run_bundle CASE_DIR CWD [VAR=VALUE...]: run the checkout's bundle.sh from CWD
run_bundle() {
    local case_dir=$1 cwd=$2; shift 2
    (cd "$cwd" && env PATH="$case_dir/bin:$PATH" UBUNTU_VERSION=22.04 \
        TARGET_KERNELS=5.15.0-1-generic "$@" bash "$case_dir/deepops/scripts/airgap/bundle.sh") 2>&1
}

c="$work/b-default"; bundle_stubs "$c"; new_checkout "$c/deepops"
out=$(run_bundle "$c" "$c/deepops"); rc=$?
if [ "$rc" = 42 ] && [ -f "$c/deepops-airgap-22.04/deepops/CHECKOUT_MARKER" ] \
   && [ ! -e "$c/deepops/deepops-airgap-22.04" ]; then
    ok "default OUT_DIR from the checkout root is written next to the checkout"
else
    no "default OUT_DIR from the checkout root is written next to the checkout" "rc=$rc out=$(printf '%s' "$out" | tail -1)"
fi

# refused CASE LABEL CWD WANT_ABSENT [VAR=VALUE...]: bundle.sh stops before it
# creates anything, and says why
refused() {
    local c=$1 label=$2 cwd=$3 absent=$4 out rc; shift 4
    out=$(run_bundle "$c" "$cwd" "$@"); rc=$?
    if [ "$rc" != 0 ] && [ "$rc" != 42 ] && printf '%s' "$out" | grep -q 'ERROR: .*checkout' \
       && [ ! -e "$absent" ] && [ -f "$c/deepops/CHECKOUT_MARKER" ]; then
        ok "$label"
    else
        no "$label" "rc=$rc exists=$([ -e "$absent" ] && echo yes || echo no) out=$(printf '%s' "$out" | tail -1)"
    fi
}

c="$work/b-inside"; bundle_stubs "$c"; new_checkout "$c/deepops"
refused "$c" "OUT_DIR inside the checkout is refused" "$c" "$c/deepops/out" OUT_DIR="$c/deepops/out"

c="$work/b-relative"; bundle_stubs "$c"; new_checkout "$c/deepops"
refused "$c" "relative OUT_DIR that lands inside the checkout is refused" "$c/deepops" "$c/deepops/out" OUT_DIR=out

c="$work/b-same"; bundle_stubs "$c"; new_checkout "$c/deepops"
refused "$c" "OUT_DIR equal to the checkout is refused" "$c" "$c/deepops/deepops" OUT_DIR="$c/deepops"

c="$work/b-symlink"; bundle_stubs "$c"; new_checkout "$c/deepops"; ln -s "$c/deepops" "$c/link"
refused "$c" "OUT_DIR reaching into the checkout through a symlink is refused" "$c" "$c/deepops/out" OUT_DIR="$c/link/out"

# RESUME=1 deletes OUT_DIR/deepops before copying. With OUT_DIR set to the
# directory holding a checkout named deepops, that is the checkout itself.
c="$work/b-resume"; bundle_stubs "$c"; new_checkout "$c/deepops"
refused "$c" "RESUME=1 never deletes a checkout that sits at OUT_DIR/deepops" "$c" "$c/nonexistent" OUT_DIR="$c" RESUME=1

# ---------------------------------------------------------------------------
# serve.sh: installing Docker from the bundle, and temporary files
# ---------------------------------------------------------------------------
# serve.sh must run as root on Ubuntu and reads /etc/os-release, and the
# permission cases need the real _apt user. Elsewhere these cases skip.
echo
echo "serve.sh -- _apt access and temporary files"

serve_ready() {
    [ "$(id -u)" = 0 ] || { echo "not root"; return 1; }
    [ -r /etc/os-release ] && grep -q '^ID=ubuntu$' /etc/os-release || { echo "not Ubuntu"; return 1; }
    id -u _apt >/dev/null 2>&1 || { echo "no _apt user"; return 1; }
    command -v runuser >/dev/null || { echo "no runuser"; return 1; }
    ! command -v docker >/dev/null || { echo "docker is installed, serve.sh would skip the install"; return 1; }
}

# new_bundle DIR: the parts of an unpacked bundle serve.sh reads, readable by
# everyone, with serve.sh copied in
new_bundle() {
    local codename
    codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
    mkdir -p "$1/mirror/apt/$codename/base" "$1/images"
    printf 'codename=%s\ndocker_version=28.3.3\ncontainerd_version=1.6.32-1\n' "$codename" > "$1/MANIFEST"
    echo "stub keyring" > "$1/mirror/apt/deepops-airgap.gpg"
    echo "stub InRelease" > "$1/mirror/apt/$codename/base/InRelease"
    : > "$1/images/nginx.tar"; : > "$1/images/registry.tar"
    printf 'nginx.tar nginx:1 library/nginx:1\nregistry.tar registry:2 library/registry:2\n' > "$1/images/images.txt"
    cp "$repo/scripts/airgap/serve.sh" "$1/serve.sh"
    chmod -R a+rX "$1"
}

# serve_stubs CASE_DIR: apt-get that logs its subcommand and exits $APT_RC;
# curl that always answers. A docker stub is added only by cases that need one.
serve_stubs() {
    mkdir -p "$1/bin" "$1/tmp"
    cat > "$1/bin/apt-get" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in update|install) echo "\$a" >> "$1/apt.log" ;; esac; done
exit "\${APT_RC:-0}"
STUB
    printf '#!/usr/bin/env bash\necho "{}"\n' > "$1/bin/curl"
    chmod +x "$1/bin/"*
}

# docker_stub CASE_DIR LOAD_OUTPUT: docker whose "load" prints LOAD_OUTPUT
docker_stub() {
    cat > "$1/bin/docker" <<STUB
#!/usr/bin/env bash
case "\$1" in
    load) [ -z "$2" ] || echo "$2" ;;
    ps) ;;
    *) ;;
esac
exit 0
STUB
    chmod +x "$1/bin/docker"
}

# run_serve CASE_DIR BUNDLE_DIR [VAR=VALUE...]
run_serve() {
    local c=$1 b=$2; shift 2
    env PATH="$c/bin:$PATH" TMPDIR="$c/tmp" REGISTRY_DATA="$c/registry" "$@" bash "$b/serve.sh" 10.0.0.5 2>&1
}

if reason=$(serve_ready); then
    # mktemp -d made the work directory 0700. Open it so that only the cases
    # that close a directory on purpose are unreadable to _apt.
    chmod 0755 "$work"
    # A bundle unpacked under a directory only root can enter, as under /root.
    c="$work/s-private"; serve_stubs "$c"; mkdir -p "$c/private"; new_bundle "$c/private/bundle"; chmod 0700 "$c/private"
    out=$(run_serve "$c" "$c/private/bundle"); rc=$?
    if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'ERROR: user _apt cannot read' && [ ! -e "$c/apt.log" ]; then
        ok "bundle under a directory _apt cannot enter: stops before apt with the cause"
    else
        no "bundle under a directory _apt cannot enter: stops before apt with the cause" \
           "rc=$rc apt=$(cat "$c/apt.log" 2>/dev/null | tr '\n' ' ') out=$(printf '%s' "$out" | tail -1)"
    fi

    c="$work/s-keyring"; serve_stubs "$c"; new_bundle "$c/bundle"; chmod 0600 "$c/bundle/mirror/apt/deepops-airgap.gpg"
    out=$(run_serve "$c" "$c/bundle"); rc=$?
    if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'ERROR: user _apt cannot read .*deepops-airgap.gpg' && [ ! -e "$c/apt.log" ]; then
        ok "keyring _apt cannot read: stops before apt with the cause"
    else
        no "keyring _apt cannot read: stops before apt with the cause" \
           "rc=$rc apt=$(cat "$c/apt.log" 2>/dev/null | tr '\n' ' ') out=$(printf '%s' "$out" | tail -1)"
    fi

    # Readable bundle: the check passes and apt runs. docker is still missing
    # afterwards (apt-get is a stub), so serve.sh stops at "docker info".
    c="$work/s-readable"; serve_stubs "$c"; new_bundle "$c/bundle"
    out=$(run_serve "$c" "$c/bundle"); rc=$?
    if [ "$(tr '\n' ' ' < "$c/apt.log" 2>/dev/null)" = "update install " ] && printf '%s' "$out" | grep -q 'docker is installed but not running'; then
        ok "readable bundle: apt update and install run"
    else
        no "readable bundle: apt update and install run" "rc=$rc out=$(printf '%s' "$out" | tail -1)"
    fi

    c="$work/s-aptfail"; serve_stubs "$c"; new_bundle "$c/bundle"
    out=$(run_serve "$c" "$c/bundle" APT_RC=100); rc=$?
    left=$(ls -A "$c/tmp")
    if [ "$rc" = 100 ] && grep -q update "$c/apt.log" 2>/dev/null && [ -z "$left" ]; then
        ok "apt-get failure leaves no temporary files"
    else
        no "apt-get failure leaves no temporary files" "rc=$rc left in TMPDIR: $left out=$(printf '%s' "$out" | tail -1)"
    fi

    c="$work/s-loadfail"; serve_stubs "$c"; docker_stub "$c" ""; new_bundle "$c/bundle"
    out=$(run_serve "$c" "$c/bundle"); rc=$?
    left=$(ls -A "$c/tmp")
    if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'printed no image name' && [ -z "$left" ]; then
        ok "image load failure leaves no temporary files"
    else
        no "image load failure leaves no temporary files" "rc=$rc left in TMPDIR: $left out=$(printf '%s' "$out" | tail -1)"
    fi

    c="$work/s-success"; serve_stubs "$c"; docker_stub "$c" "Loaded image: docker.io/library/nginx:1"; new_bundle "$c/bundle"
    out=$(run_serve "$c" "$c/bundle"); rc=$?
    left=$(ls -A "$c/tmp")
    if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'mirror ready' && [ -z "$left" ]; then
        ok "successful run leaves no temporary files"
    else
        no "successful run leaves no temporary files" "rc=$rc left in TMPDIR: $left out=$(printf '%s' "$out" | tail -1)"
    fi
else
    skipped "serve.sh cases" "$reason"
fi

echo
printf '%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
[ "$fail" = 0 ]
