# Deploying a Slurm cluster offline

This guide deploys `playbooks/slurm-cluster.yml` on Ubuntu 22.04 or 24.04 nodes
that have no Internet access. A host with Internet access builds a bundle; at the
site, one host (the mirror host) serves that bundle over HTTP and as a container
registry, and DeepOps is pointed at it with a single extra-vars file.

- [What the bundle contains](#what-the-bundle-contains)
- [1. Build the bundle (online)](#1-build-the-bundle-online)
- [2. Start the mirror (site)](#2-start-the-mirror-site)
- [3. Set up the controller (site)](#3-set-up-the-controller-site)
- [4. Point the nodes at the mirror (site)](#4-point-the-nodes-at-the-mirror-site)
- [5. Deploy](#5-deploy)
- [Limitations](#limitations)
- [Undo the apt changes](#undo-the-apt-changes)

## What the bundle contains

| Part | Used by | Served as |
|---|---|---|
| Ubuntu packages and their dependencies (`scripts/airgap/packages.txt`, NVIDIA driver, kernel headers and tools for `TARGET_KERNELS`) | every host | `apt/<codename>/base` (flat repository) |
| Docker CE and containerd.io at the versions kubespray pins | `container/docker.yml` | `apt/<codename>/docker` |
| CUDA toolkit and DCGM | `nvidia_cuda`, `nvidia_dcgm` | `apt/<codename>/cuda` |
| NVIDIA Container Toolkit | `nvidia_container_toolkit`, `nvidia.nvidia_docker` | `apt/<codename>/libnvidia-container` |
| Slurm, hwloc, PMIx, NHC, Pyxis sources, enroot debs, nvidia-docker wrapper (optionally the HPC SDK) | slurm, nhc, pyxis, enroot roles | `files/` |
| registry, Prometheus, Grafana, Alertmanager, node exporter, DCGM exporter, Slurm exporter (prebuilt), nginx | registry and monitoring roles | registry on port 5001 |
| Python wheels, Galaxy roles and collections, kubespray submodule | `scripts/setup.sh` on the controller | files in the bundle |

All apt repositories are signed with a key generated for the bundle
(`mirror/apt/deepops-airgap.asc`). `airgap.yml` in the bundle sets every
DeepOps variable that would otherwise reach the Internet.

## 1. Build the bundle (online)

Requirements: a Linux host with Internet access, Docker, git, curl and gpg, and
the kernel version the nodes run.

1. Record the kernel of the target nodes. All nodes should run the same kernel;
   list several separated by spaces if not.

   ```bash
   ssh <node> uname -r
   # 5.15.0-130-generic
   ```

2. Build the bundle from a DeepOps checkout. This downloads tens of GB (the CUDA
   toolkit alone is several GB) and takes 30 to 60 minutes.

   ```bash
   TARGET_KERNELS="5.15.0-130-generic" UBUNTU_VERSION=22.04 ./scripts/airgap/bundle.sh
   ```

   The bundle is written next to the checkout, in `../deepops-airgap-22.04`.
   Optional settings: `NVIDIA_DRIVER_BRANCH` (580), `CUDA_PACKAGE`
   (`cuda-toolkit-13-0`), `WITH_HPCSDK=1` (adds the HPC SDK, off by default),
   `OUT_DIR` (any directory outside the checkout; the checkout is copied into
   it).

   Expected last lines:

   ```
   [bundle] bundle ready: /path/deepops-airgap-22.04 (35G)
   [bundle] next: copy it to the site, run 'sudo ./serve.sh <mirror address>' on the mirror host
   ```

   If it fails:

   | Message | Cause and fix |
   |---|---|
   | `not downloaded (wrong name, version or kernel?): linux-headers-...` | The kernel in `TARGET_KERNELS` is not in the Ubuntu archive any more (or is a typo). Update the nodes' kernel or use the exact `uname -r` value. |
   | `docker-ce 5:28.3.3-... not found` | Docker removed that version. Set `DOCKER_VERSION` and the matching kubespray `docker_version`. |
   | `skipped (no candidate): <pkg>` | A dependency name has no installable candidate. Harmless when the run still finishes; the requested packages are checked separately. |
   | `OUT_DIR (...) is inside the DeepOps checkout` | `OUT_DIR` points into the checkout, which the bundle copies. Set it to a directory outside the checkout. |

3. Pack and move it to the site.

   ```bash
   cd ..
   tar -cf - deepops-airgap-22.04 | pigz > deepops-airgap-22.04.tar.gz
   sha256sum deepops-airgap-22.04.tar.gz
   ```

## 2. Start the mirror (site)

Pick a host every node can reach, with about twice the bundle size free. It can
be the Slurm controller. Avoid a GPU node with running workloads: installing
Docker reloads systemd.

Unpack the bundle in a directory every user can read, such as `/srv`. When
Docker is missing, `serve.sh` installs it with apt straight from the bundle,
and apt reads the bundle as the `_apt` user. `/root` and, on Ubuntu 22.04 and
24.04, home directories (mode 0750) keep `_apt` out.

```bash
sudo install -d -o "$USER" /srv/airgap
tar -xzf deepops-airgap-22.04.tar.gz -C /srv/airgap && cd /srv/airgap/deepops-airgap-22.04
sudo ./serve.sh 10.0.0.5        # address the nodes use to reach this host
```

Expected output ends with the registry catalog and:

```
[serve] mirror ready: http://10.0.0.5:8080  registry 10.0.0.5:5001
```

The HTTP mirror and the registry run as Docker containers with
`--restart=always`, so they come back after a reboot. Ports can be changed with
`HTTP_PORT` and `REGISTRY_PORT` (then change `airgap_http_port` and
`airgap_registry_port` in `airgap.yml` too). Do not use port 5000: DeepOps runs
its own registry there on the Slurm controller.

If it fails:

| Message | Cause and fix |
|---|---|
| `docker is missing and this host's release does not match the bundle` | Install Docker on the mirror host by hand or use a host with the same Ubuntu release. |
| `user _apt cannot read <file>` | The bundle is in a directory `_apt` cannot enter. Move it under `/srv` as above, or give other users execute permission on each parent directory (`chmod o+x`). |

## 3. Set up the controller (site)

1. Point the controller's apt at the mirror:

   ```bash
   sudo ./deepops/scripts/airgap/apt-client.sh http://10.0.0.5:8080
   ```

2. Run setup in offline mode (as a regular user):

   ```bash
   cd deepops
   DEEPOPS_OFFLINE=1 DEEPOPS_OFFLINE_WHEELS=../wheels/jammy ./scripts/setup.sh
   ```

   Expected: `Offline mode: using bundled Ansible Galaxy roles and collections`
   and `Offline mode: using bundled Git submodules`. A pip error such as
   `No matching distribution found` means the controller's Python differs from
   the bundle's Ubuntu release; build the bundle for the controller's release.

3. Install the extra-vars file and set the mirror address:

   ```bash
   cp ../airgap.yml config/airgap.yml
   sed -i 's/^airgap_mirror_host: .*/airgap_mirror_host: "10.0.0.5"/' config/airgap.yml
   ```

   Also set `chrony_config_server` in `config/airgap.yml` to a site NTP server.
   Then edit `config/inventory` as for an online install.

4. Authorize the controller's own SSH key in the Ansible user's home on the
   first `slurm-master` host. With the default `nfs_exports` and `nfs_mounts`
   in `config/group_vars/slurm-cluster.yml`, `slurm-cluster.yml` mounts that
   host's `/home` on every node, so from then on every node reads the Ansible
   user's `~/.ssh/authorized_keys` from there. If the controller's key is not in
   that file, the play stops partway with `Permission denied (publickey)` once
   the SSH connections opened before the mount expire. If the controller is the
   first `slurm-master` host:

   ```bash
   cat ~/.ssh/id_*.pub >> ~/.ssh/authorized_keys
   ```

   Otherwise append the controller's public key to that file on the
   `slurm-master` host.

## 4. Point the nodes at the mirror (site)

```bash
ansible-playbook -e @config/airgap.yml playbooks/airgap/apt-mirror-client.yml
```

Each host gets `/etc/apt/sources.list.d/deepops-airgap.list` and its other apt
sources are renamed with `.airgap-disabled`. The play fails with
`Pass the bundle's airgap.yml ...` if `airgap_mirror_host` is still
`CHANGE_ME`.

## 5. Deploy

Pass `config/airgap.yml` to every playbook run:

```bash
ansible-playbook -e @config/airgap.yml playbooks/slurm-cluster.yml
```

Extra-vars take precedence over `config/group_vars`, so versions and URLs in
`airgap.yml` win. To change a version (for example Slurm), rebuild the bundle
rather than editing `airgap.yml`: the mirror only holds what the bundle fetched.

## Limitations

- Only Ubuntu 22.04 and 24.04 on x86_64 are covered. RHEL family nodes need the
  mirrors described in [mirror-rpm-repos.md](mirror-rpm-repos.md).
- DGX OS nodes install CUDA and DCGM from the DGX repositories, which the bundle
  does not mirror. `apt-client.sh` disables those sources too.
- The bundle covers the default `slurm-cluster.yml` settings. Optional parts
  that are off by default (OpenMPI build, Loki and Alloy, the nginx registry
  cache) are not included.
- Kernel packages must match `TARGET_KERNELS`. Nodes that boot a different
  kernel fail at `linux-tools-<kernel>` (prolog/epilog) and at the NVIDIA DKMS
  build.

## Undo the apt changes

```bash
sudo rm /etc/apt/sources.list.d/deepops-airgap.list /usr/share/keyrings/deepops-airgap.gpg
for f in /etc/apt/sources.list.airgap-disabled /etc/apt/sources.list.d/*.airgap-disabled; do
    [ -e "$f" ] && sudo mv "$f" "${f%.airgap-disabled}"
done
sudo apt-get update
```
