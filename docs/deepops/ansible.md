# [Ansible Guide](https://www.ansible.com/overview/how-ansible-works)

Ansible is a tool that automates the configuration of systems.

- [Ansible Guide](#ansible-guide)
  - [Ansible Setup](#ansible-setup)
    - [Requirements](#requirements)
    - [Passwordless configuration using SSH keys](#passwordless-configuration-using-ssh-keys)
    - [Password configuration](#password-configuration)
  - [Ansible Playbooks](#ansible-playbooks)
    - [Ansible playbook output](#ansible-playbook-output)
  - [Ansible Usage](#ansible-usage)
    - [Useful commands](#useful-commands)
  - [Ansible Troubleshooting](#ansible-troubleshooting)
    - [Galaxy downloads fail during setup](#galaxy-downloads-fail-during-setup)
    - [SSH connection](#ssh-connection)
    - [Fact cache inconsistencies](#fact-cache-inconsistencies)
  - [Reference Documentation](#reference-documentation)

Install Ansible on any system which can access target nodes via SSH. This can be a laptop, small virtual machine, or cluster management server. This system is known in these docs as the provisioning node.

**Ansible is...**

- Agentless (there’s nothing that needs to be installed on other nodes in the cluster)
- Idempotent (you can run the same playbook or task over and over again without repercussions - and tasks that do not require modification of the target nodes will result in Ansible skipping those tasks)
- Easy to maintain & scale (rather than custom scripts)
- Easy to read & use (via YAML playbooks, roles, and tasks)

## Ansible Setup

### Requirements

- Control machine with supported OS to run Ansible
- [Passwordless](#passwordless-configuration-using-ssh-keys) (SSH key) access from Ansible system to Universal GPU servers

A script is provided to install Ansible on Ubuntu and RHEL/CentOS machines. Ansible can also be installed on Mac OS and Windows (WSL).

```bash
# Install Ansible and required roles from Ansible Galaxy
./scripts/setup.sh
```

See the official [Ansible documentation](https://docs.ansible.com/ansible/latest/installation_guide/intro_installation.html) for more detailed installation information.

### Passwordless configuration using SSH keys

Systems are easier to manage with Ansible if you don't have to type passwords. To configure SSH for passwordless
access using SSH keys. Run the following commands on the control machine where Ansible is installed:

```bash
# Generate an SSH keypair for the current user (hit enter to accept defaults)
ssh-keygen

# Copy the new SSH public key to each system that Ansible will configure
# where <username> is the remote username and <host> is the IP or hostname of the remote system
ssh-copy-id <username>@<host>
```

### Password configuration

To use Ansible without SSH keys, you can add flags to have ansible prompt for a password:

If SSH requires a password, add the `-k` flag

If sudo requires a password, add the `-K` flag

## Ansible Playbooks

[Ansible playbooks](https://docs.ansible.com/ansible/latest/user_guide/playbooks.html) are files which manage the configuration of remote machines.

### Ansible playbook output

- _Green_ indicates nothing changed as a result of the task
- _Yellow_ indicates something changed as a result of the task
- _Blue_ indicates the task was skipped
- _Red_ indicates the task failed

For more verbose output, add `-v`, `-vv`, `-vvv`, etc. flags.

A successful ansible-playbook run should provide a list of hosts changes and indicate no failures, for example:

```console
PLAY RECAP ************************************************************************************************************
localhost                  : ok=1    changed=0    unreachable=0    failed=0
node1                      : ok=401  changed=121  unreachable=0    failed=0
```

## Ansible Usage

_Create server inventory_

```bash
# Copy the default configuration
# This should be in the deepops directory and will be done automatically by setup.sh
cp -r config.example config

# Review and edit the inventory file to set IPs/hostnames for servers
cat config/inventory

# Review and edit configuration under config/group_vars/*.yml
cat config/group_vars/all.yml
cat config/group_vars/gpu-servers.yml
```

After creating an inventory file all `ansbile` and `ansible-playbook` commands must be run in the `./deepops` directory or the inventory file must be provided with the `-i` flag (`-i config/inventory`).

_Run Commands_

To run arbitrary commands in parallel across nodes in the cluster, you can use ansible and the groups or hosts defined in the inventory file, for example:

```bash
# ansible <host-group> -a hostname
ansible management -a hostname
```

_Run Playbooks_

To run playbooks, use the `ansible-playbook` command:

```bash
# If sudo requires a password, add the -K flag

# ansible-playbook <host-group> playbooks/<playbook>.yml
ansible-playbook -l management,localhost -b playbooks/k8s-cluster.yml
```

### Useful commands

_Debugging_

Show host vars: `ansible all -m debug -a 'var=hostvars'`

## Ansible Troubleshooting

### Galaxy downloads fail during setup

If setup reports an HTTP 503 from Galaxy or a role that `was NOT installed`,
stop before running playbooks. The Ansible executable can work even when
the checkout is missing roles or using older bundled collections.
Keep a working installation intact while investigating. Running setup again
can overwrite it because the installer uses `--force`.

From the repository root, activate the DeepOps environment and inspect the
local paths. Compare the versions under those paths with
[`roles/requirements.yml`](../../roles/requirements.yml). Ignore entries
listed under other paths such as Python's site-packages.

```bash
source /opt/deepops/env/bin/activate
ansible-galaxy role list -p "$PWD/roles/galaxy"
ansible-galaxy collection list -p "$PWD/collections"
```

For a service outage, retry setup in a fresh checkout once the service is
available and trusted, or use [verified offline collection archives](../airgap/galaxy-collections.md).
Check the roles separately and include any site requirements in
`config/requirements.yml`. If you suspect a compromised download, preserve
the original files and logs for investigation. Matching version numbers
alone cannot establish file integrity.

### SSH connection

Ansible is configured by default in DeepOps to use SSH multiplexing to speed up connections. If a target system changes and you have a persistent connection (the default length is 30m), you may need to clean up the control socket to prevent connection errors:

```bash
find ~/.ssh -type s -delete
```

### Fact cache inconsistencies

By default Ansible caches facts about hosts for 24h to speed up provisioning. If a host's details change in that amount of time, you'll want to flush the fact cache so that Ansible will re-collect information about the host.

Add the `--flush-cache` flag to any `ansible-playbook` run to flush the fact cache and force Ansible to re-learn host information.

## Reference Documentation

Inventory reference: https://docs.ansible.com/ansible/latest/user_guide/intro_inventory.html

Variable configuration reference: https://docs.ansible.com/ansible/latest/user_guide/playbooks_variables.html
