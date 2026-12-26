# NVIDIA Fabric Manager on NVSwitch systems

NVSwitch systems (HGX and DGX H100, H200, B200, B300) need the NVIDIA Fabric
Manager service, or CUDA cannot use the GPUs. B200 and B300 (NVLink 5) also need
the NVLink subnet manager (`nvlsm`) and `libnvsdm`. DeepOps does not install
any of this unless you opt in with `nvidia_fabric_manager_install: true`.

The `nvidia_fabric_manager` role runs on `slurm-node` hosts from
`playbooks/slurm-cluster.yml`, after the driver. You can also run it on its own:

```bash
ansible-playbook -l <nvswitch hosts> playbooks/nvidia-software/nvidia-fabric-manager.yml
```

The role supports Ubuntu only.

## Enable it only on NVSwitch hosts

The playbook installs the role on every host that opted in and has an NVIDIA
GPU. It does not check for NVSwitch hardware, so on a host without NVSwitches the readiness check
fails after the packages are installed. Set the opt-in only for NVSwitch hosts.
The setting is read per host, so in a cluster that mixes NVSwitch and PCIe GPU
nodes, leave it `false` in `config/group_vars/all.yml` and turn it on for a
group or for single hosts:

```ini
# config/inventory
[slurm-node]
hgx01
hgx02
pcie01

[nvswitch]
hgx01
hgx02
```

```yaml
# config/group_vars/nvswitch.yml
nvidia_fabric_manager_install: true
nvidia_fabric_manager_nvlink5: true    # B200 and B300 only
```

A host-only setting works the same way in `config/host_vars/<host>.yml`. Hosts
outside the group skip every Fabric Manager task, also when you run
`nvidia-fabric-manager.yml` on its own.

## Package versions

For driver branches before 620, Fabric Manager refuses to start unless its
version matches the loaded driver. The role reads the version of the loaded
module from `/sys/module/nvidia/version`, not the driver packages on disk, and
installs these packages at exactly that version:

| Package | Ubuntu archive name | CUDA repository name |
|---------|---------------------|----------------------|
| Fabric Manager | `nvidia-fabricmanager-<branch>` | `nvidia-fabricmanager` |
| NSCQ | `libnvidia-nscq-<branch>` | `libnvidia-nscq` |
| NVSDM (NVLink 5 only) | none | `libnvsdm` |

A driver at 580.95.05 accepts 580.95.05 with any distribution revision, such as
`580.95.05-0ubuntu0.24.04.1` or `580.95.05-1ubuntu1`, and nothing else: not a
newer patch of the same branch and not a longer version with the same prefix.
`libnvsdm` follows the same rule because NVIDIA's own
`nvidia-driver-pinning-<version>` package pins it to the driver version along
with Fabric Manager and NSCQ. `nvlsm` has its own date-based version and is
installed as is.

If a repository offers no matching version, the role fails before it installs
or starts anything and lists the versions it found. Packages that an earlier
run installed at another version are replaced by the matching ones, and the
service restarts. A matching package that is already installed stays, even
when the repository has moved on to a newer patch.

After a driver upgrade, reboot so the new module is loaded, then rerun the
role. Branch 620 and later are not supported yet: from 620 on, Fabric Manager
has its own version and is not matched to the driver.

## Readiness check

After it starts Fabric Manager, the role waits until the fabric is trained.
`nvidia-smi -q` reports a Fabric section for each GPU, and the role requires
all of the following:

- `nvidia-smi -q` exits with 0.
- `Attached GPUs` is a positive number, and `nvidia-smi` lists that many
  distinct GPUs (by bus ID), each with its own section.
- Every GPU reports `State: Completed` and `Status: Success`.

While a GPU reports `Not Started` or `In Progress`, the role keeps waiting, up
to `nvidia_fabric_manager_wait_retries` times `nvidia_fabric_manager_wait_delay`
seconds. A GPU that reports any other state, a failed status, or no Fabric
section at all stops the wait at once, even while another GPU is still
training. So does a missing or invalid GPU count, or a GPU listed twice. The
play then fails with one line per problem, for example:

```text
NVSwitch fabric is not ready: 00000000:2A:00.0: Completed / Failure
```

The role runs `nvidia-smi` in a transient unit (`systemd-run --wait --pipe`),
as the driver and CUDA playbooks do, so the check also works on nodes where the
Slurm login setup hides the GPUs from SSH sessions. The parsing lives in
`roles/nvidia_fabric_manager/filter_plugins/`.

## Dry runs

`ansible-playbook --check` runs the read-only probes for real: the driver
version and, on a host where nothing would change, the fabric check. It does not
expect results from steps it only simulates:

- On a new host the custom facts are not written either, so the playbook does
  not know the GPU count yet. A host that opted in goes on to the role's dry
  run instead. A real run still fails when the GPU fact is missing.
- On a new host the driver install earlier in the same run is simulated too, so
  no driver is loaded. The role reports this and skips the rest for that host.
- When packages would be installed, the service start and the fabric check are
  skipped, because the unit file and a trained fabric would only exist after
  the real install.
- On a converged host the dry run checks the fabric, and fails if it is not
  ready.

A real run without a loaded driver, or with a driver version it cannot read,
fails before it installs anything.

## Tests

`tests/nvidia-fabric-manager/` runs offline, without a GPU or root:

```bash
python3 -m unittest discover -s tests/nvidia-fabric-manager -v
bash tests/nvidia-fabric-manager/run-tests.sh
```

The unit tests feed recorded `nvidia-smi -q` output to the filters. The
harness runs the role against localhost with fake `apt` and `systemd` modules
and a fake `nvidia-smi` and `systemd-run`. It also runs
`playbooks/nvidia-software/nvidia-fabric-manager.yml` itself on two local
hosts, one opted in and one not, with a stand-in for the `facts` role that
writes the custom facts into a temporary directory instead of `/etc`.
