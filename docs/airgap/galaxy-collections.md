# Verify and install offline Ansible collections

Use this procedure on a trusted provisioning machine with Ansible and
PyYAML already installed. It covers the collections pinned in
[`roles/requirements.yml`](../../roles/requirements.yml). Roles, Python
packages and the Kubespray submodule have separate installation steps.

## Prepare a trusted record

On a trusted staging machine, gather approved collection archives for the
target DeepOps revision, including any required dependencies. Keep the
original `namespace-name-version.tar.gz` filenames in a dedicated directory.

If your organization already has approved SHA-256 digests, use those. To
record an independently verified set of archives before transfer, run
the following from that directory.

```bash
sha256sum *.tar.gz > SHA256SUMS
```

Keep the record in a separate trusted location, such as a reviewed
configuration repository. Computing new hashes from a suspect download
cannot establish its provenance.

## Check the bundle before installing

Use a fresh DeepOps checkout and a read-only bundle. Set the paths below
to the transferred archives and the independently obtained record. Run
from the repository root in the DeepOps virtual environment.

```bash
bundle=/mnt/offline/collections
checksums=/etc/deepops/trusted/SHA256SUMS
python3 scripts/airgap/verify_galaxy_collections.py "$bundle" "$checksums" &&
  ansible-galaxy collection install --offline -p "$PWD/collections" "$bundle"/*.tar.gz
```

The verifier checks that the record covers every pinned collection filename
and that every listed archive is a regular file with the expected digest.
It rejects symlinks, duplicate entries and extra tarballs that the shell
would otherwise pass to Ansible. A failure stops the install. Replace
missing or mismatched files from an approved source and repeat the check.

Ansible [resolves the local archives offline](https://docs.ansible.com/projects/ansible/latest/cli/ansible-galaxy.html).
Check the installed versions and roles using the
[Ansible troubleshooting guide](../deepops/ansible.md#galaxy-downloads-fail-during-setup).
The verifier checks archive bytes against your record. It does not audit
previous installations or establish who published an archive.
