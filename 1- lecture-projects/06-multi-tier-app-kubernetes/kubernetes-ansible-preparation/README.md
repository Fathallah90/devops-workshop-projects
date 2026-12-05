# Kubernetes kubeadm lab – Ansible preparation

This project prepares the eight CentOS Stream 9 VMs:

- k8s01–k8s03: control-plane nodes
- k8s04–k8s06: worker nodes
- k8s07–k8s08: HAProxy / Keepalived load balancers

## What it does

On all eight servers:
- Installs common troubleshooting and networking utilities.
- Enables and starts chronyd.
- Adds the cluster host mappings to `/etc/hosts`.

On k8s01–k8s06 only:
- Disables swap now and comments swap entries in `/etc/fstab`.
- Sets SELinux to permissive (not disabled).
- Loads overlay and br_netfilter.
- Configures Kubernetes networking sysctl parameters.
- Installs containerd from Docker's CentOS repository.
- Configures containerd to use systemd cgroups.
- Enables and starts containerd.

On k8s07–k8s08:
- Installs HAProxy and Keepalived, but does not enable or configure them yet.

It deliberately does not:
- Change hostnames or IP addresses.
- Change NetworkManager configuration.
- Disable firewalld.
- Install kubeadm, kubelet, or kubectl.
- Configure HAProxy, Keepalived, or the API VIP.
- Select or install a CNI.

## Requirements on the Ansible controller

Install Ansible Core 2.15+ (or a compatible supported release) and ensure SSH access to all VMs.

The inventory currently uses `ansible_user=vagrant`. Change this if your SSH account differs.

If you use an SSH key, load it into your SSH agent or add `ansible_ssh_private_key_file` to inventory/group variables.

## Validate connectivity

From the project directory:

```bash
ansible all_nodes -m ping
```

If sudo requires a password:

```bash
ansible-playbook playbooks/prepare-k8s.yml --ask-become-pass
```

If SSH requires a password too:

```bash
ansible-playbook playbooks/prepare-k8s.yml --ask-pass --ask-become-pass
```

## Run a syntax check

```bash
ansible-playbook playbooks/prepare-k8s.yml --syntax-check
```

## Preview changes

```bash
ansible-playbook playbooks/prepare-k8s.yml --check --diff
```

Note: check mode cannot fully predict package installation, service, swap, or generated containerd configuration behavior. Run normally after reviewing the preview.

## Run the playbook

```bash
ansible-playbook playbooks/prepare-k8s.yml --ask-become-pass
```

If the Vagrant account has passwordless sudo, omit `--ask-become-pass`.

## Verify

```bash
ansible kube_nodes -m command -a "swapon --show"
ansible kube_nodes -m command -a "systemctl is-active containerd"
ansible kube_nodes -m command -a "containerd --version"
ansible all_nodes -m command -a "chronyc tracking"
```

## Important notes

1. Review VM memory and CPU before deploying Kubernetes. The sample `k8s01` reported 2 vCPU and about 1.7 GiB RAM; increase control-plane RAM to at least 4 GiB for this lab if possible.
2. Confirm that the Docker CentOS repository is reachable from the VMs.
3. SELinux permissive is a pragmatic kubeadm lab baseline. For a hardened production deployment, validate the supported SELinux policy and runtime integration rather than assuming permissive mode is the final security posture.
4. Keep firewalld enabled. Build and apply the exact firewall policy after choosing the CNI and final load-balancer design.
5. The API VIP `192.168.56.26` is included as a hosts entry only. Confirm it is unused and ensure VirtualBox host-only networking supports the planned Keepalived/VRRP design before configuring it.
6. This playbook does not pin Kubernetes package versions. We will select a supported Kubernetes minor release and configure the matching `pkgs.k8s.io` repository in the next stage.
