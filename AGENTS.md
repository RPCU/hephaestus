# Hephaestus Agents

Hephaestus is RPCU's NixOS-based operating system for reproducible, declarative cloud infrastructure. This document describes all agents deployed in the system.

## Overview

An "agent" in Hephaestus refers to any autonomous system service or component that manages infrastructure operations. These include Kubernetes services, VPN agents, deployment orchestrators, and cloud initialization services. All agents operate within the NixOS declarative paradigm where configuration is reproducible, version-locked, and atomic.

## Git & Deploy Policy (for AI agents)

AI agents MAY branch, commit, push, open/rebase PRs, merge to `main` and deploy
(`colmena apply --on <host>`) when needed. **For a big change, wait for the
user's approval before merging to `main`.**

- Never commit on `main`: feature branch → Conventional Commit → push → PR →
  rebase on `origin/main` → `gh pr merge <pr> --rebase` → delete the branch.
- **Merging IS a deployment**: ginx on lucy/makise/quinn (and sunraku) polls `main` and runs
  `colmena apply-local`, so every node picks it up within ~5 min. For
  anything touching the kubelet, networking or reboots, roll it out host by
  host from the branch first (`colmena apply --on lucy`, check, then makise,
  then quinn) and merge afterwards so ginx has nothing left to change.
- After a reboot or any OVS/OVN restart on a node, restart keepalived there.
- Big change = kubelet/containerd/kernel/network/keepalived changes on the
  baremetal nodes, anything needing a reboot, or anything with an unclear
  rollback. When unsure, treat it as big.

---

## Agents

### 1. Kubelet - Kubernetes Node Agent

**Type:** Kubernetes system service agent  
**Location:** `nixosModules/kubernetes/default.nix` (Lines 195-227)  
**Version:** v1.35.2 (configurable)  
**Status:** Enabled when `customNixOSModules.kubernetes.enable = true`

**Purpose:** Manages container lifecycle, pod operations, and node coordination on Kubernetes nodes.

**Features:**

- Pod lifecycle management
- Container runtime integration (containerd)
- CNI networking plugin support
- Health checks and probes
- Storage volume management
- Node status reporting

**Systemd Configuration:**

- Always restart with 10-second delay
- Integrated with containerd, CNI plugins, and system utilities
- Listens on node's private IP address

**Hypervisor partition (rpcuIaaSCP nodes lucy/makise/quinn):** OpenStack VMs
(qemu in `machine.slice`) share these hosts with pods but are invisible to the
kubelet. `customNixOSModules.rpcuIaaSCP.hostPartition` (set per host in
`profiles/<host>/default.nix`) carves the VM share out via kubelet
`systemReserved` (cpu/memory) and sets `machine.slice` CPUWeight. The VM share
MUST match the nova placement budget in argus
`infrastructure/yaook/nova-placement-reservation.yaml`. Pod requests must fit
the new allocatable BEFORE shrinking it (the kubelet re-admits pods on
restart). Roll out one host at a time: `colmena apply --on <host>`; after any
OVS/OVN restart or reboot, restart keepalived on the host.

---

### 2. SSH Agent - SSH Credential Management

**Type:** System service agent  
**Location:** `base.nix` (Lines 166-169)  
**Status:** Enabled globally

**Purpose:** Manages SSH keys and authentication for Git operations and remote deployments.

**Configuration:**

```nix
programs = {
  ssh.startAgent = true;
  gnupg.agent.enableSSHSupport = false;
};
```

**Used for:**

- Colmena deployments
- Git operations
- Remote access

---

### 3. QEMU Guest Agent - Virtual Machine Management

**Type:** Cloud/Virtualization guest agent  
**Location:** `profiles/kaas/default.nix` (Lines 65-74)  
**Profile:** kaas (Kubernetes-as-a-Service - cloud deployments)  
**Status:** Force-enabled on cloud instances

**Purpose:** Enables host-to-guest communication for KVM/QEMU VMs.

