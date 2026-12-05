# Highly Available Kubernetes API Load Balancers

## 1. Overview

This document records the preparation and configuration of the two load
balancers used by the Kubernetes lab. It covers the architecture, the
purpose of HAProxy and Keepalived, the Ansible deployment, validation,
failover testing, and troubleshooting.

The load-balancer layer provides a stable Kubernetes API endpoint even
if one load-balancer VM becomes unavailable.

### Lab architecture

  ----------------------------------------------------------------------------
  Component        Hostname                  Host-only IP Role
  ---------------- ---------------- --------------------- --------------------
  Control plane 1  `k8s01`                `192.168.56.18` Kubernetes API
                                                          server

  Control plane 2  `k8s02`                `192.168.56.19` Kubernetes API
                                                          server

  Control plane 3  `k8s03`                `192.168.56.20` Kubernetes API
                                                          server

  Load balancer 1  `k8s07`                `192.168.56.24` Preferred
                                                          HAProxy/Keepalived
                                                          node

  Load balancer 2  `k8s08`                `192.168.56.25` Standby
                                                          HAProxy/Keepalived
                                                          node

  Virtual IP       `k8s-api`              `192.168.56.26` Stable Kubernetes
                                                          API endpoint
  ----------------------------------------------------------------------------

-   Host-only network: `192.168.56.0/24`
-   Host-only interface on both load balancers: `enp0s8`
-   NAT interface: `enp0s3`
-   Kubernetes API port: TCP `6443`
-   API endpoint: `k8s-api:6443` (`192.168.56.26:6443`)
-   Preferred node: `k8s07`, Keepalived priority `150`
-   Backup node: `k8s08`, Keepalived priority `100`
-   VRRP virtual router ID: `51`
-   Keepalived uses unicast VRRP between `192.168.56.24` and
    `192.168.56.25`.

> The addresses and interface names above are specific to this lab.
> Confirm them before reusing the configuration in another environment.

## 2. What do HAProxy and Keepalived do?

### HAProxy

HAProxy is a high-performance load balancer and proxy. In this design it
listens on TCP port `6443` on each load-balancer VM and forwards
connections to the Kubernetes API servers:

-   `192.168.56.18:6443` (`k8s01`)
-   `192.168.56.19:6443` (`k8s02`)
-   `192.168.56.20:6443` (`k8s03`)

The frontend uses TCP mode. This is intentional: HAProxy forwards the
encrypted Kubernetes API TLS connection without decrypting it or
terminating TLS. The Kubernetes API server remains responsible for TLS.

The backend uses round-robin balancing and TCP health checks. A backend
becomes eligible for new connections when its health check succeeds.
Existing TCP connections are not migrated between API servers if a
backend or load balancer fails; clients normally reconnect.

### Keepalived

Keepalived provides high availability by managing a Virtual IP address
(VIP) using VRRP (Virtual Router Redundancy Protocol).

In this lab:

-   `k8s07` has priority `150` and is the preferred MASTER.
-   `k8s08` has priority `100` and normally stays BACKUP.
-   The active MASTER owns `192.168.56.26`.
-   If the MASTER stops advertising or its tracked HAProxy check fails,
    the BACKUP can become MASTER and add the VIP to its `enp0s8`
    interface.
-   When the higher-priority `k8s07` returns, it can reclaim the VIP
    because preemption has not been disabled.

Keepalived sends gratuitous ARP announcements when the VIP moves so
other machines can update their IP-to-MAC address mappings.

### How they work together

1.  Kubernetes clients connect to `192.168.56.26:6443`.
2.  Keepalived ensures the VIP is owned by one load balancer at a time.
3.  HAProxy on the owner accepts the TCP connection.
4.  HAProxy forwards it to a healthy Kubernetes API server.
5.  If one API backend is unhealthy, HAProxy can send new connections to
    another healthy backend.
6.  If the active load balancer fails, Keepalived moves the VIP to the
    standby load balancer.

