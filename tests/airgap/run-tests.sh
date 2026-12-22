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

echo
printf '%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
[ "$fail" = 0 ]