**Capabilities:**

- VM lifecycle reporting
- Hot-plug device support
- Guest memory status
- File operations

---

### 4. Cloud-Init - Cloud Instance Initialization

**Type:** Cloud provisioning/initialization agent  
**Location:** `profiles/kaas/default.nix` (Lines 75-78)  
**Status:** Enabled on cloud deployments

**Purpose:** Bootstraps cloud instances with network configuration and service initialization.

**Configuration:**

```nix
services.cloud-init = {
  enable = true;
  network.enable = true;
};
```

**Features:**

- Network configuration automation
- User/SSH key setup
- Package installation
- Cloud provider metadata integration
- Boot completion signaling

**Boot Flow:** Waits for `/var/lib/cloud/instance/boot-finished` before proceeding

---

### 5. Netbird - Network Mesh VPN Agent

**Type:** Network mesh/VPN agent  
**Locations:**

- `nixosModules/rpcuIaaSCP.nix` (Line 407)
- `profiles/sunraku/default.nix` (Line 15)

**Status:** Enabled on RpcuIaaSCP cluster nodes and sunraku VPS

**Purpose:** Provides secure peer-to-peer network connectivity across infrastructure.

**Features:**

- WireGuard-based encryption
- Point-to-point mesh networking
- Centralized control, decentralized data plane
- Inter-cluster node communication
- VPN connectivity for remote infrastructure

---

### 6. Colmena - Infrastructure Orchestration Framework

**Type:** Distributed configuration management agent  
**Location:** `hive.nix`  
**Status:** Active (deployment framework)

**Purpose:** Manages declarative NixOS configuration across multiple nodes.

**Managed Nodes:**

- **lucy** - Control Plane Primary (IP: 10.0.0.2, Priority: 100, baremetal)
- **makise** - Control Plane Secondary (IP: 10.0.0.3, Priority: 99, baremetal)
- **quinn** - Control Plane Tertiary (IP: 10.0.0.4, Priority: 98, baremetal)
- **sunraku** - Infrastructure VPS

**Features:**

- Build-on-target capability
- Local deployment support (`colmena apply-local`)
- Per-node target configuration
- Shared NixPkgs across all nodes

---

### 7. Ginx - Continuous Deployment/GitOps Agent

**Type:** GitOps/continuous deployment agent  
**Location:** `nixosModules/ginx.nix`  
**Status:** Optional (configurable)

**Purpose:** Watches remote Git repository and automatically deploys updates.

**Configuration:**

```nix
services.ginx = {
  enable = true;
  ExecStart = "ginx --source https://github.com/rpcu/hephaestus -b main -n 60 ...";
  Restart = "always";
};

timers.ginx-timer = {
  OnUnitActiveSec = "5min";
};
```

**Features:**

- 60-second polling interval
- 5-minute systemd timer trigger
- Exit-on-failure mode
- Automatic restart on failure
- Integration with colmena for deployment

**Deployment Flow:**

```
Git Repository Update
  ↓ ginx polls (60s) / timer (5min)
  ↓ colmena apply-local
  ↓ SSH Agent authenticates
  ↓ Configuration Applied
```

---

### 8. Kubeadm - Kubernetes Cluster Bootstrap Agent

**Type:** Kubernetes bootstrap/cluster initialization agent  
**Location:** `nixosModules/kubernetes/default.nix` (Lines 31-72)  
**Version:** v1.35.2 (configurable)

**Purpose:** Initializes and manages Kubernetes cluster bootstrap and node operations.

#### Associated Scripts:

**a) initKubeadm** - Cluster Initialization

- Location: `nixosModules/rpcuIaaSCP.nix` (Lines 102-156)
- Deploys kube-vip for HA
- Initializes cluster from bootstrap.yaml
- Extracts join credentials (token + certificate key)
- Configures kubectl access
- Applies node labels

**b) joinCPKubeadm** - Control Plane Node Join