**Important health-check distinction:** the current Keepalived script
checks whether the local HAProxy service is active. It does not check
whether at least one Kubernetes API backend is healthy. HAProxy performs
backend health checks independently. If you want VIP failover when all
API backends are unavailable, design and test a separate end-to-end
health check before adding it to Keepalived.

## 3. Network and VM prerequisites

Each load balancer has two network adapters:

  -----------------------------------------------------------------------
  Adapter                 Interface               Purpose
  ----------------------- ----------------------- -----------------------
  Adapter 1               `enp0s3`                VirtualBox NAT Network;
                                                  default route/internet
                                                  access

  Adapter 2               `enp0s8`                Host-only network;
                                                  node-to-node traffic
                                                  and VIP
  -----------------------------------------------------------------------

Expected addresses:

``` text
k8s07  enp0s3  10.0.2.15/24       (NAT)
       enp0s8  192.168.56.24/24  (Host-only)

k8s08  enp0s3  10.0.2.15/24       (NAT)
       enp0s8  192.168.56.25/24  (Host-only)
```

The duplicated NAT address is normal when each VM has its own VirtualBox
NAT network. The host-only addresses must be unique.

Verify the interfaces:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "ip -4 addr show dev enp0s8"

ansible load_balancers -m command \
  -a "ip route"
```

The default route should remain through the NAT interface. The host-only
subnet should be directly connected through `enp0s8`.

Verify connectivity from both load balancers to the control-plane nodes:

``` bash
ansible load_balancers -m shell \
  -a "ping -c 3 -W 2 192.168.56.18"

ansible load_balancers -m shell \
  -a "ping -c 3 -W 2 192.168.56.19"

ansible load_balancers -m shell \
  -a "ping -c 3 -W 2 192.168.56.20"
```

Verify communication between the load balancers:

``` bash
ansible k8s07 -m shell -a "ping -c 3 -W 2 192.168.56.25"
ansible k8s08 -m shell -a "ping -c 3 -W 2 192.168.56.24"
```

Ping validates basic IP reachability, not that VRRP protocol 112 is
passing. VRRP communication should also be confirmed through Keepalived
logs or packet capture.

### VIP duplicate-address check

Before enabling Keepalived for the first time, ensure `192.168.56.26` is
not configured on either node and is not already in use elsewhere.

Check the interfaces:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "ip -4 addr show dev enp0s8"
```

Then, while the VIP is not configured locally, perform duplicate-address
detection from a host on the same Layer-2 network:

``` bash
sudo arping -D -I <host-only-interface> -c 3 192.168.56.26
```

Use an appropriate interface on the machine running the command. No ARP
replies is the expected result. Do not run this test from a node that
already owns the VIP: a local VIP can make the result misleading.

## 4. Ansible project layout

The relevant project structure is:

``` text
kubernetes-ansible-preparation/
├── ansible.cfg
├── inventory/
│   └── hosts.ini
├── group_vars/
│   └── load_balancers.yml
├── templates/
│   ├── haproxy.cfg.j2
│   └── keepalived.conf.j2
└── playbooks/
    ├── prepare-k8s.yml
    └── configure-load-balancers.yml
```

Run commands from the project root so that the configured inventory and
relative paths resolve correctly.

Example `ansible.cfg`:

``` ini
[defaults]
inventory = ./inventory/hosts.ini
host_key_checking = False
retry_files_enabled = False
interpreter_python = auto_silent
```

For a long-lived or production environment, re-enable host-key checking
after the SSH host keys are correctly established.

### Inventory

The load-balancer group should include the per-host Keepalived state and
priority:

``` ini
[load_balancers]
k8s07 ansible_host=192.168.56.24 keepalived_state=MASTER keepalived_priority=150
k8s08 ansible_host=192.168.56.25 keepalived_state=BACKUP keepalived_priority=100
```

The complete inventory also contains the `control_plane`, `workers`, and
`kube_nodes` groups. Ensure the `all` group variables set the correct
SSH user and privilege escalation for your VMs.

