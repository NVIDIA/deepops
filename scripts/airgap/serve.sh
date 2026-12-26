#!/usr/bin/env bash
# Start the air-gap mirror from an unpacked bundle: an nginx container serving
# mirror/ over HTTP and a registry container holding the bundle's images.
# Run as root on the mirror host, from the bundle directory:
#
#   sudo ./serve.sh <address the nodes use to reach this host>
#
# Docker is installed from the bundle when missing. Installing the package
# reloads systemd, so do not pick a GPU node that already runs workloads.
set -euo pipefail
MIRROR_HOST="${1:?usage: serve.sh <mirror address>}"
HTTP_PORT="${HTTP_PORT:-8080}"
REGISTRY_PORT="${REGISTRY_PORT:-5001}"
BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_DATA="${REGISTRY_DATA:-/var/lib/deepops-airgap/registry}"
log() { echo "[serve] $*"; }
die() { echo "[serve] ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root"
[ -f "${BUNDLE_DIR}/MANIFEST" ] || die "MANIFEST not found; run serve.sh from the bundle directory"
manifest() { awk -F= -v k="$1" '$1 == k {print substr($0, length(k) + 2)}' "${BUNDLE_DIR}/MANIFEST"; }
. /etc/os-release
CODENAME=$(manifest codename)
[ "${VERSION_CODENAME}" = "${CODENAME}" ] || log "note: this host is ${VERSION_CODENAME}, the bundle is ${CODENAME}"
APT="${BUNDLE_DIR}/mirror/apt/${CODENAME}"
KEYRING="${BUNDLE_DIR}/mirror/apt/deepops-airgap.gpg"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# 1. Docker from the bundle (file:// repositories, system sources untouched)
if ! command -v docker >/dev/null; then
    [ "${VERSION_CODENAME}" = "${CODENAME}" ] || die "docker is missing and this host's release does not match the bundle; install docker first"
    # apt reads file:// repositories and the signed-by keyring as the _apt
    # user. Without access, apt-get update fails with a misleading NO_PUBKEY.
    if id -u _apt >/dev/null 2>&1; then
        for f in "${KEYRING}" "${APT}/base/InRelease"; do
            runuser -u _apt -- test -r "${f}" \
                || die "user _apt cannot read ${f}, so apt cannot install docker from the bundle. Unpack the bundle where every user can read it (for example under /srv, not /root), or let other users traverse each parent directory (chmod o+x)"
        done
    fi
    log "installing docker from the bundle"
    list="${TMP_DIR}/sources.list"
    echo "deb [signed-by=${KEYRING}] file://${APT}/base ./" > "${list}"
    pin="5:$(manifest docker_version)-1~ubuntu.${VERSION_ID}~${CODENAME}"
    opts=(-o Dir::Etc::sourcelist="${list}" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
    apt-get "${opts[@]}" update -q
    apt-get "${opts[@]}" install -yq "docker-ce=${pin}" "docker-ce-cli=${pin}" "containerd.io=$(manifest containerd_version)"
fi
docker info >/dev/null 2>&1 || die "docker is installed but not running"

# 2. nvidia-docker.list for the nvidia.nvidia_docker role (Ubuntu 22.04)
for rel in ubuntu22.04:jammy ubuntu24.04:noble; do
    d="${BUNDLE_DIR}/mirror/nvidia-docker/${rel%%:*}"
    mkdir -p "${d}"
    echo "deb http://${MIRROR_HOST}:${HTTP_PORT}/apt/${rel##*:}/libnvidia-container/stable/deb/\$(ARCH) /" > "${d}/nvidia-docker.list"
done

# 3. Load images. Tag by the name docker load reports: an archive saved by
# podman can carry a different name (localhost/..., docker.io/...) than images.txt.
log "loading images"
LOADED="${TMP_DIR}/loaded"
: > "${LOADED}"
while read -r tar _ target; do
    name=$(docker load -i "${BUNDLE_DIR}/images/${tar}" | awk '/Loaded image/ {print $NF}' | tail -1)
    [ -n "${name}" ] || die "docker load printed no image name for ${tar}"
    echo "${name} ${target}" >> "${LOADED}"
done < "${BUNDLE_DIR}/images/images.txt"

# 4. HTTP mirror and registry containers (restart=always survives reboots)
start() { # start NAME ARGS...
    local name=$1; shift
    if docker ps -a --format '{{.Names}}' | grep -x "${name}" >/dev/null; then
        log "${name} exists, restarting"; docker rm -f "${name}" >/dev/null
    fi
    docker run -d --restart=always --name "${name}" "$@" >/dev/null
}
NGINX_IMAGE=$(awk '$2 ~ /^library\/nginx:/ {print $1}' "${LOADED}")
REGISTRY_IMAGE=$(awk '$2 ~ /^library\/registry:/ {print $1}' "${LOADED}")
[ -n "${NGINX_IMAGE}" ] || die "nginx image not listed in images/images.txt"
[ -n "${REGISTRY_IMAGE}" ] || die "registry image not listed in images/images.txt"
mkdir -p "${REGISTRY_DATA}"
start deepops-airgap-http -p "${HTTP_PORT}:80" -v "${BUNDLE_DIR}/mirror:/usr/share/nginx/html:ro" "${NGINX_IMAGE}"
start deepops-airgap-registry -p "${REGISTRY_PORT}:5000" -v "${REGISTRY_DATA}:/var/lib/registry" "${REGISTRY_IMAGE}"
for _ in $(seq 30); do curl -fs "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null && break; sleep 1; done

# 5. Push images (localhost needs no insecure-registry setting)
log "pushing images to 127.0.0.1:${REGISTRY_PORT}"
while read -r name target; do
    docker tag "${name}" "127.0.0.1:${REGISTRY_PORT}/${target}"
    docker push -q "127.0.0.1:${REGISTRY_PORT}/${target}" >/dev/null
    log "  ${target}"
done < "${LOADED}"

# 6. Self-check
curl -fs "http://127.0.0.1:${HTTP_PORT}/apt/${CODENAME}/base/InRelease" >/dev/null || die "HTTP mirror does not serve apt/${CODENAME}/base/InRelease"
curl -fs "http://127.0.0.1:${REGISTRY_PORT}/v2/_catalog" || die "registry does not answer"
echo
log "mirror ready: http://${MIRROR_HOST}:${HTTP_PORT}  registry ${MIRROR_HOST}:${REGISTRY_PORT}"
log "next: set airgap_mirror_host: \"${MIRROR_HOST}\" in config/airgap.yml"