- Location: `nixosModules/rpcuIaaSCP.nix` (Lines 158-197)
- Arguments: TOKEN CERTIFICATE_KEY
- Populates join configuration from template
- Joins node as control plane member
- Deploys node's kube-vip
- Applies node labels

**c) kubeadm-upgrade** - Automated Cluster Upgrades

- Location: `nixosModules/kubernetes/default.nix` (Lines 54-72)
- Scheduled via 5-minute systemd timer
- Detects version mismatches
- Upgrades control plane or worker nodes
- Uses kubectl for version detection

---

### 9. Kube-VIP - Kubernetes API Server HA Agent

**Type:** Kubernetes HA/virtual IP management  
**Location:** `nixosModules/rpcuIaaSCP.nix` (Lines 79-100)  
**Image:** `ghcr.io/kube-vip/kube-vip:v1.0.4`

**Purpose:** Manages virtual IP for Kubernetes API server with failover.

**Configuration:**

- Virtual IP: 10.0.0.5:6443
- Interface: VLAN 4000 on primary network
- Features: ARP-based, leader election; control-plane VIP only. No `--services`
  (`svc_enable: "false"`): Cilium LB-IPAM + L2 announcements own the
  LoadBalancer IPs (10.0.0.240-253). With services mode on, the kube-vip leader
  bound every LB IP as a local /32 and out-ARPed Cilium, so traffic forwarded
  to it from NetBird (`wt0`, not a Cilium device) got "connection refused".
  The manifest is written once at bootstrap: existing nodes need
  `svc_enable` set to `"false"` in `/etc/kubernetes/manifests/kube-vip.yaml`.

**Functions:**

- API server endpoint failover
- Control plane HA
- Service LoadBalancer support
- Runs as static pod via kubelet

---

### 10. Tandem Relay - Co-op UDP Relay

**Type:** Application service (Docker container managed by NixOS)  
**Location:** `nixosModules/tandemRelay/default.nix`  
**Image:** `zot.rpcu.io/public/tandem-relay:<tag>` (published by tandem's CI,
tags `<sha8>` and versions; `customNixOSModules.tandemRelay.tag`)  
**Status:** Enabled on sunraku with `customNixOSModules.tandemRelay.enable`
(in `profiles/sunraku/default.nix`)

**Purpose:** Relays UDP traffic between the players of tandem (a Cyberpunk
2077 co-op mod, https://github.com/Banh-Canh/tandem, operator guide
`docs/relay.md`) who cannot reach each other directly, and hands hosts a join
code. Keeps nothing on disk.

**Ports:**

- **UDP 27460** (`udpPort`): players, on every address (IPv4 and IPv6),
  opened by `openFirewall` (the firewall itself is off in `base.nix`)
- **TCP 8080** (`httpListen`, default `127.0.0.1:8080`): `/healthz`,
  `/readyz`, `/metrics`, `/debug/vars`; never public. Set it to the host's
  NetBird (`wt0`) address to scrape it over the VPN
- UDP 27461 (`frontPort`) only for a fleet of replicas (`peers`): sunraku
  runs a lone relay, with neither

**Container (`docker-tandem-relay.service`):**

- `--network=host`: the relay must see players' real source addresses (its
  rate and join code limits are per source); Docker's port publishing can
  hide them
