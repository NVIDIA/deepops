#!/usr/bin/env bash
# Build an offline bundle for deploying a DeepOps Slurm cluster on
# air-gapped Ubuntu nodes. Run on a Linux host with Internet access and
# Docker. See docs/airgap/slurm-cluster.md.
#
#   TARGET_KERNELS="$(ssh node1 uname -r)" UBUNTU_VERSION=22.04 \
#       ./scripts/airgap/bundle.sh
#
# Output: OUT_DIR (default deepops-airgap-<ubuntu> next to this checkout; it
# must be outside the checkout, which is copied into it) containing
#   deepops/        this repository with Galaxy content and kubespray vendored
#   mirror/         apt repositories, source tarballs (served by serve.sh)
#   images/         container image archives and images.txt
#   wheels/         Python wheels for scripts/setup.sh
#   airgap.yml      extra-vars file for every playbook run
#   serve.sh        starts the HTTP mirror and the registry on the mirror host
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

UBUNTU_VERSION="${UBUNTU_VERSION:-22.04}"
TARGET_KERNELS="${TARGET_KERNELS:-}"
# Outside ROOT_DIR: the bundle holds a copy of ROOT_DIR (see the guard below).
OUT_DIR="${OUT_DIR:-$(dirname "${ROOT_DIR}")/deepops-airgap-${UBUNTU_VERSION}}"
NVIDIA_DRIVER_BRANCH="${NVIDIA_DRIVER_BRANCH:-580}"
CUDA_PACKAGE="${CUDA_PACKAGE:-cuda-toolkit-13-0}"     # becomes cuda_version
DCGM_PACKAGE="${DCGM_PACKAGE:-datacenter-gpu-manager}" # roles/nvidia_dcgm dcgm_pkg_name
DOCKER_VERSION="${DOCKER_VERSION:-28.3.3}"            # kubespray docker_version 28.3
CONTAINERD_VERSION="${CONTAINERD_VERSION:-1.6.32-1}"   # kubespray docker_containerd_version 1.6.32
WITH_HPCSDK="${WITH_HPCSDK:-0}"                        # 1 = include the NVIDIA HPC SDK (several GB)
RESUME="${RESUME:-0}"                                  # 1 = reuse apt packages already in OUT_DIR

# Versions scripts/setup.sh installs; keep in sync with that file.
ANSIBLE_VERSION="${ANSIBLE_VERSION:-10.7.0}"
ANSIBLE_LINT_VERSION="${ANSIBLE_LINT_VERSION:-26.1.1}"
JINJA2_VERSION="${JINJA2_VERSION:-3.1.5}"
JMESPATH_VERSION="${JMESPATH_VERSION:-1.1.0}"
MARKUPSAFE_VERSION="${MARKUPSAFE_VERSION:-3.0.2}"
# docker run -e VAR passes only exported variables into the fetch container.
export NVIDIA_DRIVER_BRANCH CUDA_PACKAGE DCGM_PACKAGE DOCKER_VERSION CONTAINERD_VERSION TARGET_KERNELS \
    ANSIBLE_VERSION ANSIBLE_LINT_VERSION JINJA2_VERSION JMESPATH_VERSION MARKUPSAFE_VERSION

log() { echo "[bundle] $*"; }
die() { echo "[bundle] ERROR: $*" >&2; exit 1; }

case "${UBUNTU_VERSION}" in
    22.04) CODENAME=jammy ;;
    24.04) CODENAME=noble ;;
    *) die "UBUNTU_VERSION must be 22.04 or 24.04 (got ${UBUNTU_VERSION})" ;;
esac
[ -n "${TARGET_KERNELS}" ] || die "set TARGET_KERNELS to 'uname -r' of the target nodes (space separated); linux-headers and linux-tools must match the running kernel"

