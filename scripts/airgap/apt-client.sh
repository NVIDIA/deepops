#!/usr/bin/env bash
# Point this host's apt at the air-gap mirror (base repository only).
# Run as root on the controller first, then on every node through
# playbooks/airgap/apt-mirror-client.yml.
#
#   sudo ./scripts/airgap/apt-client.sh http://<mirror>:8080
#
# Distribution sources (/etc/apt/sources.list, *.list and *.sources in
# sources.list.d) are renamed with a .airgap-disabled suffix so apt update does
# not try to reach the Internet. To undo, see "Undo the apt changes" in
# docs/airgap/slurm-cluster.md.
set -euo pipefail
MIRROR_URL="${1:?usage: apt-client.sh http://<mirror>:<port>}"
MIRROR_URL="${MIRROR_URL%/}"
KEYRING=/usr/share/keyrings/deepops-airgap.gpg
SOURCE=/etc/apt/sources.list.d/deepops-airgap.list
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
. /etc/os-release

tmp=$(mktemp)
trap 'rm -f "${tmp}"' EXIT
curl -fsSL -o "${tmp}" "${MIRROR_URL}/apt/deepops-airgap.gpg" \
    || { echo "ERROR: cannot fetch ${MIRROR_URL}/apt/deepops-airgap.gpg; is serve.sh running and reachable?" >&2; exit 1; }
install -m 0644 "${tmp}" "${KEYRING}"

for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "${f}" ] && [ "${f}" != "${SOURCE}" ] || continue
    mv "${f}" "${f}.airgap-disabled"
    echo "disabled ${f}"
done
echo "deb [signed-by=${KEYRING}] ${MIRROR_URL}/apt/${VERSION_CODENAME}/base ./" > "${SOURCE}"
apt-get update -q
echo "apt now uses ${MIRROR_URL}/apt/${VERSION_CODENAME}/base"