### Group variables

The file `group_vars/load_balancers.yml` holds shared settings:

``` yaml
---
lb_interface: enp0s8
lb_subnet: 192.168.56.0/24

k8s_api_vip: 192.168.56.26
k8s_api_vip_cidr: 24
k8s_api_port: 6443

keepalived_router_id: 51
keepalived_advert_interval: 1
keepalived_primary_ip: 192.168.56.24
keepalived_backup_ip: 192.168.56.25

haproxy_frontend_port: 6443
haproxy_backend_name: kubernetes_api

k8s_control_planes:
  - name: k8s01
    ip: 192.168.56.18
    port: 6443
  - name: k8s02
    ip: 192.168.56.19
    port: 6443
  - name: k8s03
    ip: 192.168.56.20
    port: 6443
```

If the playbook explicitly loads this file with `vars_files`, its
play-level entry should be:

``` yaml
vars_files:
  - ../group_vars/load_balancers.yml
```

The `vars_files` key belongs at the play level, alongside `hosts`,
`become`, and `gather_facts`, not under `tasks`.

## 5. HAProxy configuration

The Jinja2 template is `templates/haproxy.cfg.j2`:

``` jinja2
global
    log         127.0.0.1 local2
    chroot      /var/lib/haproxy
    maxconn     4000
    user        haproxy
    group       haproxy

defaults
    mode                    tcp
    log                     global
    option                  tcplog
    option                  dontlognull

    timeout connect         10s
    timeout client          1m
    timeout server          1m

frontend kubernetes_api_frontend
    bind *:{{ haproxy_frontend_port }}
    default_backend {{ haproxy_backend_name }}

backend {{ haproxy_backend_name }}
    mode tcp
    balance roundrobin
    option tcp-check
{% for node in k8s_control_planes %}
    server {{ node.name }} {{ node.ip }}:{{ node.port }} check inter 3s fall 3 rise 2
{% endfor %}
```

Key configuration decisions:

-   `mode tcp` provides TCP-level proxying and TLS passthrough.
-   `bind *:6443` allows the service to accept traffic addressed to the
    VIP when the VIP is local, on either load balancer.
-   `balance roundrobin` distributes new connections across eligible
    backends.
-   `option tcp-check` and each server's `check` enable TCP health
    checks.
-   `inter 3s` sets the health-check interval; `fall 3` requires three
    failed checks before marking a backend down; `rise 2` requires two
    successful checks before marking it up.
-   The template intentionally does not define a `pidfile`, `daemon`, or
    a stats socket. The packaged systemd unit manages the process and
    PID file. The earlier stats-socket configuration failed because
    `/run/haproxy/admin.sock` could not be created when its parent
    directory did not exist.

Validate the rendered configuration on both load balancers:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "haproxy -c -f /etc/haproxy/haproxy.cfg"
```

Expected result includes:

``` text
Configuration file is valid
```

Check service status and listener:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl is-active haproxy"

ansible load_balancers -b --ask-become-pass -m shell \
  -a "ss -lntp | grep ':6443'"
```

The listener is expected to show `0.0.0.0:6443` because the current
template binds to `*:6443`. This lab uses an isolated VirtualBox
network; do not expose this listener to untrusted networks. In a
production design, apply appropriate network restrictions and access
controls.

## 6. Keepalived configuration

The template is `templates/keepalived.conf.j2`:

``` jinja2
global_defs {
    router_id {{ inventory_hostname | upper }}
    enable_script_security
    script_user root
}

vrrp_script chk_haproxy {
    script "/usr/local/sbin/check_haproxy.sh"
    interval 2
    timeout 2
    fall 2
    rise 2
    weight 0
    user root
}

vrrp_instance VI_K8S_API {
    state {{ keepalived_state }}
    interface {{ lb_interface }}

    virtual_router_id {{ keepalived_router_id }}
    priority {{ keepalived_priority }}
    advert_int {{ keepalived_advert_interval }}

    unicast_src_ip {{ ansible_host }}

    unicast_peer {
{% if inventory_hostname == "k8s07" %}
        {{ keepalived_backup_ip }}
{% else %}
        {{ keepalived_primary_ip }}
{% endif %}
    }

    virtual_ipaddress {
        {{ k8s_api_vip }}/{{ k8s_api_vip_cidr }} dev {{ lb_interface }}
    }

    track_script {
        chk_haproxy
    }
}
```