- Read-only rootfs, `--cap-drop=ALL`, `no-new-privileges`, user
  `65532:65532` (the image's), 128 MiB, 64 pids; logs to journald;
  restarted always by systemd. No health check: the image has no shell
- Host tokens (who may open a session): `/etc/tandem-relay/host-tokens`,
  written by hand (root, 0600, one `tandem-relay token` per host), never in
  Git or the Nix store. The service copies it for the container at start and
  starts without it (the relay runs open: an empty copy, every host on the
  open mode's caps); restart the service after changing it

---

### 11. Garage Backup - S3 for the Clusters' Backups

**Type:** Storage service (NixOS `services.garage` behind nginx)  
**Location:** `nixosModules/garageBackup/`  
**Status:** Enabled on sunraku with `customNixOSModules.garageBackup.enable`

**Purpose:** Receives the clusters' backups off the baremetal hosts and their
Ceph. A single copy (replication factor 1): it protects data that is still live
elsewhere. Same provider as the hosts, so keep a second copy elsewhere.

- **Endpoint:** `https://garage.rpcu.io:3943` (the name only, not the IP; DNS-only
  A record in Cloudflare to sunraku, else the `*.rpcu.io` wildcard sends it to the
  clusters), region `garage`, path-style, bucket `rpcu-backups`. Not on NetBird: pods can't route to other peers' VPN
  addresses
- **Access:** nginx.service only accepts `allowedClients` (systemd
  `IPAddressAllow`, as the host's firewall is off). Any other nginx vhost added
  to sunraku gets the same filter
- **Size cap:** 10 GB bucket quota (`maxSize`); past it, uploads fail with 403
  and existing backups stay readable. sunraku had 21 GB free in Dec 2026
- **Secrets:** generated on the host at first start in `/var/lib/garage-backup`
  (RPC secret, admin token, self-signed certificate that clients pin), never in Git. Read
  what the clients need on sunraku:
  `sudo garage key info --show-secret rpcu-backups` and
  `sudo cat /var/lib/garage-backup/tls.crt`
- **Web UI** (Garage 2.6+, from the `nixpkgs-unstable` pin): served under `/ui/`
  on the same port, to the same `allowedClients`. Open it through atlas' SSO proxy
  at `https://garage.production.rpcu.lan`, or, with the clusters down,
  `ssh -L 3903:localhost:3903 sunraku` and `http://localhost:3903`. Log in with
  `GARAGE_ADMIN_TOKEN` from `/var/lib/garage-backup/garage.env`

---

### 12. Rūsternetes - Kubernetes in One Process (alternative to kubeadm)

**Type:** Kubernetes control plane and node agent  
**Location:** `nixosModules/rusternetes/` (package: `package.nix`, source pinned
by commit in npins as `rusternetes`)  
**Status:** Not enabled on any machine
(`customNixOSModules.rusternetes.enable`)

**Purpose:** Runs https://github.com/calfonso/rusternetes: the API server,
scheduler, controllers, kubelet, kube-proxy and cluster DNS, rewritten in Rust,
as one service on top of containerd. Never enable it with
`customNixOSModules.kubernetes` on the same machine.

- **Known problem, understand it before any real use:** the control plane froze
  once, in a test with one worker, for an unknown reason. The API server
  accepted connections without answering, even on the machine itself, for at
  least 40 seconds, until the test ended. systemd doesn't restart a frozen
  process. Not seen again in 26 minutes of longer runs
- **Pods with `hostNetwork` don't start**, as Rūsternetes' kubelet sends a
  hostname for every pod (`crates/kubelet/src/runtime.rs:2549` of its source):
  `runc create failed: unable to set hostname without a private UTS namespace`.
  No Cilium agent, kube-vip or most CSI node plugins until that is fixed
- **One machine:** `enable` is enough; the state is a SQLite file in
  `/var/lib/rusternetes`. `KUBECONFIG=/etc/rusternetes/admin.conf kubectl ...`
- **Workers:** list their addresses in `workers` on the control plane (the state
  is then in etcd) and set `controlPlane` and a `podSubnet` of their own on
  them. Then copy each worker's certificates:
  `rusternetes-certs worker <name> <ip>` on the control plane writes a tar to
  extract in `/etc/rusternetes/pki` of the worker. Routes between the pod
  subnets are up to the host's configuration
- **`<ip>` is the address of the worker's default route**: after `src` in
  `ip route get 192.0.2.1`, run on the worker. That holds even if the worker
  reaches the control plane with another one, as lucy, makise and quinn would
  over VLAN 4000. With another address the worker is `Ready`, but logs and exec
  fail on that worker. `workers` then lists both addresses, or its pods have no
  DNS
- **Services, in order:** `rusternetes-certs` (CA once, the other certificates at
  every boot), `containerd`, `etcd` (with workers only), `rusternetes`
- **Ports:** the firewall is off in `base.nix`, so the module closes its own
  ports in one nftables table, `rusternetes`:
  - TCP 2379 (with workers), etcd, is the whole state without TLS or password:
    open to the `workers` only, and each worker stops its pods from reaching
    port 2379 of any other machine, so an etcd run in pods can't span machines.
    This can't stop a pod with `hostNetwork`, if those start one day
  - TCP 10250 gives any pod's logs and the kubelet's metrics without a password:
    this machine only. Nothing uses it from elsewhere
  - TCP and UDP 10053 is the cluster DNS: this machine, its pods and the
    `workers`
  - Left open, both ask for a certificate or a token: TCP 6443 (API server) and,
    on a worker, TCP 10255 (the API server reads logs and runs exec through it)
- **Test:** `nix-build tests/rusternetesInit.nix` (virtual machines)

---

## Deployment Architecture

### Cluster Initialization Flow

```
initKubeadm (user command)
  ↓ installKubevip
  ↓ kubeadm init (bootstraps control plane)
  ↓ kubelet (manages static pods)
  ↓ Cluster Ready
```

### Node Joining Flow

```
joinCPKubeadm TOKEN CERT_KEY
  ↓ installKubevip
  ↓ kubeadm join
  ↓ kubelet (joins cluster)
  ↓ Node Integrated
```

### Continuous Deployment Flow

```
Git Repository Update
  ↓ ginx polls (60s) / timer (5min)
  ↓ colmena apply-local
  ↓ SSH Agent authenticates
  ↓ Configuration Applied
```

### Cloud Instance Bootstrap Flow

```
KVM/QEMU Launch
  ↓ qemu-guest-agent (VM state)
  ↓ cloud-init (network + bootstrap)
  ↓ Boot completion signal
  ↓ Final colmena configuration
  ↓ System Ready
```

---

## Module Dependencies

```
hive.nix (Colmena deployment framework)
  ├─ base.nix (shared base configuration)
  │  ├─ kubernetes/default.nix (conditionally)
  │  ├─ networkManager.nix
  │  ├─ chrony.nix
  │  ├─ ginx.nix (conditionally)
  │  ├─ rpcuIaaSCP.nix (conditionally)
  │  ├─ tandemRelay/default.nix (conditionally)
  │  ├─ garageBackup/default.nix (conditionally)
  │  ├─ rusternetes/default.nix (conditionally)
  │  └─ SSH Agent (always)
  │
  ├─ profiles/*/default.nix (node-specific config)
  │  ├─ lucy/default.nix (RpcuIaaSCP + cluster config)
  │  ├─ makise/default.nix (RpcuIaaSCP + cluster config)
  │  ├─ quinn/default.nix (RpcuIaaSCP + cluster config)
  │  ├─ sunraku/default.nix (VPS + netbird + tandem relay + garage backup)
  │  └─ kaas/default.nix (cloud VM + cloud-init)
  │
  └─ users/rpcu/* (user configurations)
```

---

## Summary

| Agent             | Type          | Status   | Scope                | Purpose                  |
| ----------------- | ------------- | -------- | -------------------- | ------------------------ |
| **Kubelet**       | K8s Node      | ACTIVE   | All k8s nodes        | Pod/container lifecycle  |
| **SSH Agent**     | System        | ACTIVE   | All nodes            | Auth for deployments     |
| **QEMU Guest**    | Cloud         | ACTIVE   | kaas profile         | VM management            |
| **Cloud-Init**    | Cloud Init    | ACTIVE   | kaas profile         | Instance bootstrap       |
| **Netbird**       | Network VPN   | ACTIVE   | RpcuIaaSCP + sunraku | Mesh VPN connectivity    |
| **Colmena**       | Orchestration | ACTIVE   | All (deployment)     | Config management        |
| **Ginx**          | GitOps        | OPTIONAL | Configurable         | Continuous deployment    |
| **Kubeadm**       | K8s Bootstrap | ACTIVE   | k8s nodes            | Cluster init/join        |
| **Kube-VIP**      | K8s HA        | ACTIVE   | Control plane        | API server virtual IP    |
| **Tandem Relay**  | App (Docker)  | ACTIVE   | sunraku              | Co-op game UDP relay     |
| **Garage Backup** | Storage (S3)  | ACTIVE   | sunraku              | Receives cluster backups |
| **Rūsternetes**   | K8s (Rust)    | OPTIONAL | None yet             | Alternative to kubeadm   |

---

## Key Insights

1. **Agent Framework:** NixOS declarative system with systemd service integration
2. **Orchestration:** Colmena manages all distributed deployments; Ginx provides GitOps automation
3. **Kubernetes:** Full k8s cluster with HA via Kube-VIP + VRRP keepalived
4. **Network:** Netbird mesh provides secure inter-node communication; VLAN 4000 for cluster management
5. **Cloud Support:** Cloud-init + QEMU guest agent for cloud deployments (kaas profile)
6. **Deployment Model:** Pull-based (Git → Ginx → Colmena) with declarative NixOS configuration
7. **HA Setup:** 3-node control plane with virtual IP failover and leader election

All agents operate within the NixOS declarative paradigm where configuration is reproducible, version-locked, and atomic.

---

## Network MTU (data plane)

The OpenStack data NIC `enp3s0` (`nixosModules/rpcuIaaSCP/osconfig.nix`, in the
`networking` block) is left at the **default 1500 MTU**. Do **not** set jumbo
frames (9000) here.

Rationale: the end-to-end path is not jumbo-clean. The Hetzner vSwitch VLAN
`eno1.4000` is capped at **1400** (`nixosModules/vlanConfiguration.nix`), and
`br-ex` / `eno1` (provider + public egress) default to **1500**. A jumbo (9000)
`enp3s0` combined with Neutron advertising a 9000 tenant MTU caused oversized
frames to black-hole the moment a flow hit a 1500/1400 hop — symptoms were
flaky etcd (`127.0.0.1:2379` "operation was canceled") and intermittent TLS
handshake timeouts pulling container images on tenant VMs (e.g. the CAPI mgmt
cluster).

The matching Neutron side (`global_physnet_mtu: 1400`, `path_mtu: 1400`,
`physical_network_mtus: enp3s0:1400`) lives in the argus GitOps repo
(`infrastructure/yaook/neutron.yaml`). With OVN geneve (38B overhead) this
yields a ~1362 tenant MTU advertised to VMs via DHCP, which fits inside the
1500 `enp3s0` underlay. If you change one side, change the other.

---

## kaas images (Glance / CAPO)

`.github/workflows/openstack-image.yaml` publishes the `kaas` profile as raw
Glance images `hephaestus-kaas[-<rev>]-<release>-v<k8s>` (one per supported
Kubernetes version) for CAPO, from isaac's runners over netbird.
Their disks use one virtio-scsi controller (`hw_disk_bus`, `hw_scsi_model`), not one
PCI slot each (24 disks at most). Only VMs created from a newer image get it.

Raw images carry the whole virtual disk and every compute node downloads them,
so `kaas` stays lean: `customNixOSModules.lean.enable` (`nixosModules/lean.nix`:
no documentation, minimal fastfetch, kitty terminfo only) and the `lean = true`
user override (`homeManagerModules/server.nix`, copied from nixOS-server,
instead of nixbook's laptop zsh/git: no devenv, yazi, gh, difftastic,
git-with-svn). Disk layout (`diskImageSettings` in `default.nix`): 256M slack,
no channel copy; the disk grows on first boot. Baremetal hosts don't set
`lean`, so their systems are unchanged; keep it that way (module order in
`userConfig.nix` matters for that).
