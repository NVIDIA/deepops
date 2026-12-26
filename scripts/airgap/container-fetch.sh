#!/usr/bin/env bash
# Runs inside an ubuntu:<version> container started by bundle.sh.
# Resolves and downloads every apt package the Slurm deployment needs, splits
# them into the repositories DeepOps expects (base, docker, cuda,
# libnvidia-container), indexes and signs them, downloads the controller's
# Python wheels and installs the Galaxy roles and collections into /deepops.
#
# Inputs (environment): NVIDIA_DRIVER_BRANCH CUDA_PACKAGE DCGM_PACKAGE
#   DOCKER_VERSION CONTAINERD_VERSION TARGET_KERNELS KEY_FPR HOST_UID HOST_GID
#   ANSIBLE_VERSION ANSIBLE_LINT_VERSION JINJA2_VERSION JMESPATH_VERSION
#   MARKUPSAFE_VERSION
# Mounts: /airgap (scripts, read only), /out (bundle mirror dir),
#   /deepops (bundle copy of the repository), /gnupg (signing key)
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

. /etc/os-release
CODENAME="${VERSION_CODENAME}"
CUDA_DIR="ubuntu${VERSION_ID//./}/x86_64"
APT_OUT="/out/apt/${CODENAME}"
WORK=/tmp/fetch
mkdir -p "${WORK}"

log() { echo "[container-fetch] $*"; }
die() { echo "[container-fetch] ERROR: $*" >&2; exit 1; }

log "preparing tools on Ubuntu ${VERSION_ID} (${CODENAME})"
apt-get update -q
apt-get install -yq --no-install-recommends ca-certificates curl gnupg dpkg-dev apt-utils python3-venv python3-pip git >/dev/null

# Third-party repositories, the same ones DeepOps adds online.
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o /etc/apt/keyrings/nvidia-container-toolkit.gpg
echo "deb [signed-by=/etc/apt/keyrings/nvidia-container-toolkit.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/amd64 /" \
    > /etc/apt/sources.list.d/nvidia-container-toolkit.list
curl -fsSL -o "${WORK}/cuda-keyring.deb" "https://developer.download.nvidia.com/compute/cuda/repos/${CUDA_DIR}/cuda-keyring_1.1-1_all.deb"

# resolve PKG...: print the dependency closure (package names) of PKG...
resolve() {
    apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts \
        --no-breaks --no-replaces --no-enhances "$@" \
        | grep -E '^[a-zA-Z0-9]' | sort -u
}