The health-check script `/usr/local/sbin/check_haproxy.sh`:

``` bash
#!/bin/bash
/usr/bin/systemctl is-active --quiet haproxy
```

The Ansible deployment gives this script root ownership and mode `0750`.

Important details:

-   `interface enp0s8` keeps VRRP and the VIP on the host-only network.
-   `unicast_src_ip` and `unicast_peer` configure unicast VRRP between
    the two known peers.
-   VRRP is IP protocol 112; it is not TCP port 112 or UDP port 112.
-   `virtual_router_id` must match on both peers and should not conflict
    with another VRRP instance on the same Layer-2 segment.
-   Higher priority wins the election.
-   `weight 0` makes a failed tracked script put the instance into a
    fault state, allowing the other node to take over.
-   No VRRP password is configured. Legacy VRRP simple-password
    authentication is not a substitute for network security; isolate and
    restrict the VRRP network instead.
-   With the current configuration, the preferred node can preempt the
    backup after recovery. This is why the VIP returned to `k8s07` after
    it was restarted.

## 7. Deploy with Ansible

The playbook is `playbooks/configure-load-balancers.yml`. It should
perform these operations:

1.  Target only the `load_balancers` inventory group.
2.  Install `haproxy` and `keepalived`.
3.  Stop and disable `firewalld` for this isolated lab, as explicitly
    chosen for this environment.
4.  Render `/etc/haproxy/haproxy.cfg`.
5.  Validate the HAProxy configuration.
6.  Install `/usr/local/sbin/check_haproxy.sh`.
7.  Render `/etc/keepalived/keepalived.conf`.
8.  Validate the Keepalived configuration.
9.  Enable and start HAProxy.
10. Enable and start Keepalived.

Run from the repository root:

``` bash
ansible-playbook playbooks/configure-load-balancers.yml --syntax-check

ansible-playbook playbooks/configure-load-balancers.yml --ask-become-pass
```

The configuration validation commands used by the playbook are:

``` bash
haproxy -c -f /etc/haproxy/haproxy.cfg
keepalived -t -f /etc/keepalived/keepalived.conf
```

After deployment:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl is-active haproxy"

ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl is-active keepalived"
```

Both services should report `active` on both nodes.

## 8. Validation and failover testing

### Check VIP ownership

Run:

``` bash
ansible load_balancers -b --ask-become-pass -m shell \
  -a "ip -4 -o addr show dev enp0s8 | grep 192.168.56.26 || true"
```

Only one node should display `192.168.56.26/24`.

Normal state after deployment:

``` text
k8s07: 192.168.56.26/24
k8s08: no VIP
```

### Check Keepalived state in logs

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "journalctl -u keepalived -b --no-pager -n 50"
```

Expected messages include:

-   On the preferred node: `Entering MASTER STATE`
-   On the standby node: `Entering BACKUP STATE`
-   On a node taking over: `setting VIPs`
-   On the node relinquishing ownership: `removing VIPs`

### Test failover

Perform this test only when you are comfortable interrupting connections
through the API endpoint. At this stage of the lab, the Kubernetes API
servers have not yet been initialized.

1.  Confirm the VIP is currently on `k8s07`.

2.  Stop Keepalived on `k8s07`:

    ``` bash
    ansible k8s07 -b --ask-become-pass -m systemd \
      -a "name=keepalived state=stopped"
    ```

3.  Check VIP ownership:

    ``` bash
    ansible load_balancers -b --ask-become-pass -m shell \
      -a "ip -4 -o addr show dev enp0s8 | grep 192.168.56.26 || true"
    ```