# abspath PATH: absolute path with symlinks resolved; PATH need not exist yet.
abspath() {
    local p=$1 rest=""
    [[ "${p}" == /* ]] || p="${PWD}/${p}"
    while [ ! -d "${p}" ]; do rest="/$(basename "${p}")${rest}"; p=$(dirname "${p}"); done
    echo "$(cd "${p}" && pwd -P)${rest}"
}
# inside PATH DIR: true when PATH is DIR or below it
inside() { [ "${1}" = "${2}" ] || [[ "${1}" == "${2%/}/"* ]]; }
# Step 1 copies ROOT_DIR to OUT_DIR/deepops, and RESUME=1 deletes that copy
# first. An OUT_DIR inside ROOT_DIR makes cp copy a directory into itself; a
# checkout at OUT_DIR/deepops would be deleted.
OUT_DIR=$(abspath "${OUT_DIR}")
ROOT_REAL=$(cd "${ROOT_DIR}" && pwd -P)
inside "${OUT_DIR}" "${ROOT_REAL}" && die "OUT_DIR (${OUT_DIR}) is inside the DeepOps checkout ${ROOT_REAL}; set OUT_DIR to a directory outside it"
inside "${ROOT_REAL}" "${OUT_DIR}/deepops" && die "the DeepOps checkout ${ROOT_REAL} is OUT_DIR/deepops, which the bundle overwrites; set OUT_DIR to another directory"
for c in docker git curl gpg; do command -v "${c}" >/dev/null || die "'${c}' is required on the bundle host"; done
docker info >/dev/null 2>&1 || die "docker is not running or not usable by this user"
if [ -e "${OUT_DIR}" ]; then
    [ "${RESUME}" = "1" ] || die "${OUT_DIR} already exists; remove it, set OUT_DIR, or set RESUME=1 to keep its downloaded apt packages"
    # Keep only the downloaded debs; everything else (repository copy, key,
    # indexes, files, images) is rebuilt so the result matches a fresh run.
    log "RESUME=1: reusing apt packages in ${OUT_DIR}/mirror/apt/${CODENAME}"
    rm -rf "${OUT_DIR}/deepops" "${OUT_DIR}/images" "${OUT_DIR}/wheels" "${OUT_DIR}/mirror/files" \
        "${OUT_DIR}/mirror/wheels" "${OUT_DIR}/mirror/nvidia-docker" "${OUT_DIR}"/mirror/apt/deepops-airgap.* \
        "${OUT_DIR}/airgap.yml" "${OUT_DIR}/serve.sh" "${OUT_DIR}/MANIFEST" "${OUT_DIR}.work"
fi

# qualify IMAGE: fully qualified reference. podman refuses ambiguous short
# names without a TTY, and docker accepts the qualified form too.
qualify() {
    local ref=$1 first=${1%%/*}
    if [[ "${ref}" == */* && ( "${first}" == *.* || "${first}" == *:* || "${first}" == localhost ) ]]; then
        echo "${ref}"
    elif [[ "${ref}" == */* ]]; then
        echo "docker.io/${ref}"
    else
        echo "docker.io/library/${ref}"
    fi
}

# role_default ROLE_DEFAULTS_FILE KEY: value of KEY in a defaults file
role_default() {
    local v
    v=$(grep -m1 -E "^${2}:" "${1}" | sed -E "s/^${2}:[[:space:]]*//; s/^[\"']//; s/[\"'][[:space:]]*$//")
    [ -n "${v}" ] || die "${2} not found in ${1}"
    echo "${v}"
}

mkdir -p "${OUT_DIR}"/{mirror/apt,mirror/files,images,wheels}
WORK="${OUT_DIR}.work"
mkdir -p "${WORK}"
trap 'rm -rf "${WORK}"' EXIT

# 1. Repository copy with kubespray vendored --------------------------------------
log "copying ${ROOT_DIR} to ${OUT_DIR}/deepops"
git -C "${ROOT_DIR}" submodule update --init submodules/kubespray
cp -a "${ROOT_DIR}" "${OUT_DIR}/deepops"
rm -rf "${OUT_DIR}/deepops/collections" "${OUT_DIR}/deepops/roles/galaxy"
mkdir -p "${OUT_DIR}/deepops/collections" "${OUT_DIR}/deepops/roles/galaxy"

# 2. Signing key for the bundle's apt repositories -------------------------------
export GNUPGHOME="${WORK}/gnupg"
mkdir -p "${GNUPGHOME}" && chmod 700 "${GNUPGHOME}"
gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-gen-key "DeepOps air-gap mirror $(date +%Y%m%d)" rsa3072 sign never
KEY_FPR=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr:/ {print $10; exit}')
gpg --batch --armor --export "${KEY_FPR}" > "${OUT_DIR}/mirror/apt/deepops-airgap.asc"
gpg --batch --export "${KEY_FPR}" > "${OUT_DIR}/mirror/apt/deepops-airgap.gpg"
log "apt signing key ${KEY_FPR}"

# 3. apt repositories, wheels, Galaxy content (inside ubuntu:<version>) ----------
log "fetching apt packages and wheels in ubuntu:${UBUNTU_VERSION}"
docker run --rm --security-opt label=disable \
    -e NVIDIA_DRIVER_BRANCH -e CUDA_PACKAGE -e DCGM_PACKAGE -e DOCKER_VERSION -e CONTAINERD_VERSION \
    -e TARGET_KERNELS -e KEY_FPR="${KEY_FPR}" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    -e ANSIBLE_VERSION -e ANSIBLE_LINT_VERSION -e JINJA2_VERSION -e JMESPATH_VERSION -e MARKUPSAFE_VERSION \
    -v "${SCRIPT_DIR}:/airgap:ro" -v "${OUT_DIR}/mirror:/out" -v "${OUT_DIR}/deepops:/deepops" \
    -v "${GNUPGHOME}:/gnupg" \
    "$(qualify "ubuntu:${UBUNTU_VERSION}")" bash /airgap/container-fetch.sh
mv "${OUT_DIR}/mirror/wheels/${CODENAME}" "${OUT_DIR}/wheels/${CODENAME}"
rmdir "${OUT_DIR}/mirror/wheels"

# 4. Source tarballs and debs fetched by roles -------------------------------------
D="${OUT_DIR}/deepops/roles"
SLURM_VERSION=$(role_default "${D}/slurm/defaults/main.yml" slurm_version)
HWLOC_VERSION=$(role_default "${D}/slurm/defaults/main.yml" hwloc_version)
PMIX_VERSION=$(role_default "${D}/slurm/defaults/main.yml" pmix_version)
NHC_VERSION=$(role_default "${D}/nhc/defaults/main.yml" nhc_version)
PYXIS_VERSION=$(role_default "${D}/pyxis/defaults/main.yml" slurm_pyxis_version)
ENROOT_VERSION=$(role_default "${D}/galaxy/nvidia.enroot/defaults/main.yml" enroot_version)
ENROOT_RELEASE=$(role_default "${D}/galaxy/nvidia.enroot/defaults/main.yml" enroot_release)
HWLOC_TAG="v${HWLOC_VERSION%.*}"
F="${OUT_DIR}/mirror/files"
fetch() { log "  ${2}"; curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "${F}/${2}" "${1}"; }
log "downloading source tarballs"
fetch "https://download.schedmd.com/slurm/slurm-${SLURM_VERSION}.tar.bz2" "slurm-${SLURM_VERSION}.tar.bz2"
fetch "https://download.open-mpi.org/release/hwloc/${HWLOC_TAG}/hwloc-${HWLOC_VERSION}.tar.gz" "hwloc-${HWLOC_VERSION}.tar.gz"
fetch "https://github.com/openpmix/openpmix/releases/download/v${PMIX_VERSION}/pmix-${PMIX_VERSION}.tar.bz2" "pmix-${PMIX_VERSION}.tar.bz2"
fetch "https://github.com/mej/nhc/releases/download/${NHC_VERSION}/lbnl-nhc-${NHC_VERSION}.tar.xz" "lbnl-nhc-${NHC_VERSION}.tar.xz"
fetch "https://github.com/NVIDIA/pyxis/archive/v${PYXIS_VERSION}.tar.gz" "pyxis-${PYXIS_VERSION}.tar.gz"
fetch "https://github.com/NVIDIA/enroot/releases/download/v${ENROOT_VERSION}/enroot_${ENROOT_VERSION}-${ENROOT_RELEASE}_amd64.deb" "enroot_${ENROOT_VERSION}-${ENROOT_RELEASE}_amd64.deb"
fetch "https://github.com/NVIDIA/enroot/releases/download/v${ENROOT_VERSION}/enroot+caps_${ENROOT_VERSION}-${ENROOT_RELEASE}_amd64.deb" "enroot+caps_${ENROOT_VERSION}-${ENROOT_RELEASE}_amd64.deb"
fetch "https://raw.githubusercontent.com/NVIDIA/nvidia-docker/master/nvidia-docker" "nvidia-docker"
HPCSDK_LINE="slurm_install_hpcsdk: false"
if [ "${WITH_HPCSDK}" = "1" ]; then
    H="${D}/nvidia_hpc_sdk/defaults/main.yml"
    HPC_MAJOR=$(role_default "${H}" hpcsdk_major_version); HPC_MINOR=$(role_default "${H}" hpcsdk_minor_version)
    HPC_CUDA=$(role_default "${H}" hpcsdk_file_cuda)
    HPC_NAME="nvhpc_20${HPC_MAJOR}_${HPC_MAJOR}${HPC_MINOR}_Linux_x86_64_cuda_${HPC_CUDA}"
    fetch "https://developer.download.nvidia.com/hpc-sdk/${HPC_MAJOR}.${HPC_MINOR}/${HPC_NAME}.tar.gz" "${HPC_NAME}.tar.gz"
    HPCSDK_LINE="hpcsdk_download_url: \"{{ airgap_mirror_url }}/files/${HPC_NAME}.tar.gz\""
fi

# 5. Container images ------------------------------------------------------------
img() { role_default "${D}/${1}/defaults/main.yml" "${2}"; }
DCGM_EXPORTER="nvcr.io/nvidia/k8s/dcgm-exporter:$(img nvidia-dcgm-exporter nvidia_dcgm_container_version)"
SLURM_EXPORTER=$(img prometheus-slurm-exporter slurm_exporter_container)
NGINX_IMAGE="$(qualify "${NGINX_IMAGE:-nginx:1.27-alpine}")"
# var|image  (var is the DeepOps variable that points at the image)
IMAGES=(
    "standalone_container_registry_image|$(img standalone-container-registry standalone_container_registry_image)"
    "prometheus_container|$(img prometheus prometheus_container)"
    "grafana_container|$(img grafana grafana_container)"
    "alertmanager_container|$(img alertmanager alertmanager_container)"
    "node_exporter_container|$(img prometheus-node-exporter node_exporter_container)"
    "nvidia_dcgm_container|${DCGM_EXPORTER}"
    "slurm_exporter_container|${SLURM_EXPORTER}"
    "-|${NGINX_IMAGE}"
)
log "building ${SLURM_EXPORTER}"
X="${WORK}/slurm-exporter"
mkdir -p "${X}"
# Qualify base images in a copy of the Dockerfile (see qualify above).
sed -E 's#^FROM golang:#FROM docker.io/library/golang:#; s#^ARG SLURM_EXPORTER_BASE_IMAGE=ubuntu:#ARG SLURM_EXPORTER_BASE_IMAGE=docker.io/library/ubuntu:#' \
    "${D}/prometheus-slurm-exporter/files/docker/Dockerfile" > "${X}/Dockerfile"
cp -r "${D}/prometheus-slurm-exporter/files/exporter" "${X}/exporter"
docker build -q -t "${SLURM_EXPORTER}" "${X}" >/dev/null

# target_path IMAGE: path inside the mirror registry (registry host dropped)
target_path() {
    local ref=$1 first=${1%%/*}
    if [[ "${ref}" == */* && ( "${first}" == *.* || "${first}" == *:* ) ]]; then ref=${ref#*/}; fi
    [[ "${ref}" == */* ]] || ref="library/${ref}"
    echo "${ref}"
}
: > "${OUT_DIR}/images/images.txt"
IMAGE_VARS=""
for entry in "${IMAGES[@]}"; do
    var=${entry%%|*}; ref=${entry#*|}
    tar="$(echo "${ref}" | tr '/:' '__').tar"
    if [ "${ref}" = "${SLURM_EXPORTER}" ]; then
        docker save -o "${OUT_DIR}/images/${tar}" "${ref}"
    else
        log "pulling ${ref}"
        docker pull -q --platform linux/amd64 "$(qualify "${ref}")" >/dev/null
        docker save -o "${OUT_DIR}/images/${tar}" "$(qualify "${ref}")"
    fi
    echo "${tar} ${ref} $(target_path "${ref}")" >> "${OUT_DIR}/images/images.txt"
    [ "${var}" = "-" ] || IMAGE_VARS+="${var}: \"{{ airgap_registry }}/$(target_path "${ref}")\""$'\n'
done

# 6. Extra-vars file, serve.sh and manifest ----------------------------------------
cat > "${OUT_DIR}/airgap.yml" <<EOF
# DeepOps air-gap settings, generated by scripts/airgap/bundle.sh on $(date -u +%Y-%m-%d)
# for Ubuntu ${UBUNTU_VERSION} (${CODENAME}). Copy to config/airgap.yml and pass it to
# every playbook:  ansible-playbook -e @config/airgap.yml playbooks/slurm-cluster.yml
#
# Set this to the address the cluster nodes use to reach the mirror host.
airgap_mirror_host: "CHANGE_ME"
airgap_http_port: 8080
airgap_registry_port: 5001
airgap_mirror_url: "http://{{ airgap_mirror_host }}:{{ airgap_http_port }}"
airgap_registry: "{{ airgap_mirror_host }}:{{ airgap_registry_port }}"
airgap_key_url: "{{ airgap_mirror_url }}/apt/deepops-airgap.asc"

# NTP: the default pool servers are unreachable. Point chrony at a site server.
# chrony_config_server: ["ntp.example.internal"]

# Versions pinned to what the bundle contains.
slurm_version: "${SLURM_VERSION}"
hwloc_version: "${HWLOC_VERSION}"
pmix_version: "${PMIX_VERSION}"
nhc_version: "${NHC_VERSION}"
slurm_pyxis_version: "${PYXIS_VERSION}"
enroot_version: "${ENROOT_VERSION}"
enroot_release: "${ENROOT_RELEASE}"
nvidia_driver_branch: "${NVIDIA_DRIVER_BRANCH}"
cuda_version: "${CUDA_PACKAGE}"
dcgm_pkg_name: "${DCGM_PACKAGE}"

# Files served by the mirror.
slurm_src_url: "{{ airgap_mirror_url }}/files/slurm-{{ slurm_version }}.tar.bz2"
hwloc_src_url: "{{ airgap_mirror_url }}/files/hwloc-{{ hwloc_version }}.tar.gz"
pmix_src_url: "{{ airgap_mirror_url }}/files/pmix-{{ pmix_version }}.tar.bz2"
nhc_src_url: "{{ airgap_mirror_url }}/files/lbnl-nhc-{{ nhc_version }}.tar.xz"
slurm_pyxis_tarball_url: "{{ airgap_mirror_url }}/files/pyxis-{{ slurm_pyxis_version }}.tar.gz"
enroot_deb_packages:
  - "{{ airgap_mirror_url }}/files/enroot_{{ enroot_version }}-{{ enroot_release }}_amd64.deb"
  - "{{ airgap_mirror_url }}/files/enroot+caps_{{ enroot_version }}-{{ enroot_release }}_amd64.deb"
${HPCSDK_LINE}

# apt repositories served by the mirror, all signed with the bundle key.
nvidia_driver_ubuntu_cuda_repo_baseurl: "{{ airgap_mirror_url }}/apt/{{ ansible_distribution_release }}/cuda"
nvidia_driver_ubuntu_cuda_repo_gpgkey_url: "{{ airgap_key_url }}"
docker_ubuntu_repo_base_url: "{{ airgap_mirror_url }}/apt/{{ ansible_distribution_release }}/docker"
docker_ubuntu_repo_gpgkey: "{{ airgap_key_url }}"
docker_ubuntu_repo_repokey: "${KEY_FPR}"
nvidia_container_toolkit_repo_base_url: "{{ airgap_mirror_url }}/apt/{{ ansible_distribution_release }}/libnvidia-container"
nvidia_container_toolkit_repo_gpg_url: "{{ airgap_key_url }}"
nvidia_docker_repo_base_url: "{{ airgap_mirror_url }}/nvidia-docker"
nvidia_docker_repo_gpg_url: "{{ airgap_key_url }}"
nvidia_docker_wrapper_url: "{{ airgap_mirror_url }}/files/nvidia-docker"

# Container images served by the mirror registry.
${IMAGE_VARS}slurm_exporter_build_image: false
standalone_container_registry_cache_enable: false
docker_registry_mirrors: []
docker_insecure_registries: "{{ groups['slurm-master'] | map('regex_replace', '^(.*)$', '\\\\1:5000') | list + [airgap_registry] }}"
EOF

cp "${SCRIPT_DIR}/serve.sh" "${OUT_DIR}/serve.sh"
cat > "${OUT_DIR}/MANIFEST" <<EOF
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
deepops_commit=$(git -C "${ROOT_DIR}" rev-parse HEAD)
ubuntu=${UBUNTU_VERSION}
codename=${CODENAME}
target_kernels=${TARGET_KERNELS}
nvidia_driver_branch=${NVIDIA_DRIVER_BRANCH}
cuda_package=${CUDA_PACKAGE}
docker_version=${DOCKER_VERSION}
containerd_version=${CONTAINERD_VERSION}
key_fingerprint=${KEY_FPR}
nginx_image=${NGINX_IMAGE}
EOF
log "bundle ready: ${OUT_DIR} ($(du -sh "${OUT_DIR}" | cut -f1))"
log "next: copy it to the site, run 'sudo ./serve.sh <mirror address>' on the mirror host"