# uris NAME[=VERSION]...: print "URL FILENAME" for each package candidate.
# Batches of 200; a batch that fails (one unknown name) is retried per package
# so a single virtual package cannot drop the whole batch.
uris() {
    local batch
    printf '%s\n' "$@" | while mapfile -t -n 200 batch && [ ${#batch[@]} -gt 0 ]; do
        if ! apt-get download --print-uris -q "${batch[@]}" 2>>"${WORK}/uris.err"; then
            for p in "${batch[@]}"; do
                apt-get download --print-uris -q "${p}" 2>>"${WORK}/uris.err" \
                    || echo "[container-fetch] skipped (no candidate): ${p}" >&2
            done
        fi
    done | tr -d "'" | awk '{print $1, $2}'
}

# real_names PKG...: replace purely virtual names (for example
# libmariadbclient-dev-compat on jammy) with the packages that provide them
real_names() {
    for p in "$@"; do
        # apt-cache show exits 0 with no output for a purely virtual name
        if [ -n "$(apt-cache show --no-all-versions "${p%%=*}" 2>/dev/null)" ]; then
            echo "${p}"
        else
            apt-cache showpkg "${p}" | awk '/^Reverse Provides:/ {f=1; next} f && NF {print $1}' | sort -u
        fi
    done
}

# require_files DIR PKG...: every requested top-level package must have a deb
require_files() {
    local dir=$1; shift
    local missing=()
    for p in "$@"; do
        local name="${p%%=*}"
        compgen -G "${dir}/${name}_*.deb" >/dev/null || missing+=("${p}")
    done
    [ ${#missing[@]} -eq 0 ] || die "not downloaded (wrong name, version or kernel?): ${missing[*]}"
}

# Requested packages ----------------------------------------------------------
mapfile -t BASE_PKGS < <(sed -e 's/#.*//' -e "s/@DRIVER@/${NVIDIA_DRIVER_BRANCH}/g" /airgap/packages.txt | awk 'NF')
for k in ${TARGET_KERNELS}; do
    BASE_PKGS+=("linux-headers-${k}" "linux-tools-${k}")
done
DOCKER_PIN="5:${DOCKER_VERSION}-1~ubuntu.${VERSION_ID}~${CODENAME}"
DOCKER_PKGS=("docker-ce=${DOCKER_PIN}" "docker-ce-cli=${DOCKER_PIN}" "containerd.io=${CONTAINERD_VERSION}")
TOOLKIT_PKGS=(nvidia-container-toolkit nvidia-container-runtime)
CUDA_PKGS=("${CUDA_PACKAGE}" "${DCGM_PACKAGE}")
# Open kernel module driver (nvidia_driver_ubuntu_use_open_kernel_modules) and
# Fabric Manager for NVSwitch systems. The open packages conflict with the
# proprietary ones in packages.txt, so they are resolved on their own.
D_PKG="${NVIDIA_DRIVER_BRANCH}-server"
OPEN_PKGS=("nvidia-headless-${D_PKG}-open" "nvidia-headless-no-dkms-${D_PKG}-open" "nvidia-kernel-source-${D_PKG}-open"
    "nvidia-utils-${D_PKG}" "nvidia-fabricmanager-${NVIDIA_DRIVER_BRANCH}" "libnvidia-nscq-${NVIDIA_DRIVER_BRANCH}")

# Phase 1: everything except CUDA. Online, the driver is installed before the
# CUDA repository exists, so its dependencies must come from Ubuntu.
apt-get update -q
# Capture first: "cmd | grep -q" under pipefail fails when grep exits early.
docker_versions=$(apt-cache madison docker-ce)
containerd_versions=$(apt-cache madison containerd.io)
grep -F " ${DOCKER_PIN} " <<<"${docker_versions}" >/dev/null || die "docker-ce ${DOCKER_PIN} not found in download.docker.com"
grep -F " ${CONTAINERD_VERSION} " <<<"${containerd_versions}" >/dev/null || die "containerd.io ${CONTAINERD_VERSION} not found"
log "resolving base, docker and container toolkit packages"
mapfile -t BASE_PKGS < <(real_names "${BASE_PKGS[@]}")
{
    resolve "${BASE_PKGS[@]}" docker-ce docker-ce-cli containerd.io "${TOOLKIT_PKGS[@]}" \
        | grep -vxE 'docker-ce|docker-ce-cli|containerd.io'
    printf '%s\n' "${DOCKER_PKGS[@]}"
} > "${WORK}/phase1.txt"
log "resolving open kernel module driver and Fabric Manager packages"
resolve "${OPEN_PKGS[@]}" >> "${WORK}/phase1.txt"
sort -u -o "${WORK}/phase1.txt" "${WORK}/phase1.txt"
mapfile -t P1 < "${WORK}/phase1.txt"
# Take the download URLs now, before the CUDA repository can win candidates.
uris "${P1[@]}" > "${WORK}/uris1.txt"

# Phase 2: CUDA toolkit and DCGM with the CUDA repository enabled.
# The driver version comes from Ubuntu; libnvsdm (NVLink 5) must match it exactly.
DRIVER_VERSION=$(apt-cache policy "nvidia-headless-no-dkms-${D_PKG}" | awk '/Candidate:/{print $2}' | sed 's/-.*//')
[ -n "${DRIVER_VERSION}" ] || die "cannot tell the version of nvidia-headless-no-dkms-${D_PKG}"
dpkg -i "${WORK}/cuda-keyring.deb" >/dev/null
apt-get update -q
nvsdm_versions=$(apt-cache madison libnvsdm)
NVSDM_VERSION=$(awk -v v="${DRIVER_VERSION}-" 'index($3, v) == 1 {print $3; exit}' <<<"${nvsdm_versions}")
[ -n "${NVSDM_VERSION}" ] || die "no libnvsdm ${DRIVER_VERSION} in the CUDA repository (driver ${DRIVER_VERSION})"
CUDA_PKGS+=(nvlsm "libnvsdm=${NVSDM_VERSION}")
log "resolving CUDA packages (${CUDA_PKGS[*]})"
resolve "${CUDA_PKGS[@]}" > "${WORK}/phase2.txt"
# resolve prints names only, and uris downloads each name's candidate: put the
# libnvsdm pin back, or the newest libnvsdm (another driver branch) is fetched.
sed -i "s/^libnvsdm\$/libnvsdm=${NVSDM_VERSION}/" "${WORK}/phase2.txt"
mapfile -t P2 < "${WORK}/phase2.txt"
uris "${P2[@]}" > "${WORK}/uris2.txt"

# Download and split by origin ------------------------------------------------
sort -u "${WORK}/uris1.txt" "${WORK}/uris2.txt" > "${WORK}/uris.txt"
[ -s "${WORK}/uris.txt" ] || { cat "${WORK}/uris.err" >&2; die "no package URIs resolved"; }
mkdir -p "${APT_OUT}"/{base,docker/pool,cuda,libnvidia-container/stable/deb/amd64}
log "downloading $(wc -l < "${WORK}/uris.txt") packages"
while read -r url fname; do
    # apt-get keeps the epoch as "%3a" in file names; nginx would decode it in
    # request URLs and miss the file, so store it without the percent sign.
    fname="${fname//%3a/_}"
    case "${url}" in
        https://download.docker.com/*) dest="${APT_OUT}/docker/pool" ;;
        https://developer.download.nvidia.com/*) dest="${APT_OUT}/cuda" ;;
        https://nvidia.github.io/*) dest="${APT_OUT}/libnvidia-container/stable/deb/amd64" ;;
        *) dest="${APT_OUT}/base" ;;
    esac
    [ -s "${dest}/${fname}" ] || echo "${url} ${dest}/${fname}"
done < "${WORK}/uris.txt" > "${WORK}/todo.txt"
# Write to .part and rename, so an interrupted download is never taken for a
# complete file. --retry-all-errors also retries connection resets.
# -C - resumes from the .part file on every retry (and on a RESUME=1 rerun):
# large CUDA debs (DCGM is about 900 MB) often arrive cut short.
xargs -r -P 4 -n 2 sh -c 'curl -fsSL -C - --retry 10 --retry-all-errors --retry-delay 5 -o "$2.part" "$1" && mv "$2.part" "$2" || { echo "download failed: $1" >&2; exit 255; }' _ < "${WORK}/todo.txt"

# serve.sh installs docker on the mirror host from file:// repositories
cp -n "${APT_OUT}"/docker/pool/*.deb "${APT_OUT}/base/" 2>/dev/null || true

require_files "${APT_OUT}/base" "${BASE_PKGS[@]}"
require_files "${APT_OUT}/docker/pool" "${DOCKER_PKGS[@]}"
require_files "${APT_OUT}/libnvidia-container/stable/deb/amd64" "${TOOLKIT_PKGS[@]}"
compgen -G "${APT_OUT}/cuda/libnvsdm_${NVSDM_VERSION}_*.deb" >/dev/null \
    || die "libnvsdm ${NVSDM_VERSION} (matching driver ${DRIVER_VERSION}) was not downloaded"
for p in "${CUDA_PKGS[@]}"; do
    p="${p%%=*}"
    compgen -G "${APT_OUT}/cuda/${p}_*.deb" >/dev/null || compgen -G "${APT_OUT}/base/${p}_*.deb" >/dev/null \
        || die "not downloaded: ${p}"
done

# Index and sign ---------------------------------------------------------------
export GNUPGHOME=/gnupg
sign() { # sign DIR: write InRelease and Release.gpg next to DIR/Release
    gpg --batch --yes --local-user "${KEY_FPR}" --clearsign -o "$1/InRelease" "$1/Release"
    gpg --batch --yes --local-user "${KEY_FPR}" -abs -o "$1/Release.gpg" "$1/Release"
}
flat_repo() { # flat_repo DIR: "deb <url>/DIR ./" style repository
    (cd "$1" && dpkg-scanpackages --multiversion . /dev/null 2>/dev/null > Packages \
        && gzip -9kf Packages && apt-ftparchive release . > Release)
    sign "$1"
}
log "indexing repositories"
flat_repo "${APT_OUT}/base"
flat_repo "${APT_OUT}/cuda"
flat_repo "${APT_OUT}/libnvidia-container/stable/deb/amd64"
D="${APT_OUT}/docker"
mkdir -p "${D}/dists/${CODENAME}/stable/binary-amd64"
(cd "${D}" && dpkg-scanpackages --multiversion pool /dev/null 2>/dev/null > "dists/${CODENAME}/stable/binary-amd64/Packages" \
    && gzip -9kf "dists/${CODENAME}/stable/binary-amd64/Packages" \
    && apt-ftparchive -o APT::FTPArchive::Release::Suite="${CODENAME}" \
        -o APT::FTPArchive::Release::Codename="${CODENAME}" \
        -o APT::FTPArchive::Release::Components=stable \
        -o APT::FTPArchive::Release::Architectures=amd64 \
        release "dists/${CODENAME}" > "${WORK}/Release" && mv "${WORK}/Release" "dists/${CODENAME}/Release")
sign "${D}/dists/${CODENAME}"

# Python wheels for scripts/setup.sh --------------------------------------------
log "downloading Python wheels for Python $(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
python3 -m venv "${WORK}/venv"
PIPV="${WORK}/venv/bin/pip"
WHEELS="/out/wheels/${CODENAME}"
mkdir -p "${WHEELS}"
REQS=(pip setuptools wheel packaging "ansible==${ANSIBLE_VERSION}" "ansible-lint==${ANSIBLE_LINT_VERSION}"
      "Jinja2==${JINJA2_VERSION}" netaddr ruamel.yaml PyMySQL passlib paramiko
      "jmespath==${JMESPATH_VERSION}" "MarkupSafe==${MARKUPSAFE_VERSION}" selinux)
"${PIPV}" download -q -d "${WHEELS}" "${REQS[@]}"
# Prove the wheel set is complete: install it with no index at all.
"${PIPV}" install -q --no-index --find-links "${WHEELS}" "${REQS[@]}"

# Galaxy roles and collections ------------------------------------------------
log "installing Galaxy roles and collections into the bundle"
(cd /deepops && "${WORK}/venv/bin/ansible-galaxy" collection install -p collections --force -r roles/requirements.yml >/dev/null \
    && "${WORK}/venv/bin/ansible-galaxy" role install -p roles/galaxy --force -r roles/requirements.yml >/dev/null)

chown -R "${HOST_UID}:${HOST_GID}" /out /deepops/collections /deepops/roles/galaxy
log "done"