4.  Expected result: the VIP appears on `k8s08`, and the logs on `k8s08`
    show `Entering MASTER STATE`.

5.  Restore Keepalived on `k8s07`:

    ``` bash
    ansible k8s07 -b --ask-become-pass -m systemd \
      -a "name=keepalived state=started enabled=true"
    ```

6.  Because `k8s07` has the higher priority and preemption is enabled,
    it should reclaim the VIP.

7.  Verify that only one node owns the VIP.

The lab test succeeded: when `k8s07` was stopped, `k8s08` entered MASTER
and acquired the VIP; after `k8s07` was restored, the VIP returned to
`k8s07`.

### Test the endpoint

After the Kubernetes API servers have been initialized, verify name
resolution and the endpoint:

``` bash
getent hosts k8s-api
nc -vz 192.168.56.26 6443
```

The name should resolve to `192.168.56.26`. A successful TCP connection
confirms that a listener is reachable; it does not by itself prove
Kubernetes API health or authentication.

## 9. Troubleshooting guide

### A. Ansible says `haproxy_frontend_port` is undefined

**Likely cause:** Ansible did not load the group variables file, or the
variable is absent/misspelled.

Check:

``` bash
pwd
find . -maxdepth 4 -type f | sort
cat group_vars/load_balancers.yml
```

If the playbook uses `vars_files`, confirm the following is at the play
level:

``` yaml
vars_files:
  - ../group_vars/load_balancers.yml
```

Use the correct relative path from the playbook. A temporary debug task
in the same play can confirm that `haproxy_frontend_port` resolves to
`6443`.

### B. HAProxy service fails to start: duplicate PID file

A log such as:

``` text
'pidfile' already specified
```

means both the packaged systemd service and the HAProxy configuration
are setting the PID file. Remove the `pidfile` directive from the custom
template and let the packaged service manage it.

### C. HAProxy fails to start: stats socket path does not exist

A log such as:

``` text
cannot bind UNIX socket ... /run/haproxy/admin.sock
No such file or directory
```

means the socket's parent directory is missing or inaccessible. The
current lab template avoids this optional socket entirely. If you later
need the HAProxy runtime stats socket, create and manage its parent
directory with correct ownership, permissions, and lifecycle before
enabling it.

Check:

``` bash
systemctl status haproxy --no-pager -l
journalctl -u haproxy -b --no-pager -n 60
haproxy -c -f /etc/haproxy/haproxy.cfg
```

### D. HAProxy is active but API backends are DOWN

Before kubeadm initializes the control-plane nodes, nothing may be
listening on their TCP port `6443`. Backend DOWN status is therefore
expected at this stage.

After Kubernetes API servers are running, check connectivity from each
load balancer:

``` bash
ansible load_balancers -m shell \
  -a "nc -vz -w 2 192.168.56.18 6443"

ansible load_balancers -m shell \
  -a "nc -vz -w 2 192.168.56.19 6443"

ansible load_balancers -m shell \
  -a "nc -vz -w 2 192.168.56.20 6443"
```

Also inspect HAProxy logs and configuration. Do not interpret a
successful HAProxy process status as proof that any backend is healthy.

### E. VIP appears on both nodes or on neither node

Check service status and logs:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl status keepalived --no-pager -l"

ansible load_balancers -b --ask-become-pass -m command \
  -a "journalctl -u keepalived -b --no-pager -n 80"
```

Check that both peers have matching values for:

-   `virtual_router_id`
-   `interface`
-   `advert_int`
-   VIP address and prefix
-   Unicast peer addresses

Check the local addresses:

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "ip -4 addr show dev enp0s8"
```

A split-brain condition (both nodes MASTER) can indicate that VRRP
advertisements are not reaching the peer. Check unicast peer
configuration, VirtualBox host-only networking, and IP protocol 112.
Capture traffic if needed:

``` bash
sudo tcpdump -ni enp0s8 'ip proto 112'
```

