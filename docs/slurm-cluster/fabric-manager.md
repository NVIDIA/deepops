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

The playbook installs the role on every host with an NVIDIA GPU. It does not
check for NVSwitch hardware, so on a host without NVSwitches the readiness check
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
outside the group skip every Fabric Manager task.

## Readiness check

After it starts Fabric Manager, the role waits until the fabric is trained.
`nvidia-smi -q` reports a Fabric section for each GPU, and the role requires
all of the following:

- `nvidia-smi -q` exits with 0.
- Every GPU that `nvidia-smi` lists under `Attached GPUs` has its own section.
- Every GPU reports `State: Completed` and `Status: Success`.

While a GPU reports `Not Started` or `In Progress`, the role keeps waiting, up
to `nvidia_fabric_manager_wait_retries` times `nvidia_fabric_manager_wait_delay`
seconds. A GPU that reports any other state, a failed status, or no Fabric
section at all stops the wait at once, and the play fails with one line per
problem GPU, for example:

```text
NVSwitch fabric is not ready: 00000000:2A:00.0: Completed / Failure
```

The parsing lives in `roles/nvidia_fabric_manager/filter_plugins/`.

## Dry runs

`ansible-playbook --check` runs the read-only probes for real: the driver
version and, on a host where nothing would change, the fabric check. It does not
expect results from steps it only simulates:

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
and a fake `nvidia-smi`.