Run packet capture on the relevant VM while observing the peer. Basic
ping connectivity does not prove VRRP protocol traffic is passing.

### F. Keepalived reports script failures

Check the script and its permissions:

``` bash
ansible load_balancers -b --ask-become-pass -m shell \
  -a "ls -l /usr/local/sbin/check_haproxy.sh; cat /usr/local/sbin/check_haproxy.sh"

ansible load_balancers -b --ask-become-pass -m command \
  -a "/usr/bin/systemctl is-active haproxy"
```

The script must be executable and its command path must exist. Check
SELinux denials if the service or script is blocked by policy.

### G. VIP moved but clients cannot reach it

Check:

1.  VIP is assigned to exactly one load balancer.
2.  HAProxy is active on that node.
3.  HAProxy is listening on TCP `6443`.
4.  Client routes and subnet are correct.
5.  Gratuitous ARP updates are reaching the network.
6.  No duplicate IP or stale static ARP entry exists.

Useful commands:

``` bash
ip neigh show 192.168.56.26
ping -c 3 192.168.56.26
nc -vz 192.168.56.26 6443
```

A ping test may fail if ICMP is restricted; TCP connectivity to port
`6443` is the more relevant test for this service.

### H. Check service and listener status quickly

``` bash
ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl is-active haproxy"

ansible load_balancers -b --ask-become-pass -m command \
  -a "systemctl is-active keepalived"

ansible load_balancers -b --ask-become-pass -m shell \
  -a "ss -lntp | grep ':6443'"

ansible load_balancers -b --ask-become-pass -m shell \
  -a "ip -4 -o addr show dev enp0s8"
```

## 10. Firewall and security notes

For this isolated VirtualBox lab, `firewalld` was stopped and disabled
on the load balancers at the user's request. This is a lab convenience,
not a production recommendation.

For a production or shared network, do not simply disable the host
firewall. Define and test least-privilege rules for:

-   TCP `6443` from authorized Kubernetes API clients to the VIP/load
    balancers.
-   TCP `6443` from the load balancers to the control-plane API servers.
-   IP protocol `112` between the two Keepalived peers on the intended
    interface.
-   Required administration and monitoring traffic.

The current HAProxy template binds to `*:6443`, so the service listens
on all local IPv4 interfaces. Restrict network access appropriately,
especially if a NAT or external interface can be reached from other
systems.

Do not expose the Kubernetes API endpoint to untrusted networks. Use
Kubernetes TLS, authentication, authorization, and appropriate network
segmentation.

## 11. Current implementation status

As of the lab validation:

  -----------------------------------------------------------------------
  Item                                Result
  ----------------------------------- -----------------------------------
  HAProxy installed on `k8s07` and    Completed
  `k8s08`                             

  HAProxy configuration validated     Completed

  HAProxy active on both nodes        Completed

  HAProxy listening on TCP `6443`     Completed

  Keepalived installed and configured Completed

  Keepalived active on both nodes     Completed

  `k8s07` preferred MASTER election   Confirmed

  `k8s08` BACKUP election             Confirmed

  VIP `192.168.56.26` ownership       Confirmed

  Failover from `k8s07` to `k8s08`    Tested successfully

  VIP recovery to `k8s07`             Tested successfully

  Kubernetes API backends             Pending Kubernetes control-plane
                                      initialization

  End-to-end Kubernetes API request   Pending Kubernetes control-plane
  through VIP                         initialization
  -----------------------------------------------------------------------

## 12. Next phase

After confirming VM resources and the Kubernetes node prerequisites, the
next phase is to install and configure `kubeadm`, `kubelet`, and
`kubectl`, initialize the first control-plane node using `k8s-api:6443`
as the control-plane endpoint, join the remaining control-plane nodes,
install the CNI plugin, and join the workers.

The load-balancer endpoint to use in the Kubernetes cluster
configuration is:

``` text
k8s-api:6443
```

The endpoint's DNS name must resolve to `192.168.56.26` on all
Kubernetes nodes and on any administration machine that needs to access
the API.
