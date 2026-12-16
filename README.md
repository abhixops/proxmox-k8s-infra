# Proxmox → Kubernetes HA homelab

Infrastructure-as-code that goes from a bare Proxmox VE host to a hardened,
highly-available Kubernetes cluster.

```
Proxmox VE                     VM provisioning and infrastructure networking
   ↓
Packer      packer/            Build reusable Ubuntu Server 24.04 VM template (optional)
   ↓
Terraform   terraform/         Clone and provision three VMs
   ↓
Ansible     ansible/           Linux configuration, hardening and Kubernetes bootstrap
   ↓
Kubernetes + kubeadm           Three HA control planes (also run workloads)
   ↓
Cilium + NFS CSI + HA infra    Networking, storage, API HA and operations
```

## Topology (3 VMs)

Sized for a single 4-core / 7.5 GB Proxmox host (`pve`, 192.168.5.250).

| VM (ID) | Role | IP | Size |
|---|---|---|---|
| k8s-node-01 (701) | `control_plane` + workloads, HAProxy, keepalived | 192.168.5.242 | 2 vCPU, 2 GB (balloon ≥1.5 GB), 40 GB |
| k8s-node-02 (702) | same | 192.168.5.243 | same |
| k8s-node-03 (703) | same | 192.168.5.244 | same |
| API VIP | keepalived floating IP | **192.168.5.241:8443** | |

```
              kubectl / clients
                      │
        VIP 192.168.5.241:8443   keepalived (unicast VRRP) on all 3 nodes
                      │
     HAProxy :8443 ─► kube-apiserver :6443 on node-01/02/03  (/readyz checks)
                      │
   node-01 ─── node-02 ─── node-03   stacked etcd (3-member quorum), workloads,
                                     Cilium (eBPF, no kube-proxy), NFS CSI
```

HAProxy listens on **8443** because it shares each node with kube-apiserver (6443).
With dedicated load-balancer VMs (`role = "loadbalancer"` in `vms`), set
`api_lb_port: 6443`. With no `worker` VMs, the control-plane taint is removed so
the nodes run workloads too.

## What each layer does

**Packer** (`packer/`): Ubuntu 24.04 autoinstall over HTTP, plain ext4 root (grows
on clone), no swap, qemu-guest-agent, cloud-init datasource for Proxmox, then
generalised (machine-id, SSH host keys and cloud-init state wiped). Output: template VM `9000`.
**Optional**: skip it and clone a template you already have (see [Using an existing template](#using-an-existing-template)).

**Terraform** (`terraform/`, `bpg/proxmox` provider): full-clones the template into the
VMs defined in `vms`. Static IPs, DNS, user and SSH keys go in through cloud-init.
Also writes `ansible/inventory/hosts.ini`.

**Ansible** (`ansible/site.yml`):
- `common`: hostname, `/etc/hosts`, base packages, chrony, timezone
- `hardening`: key-only SSH (no root, `AllowUsers`), password locked, fail2ban, auditd,
  security-only unattended upgrades (no auto-reboot), kernel sysctls (Cilium-safe), UFW
  (default deny; node and pod networks trusted; SSH and API only from `admin_cidrs`)
- `loadbalancer`: HAProxy TCP passthrough to all API servers, keepalived VIP with an HAProxy health check
- `containerd`, `kubernetes`: modules, sysctls, systemd cgroups, pkgs.k8s.io packages pinned with `hold`
- `kubeadm_init`: `kubeadm init` with `controlPlaneEndpoint` = VIP, kube-proxy skipped
- `helm`, `cilium`: Cilium with kube-proxy replacement, VXLAN, BPF masquerade, Hubble relay + UI
- `kubeadm_join`: control planes join one at a time with fresh certificate keys, then the workers join
- `addons`: csi-driver-nfs and a default `nfs-csi` StorageClass, metrics-server, kubeconfig fetched to `./kubeconfig`
- `etcd_backup`: daily systemd timer on every control plane runs an etcd snapshot and a PKI tarball, with 7-day retention

## Prerequisites

- Workstation: `packer` ≥ 1.10, `terraform` ≥ 1.6 (or OpenTofu), `ansible-core` ≥ 2.16, an SSH keypair
- Proxmox VE 8.x with:
  - The Ubuntu 24.04 live-server ISO uploaded to ISO storage
  - API tokens for Packer and Terraform. A quick option is `PVEAdmin` on `/` with privilege separation off. Tighten this later.
  - A free VM ID `9000` (template), IDs 701–703, and 192.168.5.241–.244 outside the DHCP range
- An NFS export reachable from the VMs. This setup uses `192.168.1.250:/sdata/nfs` (NFS v4.1).
  VMs on `vmbr0` reach it through the Proxmox host's NAT, so the export must allow the host's
  LAN address (192.168.1.0/24) and must not squash root:
  ```
  # /etc/exports on 192.168.1.250
  /sdata/nfs 192.168.1.0/24(rw,sync,no_subtree_check,no_root_squash) 192.168.5.0/24(rw,sync,no_subtree_check,no_root_squash)
  ```

## Usage

### 1. Configure with the wizard

```bash
./setup.sh            # or: make setup
./setup.sh --dry-run  # preview the generated files, change nothing
```

Runs on **macOS, Ubuntu/Debian and RHEL/Rocky/Fedora**. Tested on macOS with its built-in bash 3.2,
Ubuntu 24.04 (gawk and mawk), Debian 13 and RHEL 9.9 (UBI 9). It needs `bash` ≥ 3.2, `curl`, and `jq` *or*
`python3`. When building a template with Packer it also needs an OpenSSL that supports `passwd -6`
(for the build user's password hash):

| OS | Install |
|---|---|
| macOS | `brew install jq openssl@3` (the system LibreSSL can't make SHA-512 hashes) |
| Ubuntu / Debian | `sudo apt-get install -y curl jq openssl` |
| RHEL / Rocky / Fedora | `sudo dnf install -y curl jq openssl` |

If something is missing, the script prints the install command for your OS.

It asks for:

- **Proxmox access**: host, port, and an admin login (e.g. `root@pam`). The password is used
  only for this run and never saved. With it, the wizard auto-detects nodes, storage, bridges,
  ISOs, free VM IDs and host capacity, and creates the API tokens `packer@pve!packer` and
  `terraform@pve!terraform` with least-privilege roles. Without a login, you can type the
  names and existing tokens in yourself.
- **Template**: *"Build a new Ubuntu template with Packer?"*
  - **yes**: pick the Ubuntu ISO (listed from your ISO storage, checksum fetched automatically),
    the template ID and name, and where Packer runs.
  - **no**: pick an **existing template by ID or name** from the list of templates on the cluster.
    The wizard reads its node, boot disk slot and disk size, and skips all Packer questions, the Packer
    token and the Packer credentials file. Without the admin login, enter the template ID,
    its node, boot disk slot and size yourself.
- **Topology**: number of control planes (odd), workers and dedicated load balancers.
  - 0 load balancers: HAProxy and keepalived run on the control planes, API on `VIP:8443`.
  - 0 workers: the control planes also run workloads.
- **Sizing** per role, **name prefixes** and the **first VM ID**. IDs are consecutive and
  checked against VMs already on Proxmox.
- **Network**: gateway, prefix, DNS, the API virtual IP and the first VM IP. IPs are
  consecutive and checked against the subnet, gateway and VIP.
- **SSH key**, **NFS server and export**, and **where Packer runs** (the Proxmox host or this machine,
  only asked when building a template).

It writes `terraform/terraform.tfvars` and, when building a template, `packer/credentials.auto.pkrvars.hcl`
(both mode 600, git-ignored). It also updates the network, VIP and NFS keys in `ansible/inventory/group_vars/all.yml`.
Previous versions are kept as `*.bak.<timestamp>`.

> If Terraform already manages VMs, changing names, IDs or IPs replaces those VMs.
> Always read `terraform plan` before you apply.

### 2. Build

```bash
make template   # Packer -> Ubuntu template. Skip this when using an existing template
make infra      # Terraform -> VMs + Ansible inventory
make cluster    # Ansible -> hardened HA Kubernetes

export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
kubectl -n kube-system exec ds/cilium -- cilium status --brief
```

Re-running `make cluster` is safe. Initialised or joined nodes are skipped, and
Helm releases are upgraded in place.

### Using an existing template

Packer is optional. Answer **no** to *"Build a new Ubuntu template with Packer?"* in `./setup.sh`
and choose a template by ID or name, then run only `make infra` and `make cluster`.

The template must have:

| Requirement | Why |
|---|---|
| Ubuntu 22.04/24.04 (or Debian) | The Ansible roles use `apt` and Ubuntu package names |
| `cloud-init` | Terraform injects the IP, DNS, user and SSH key through a cloud-init drive |
| `qemu-guest-agent` installed | Terraform waits for the agent to report the VM's IP. Without it, `apply` hangs. |
| A boot disk no larger than the VM disks | Clones can grow a disk but never shrink it. The wizard enforces this. |

An Ubuntu cloud image works once `qemu-guest-agent` is added. For example, on the Proxmox host:

```bash
virt-customize -a noble-server-cloudimg-amd64.img --install qemu-guest-agent   # package: libguestfs-tools
qm create 9001 --name ubuntu-2404-cloud --memory 2048 --net0 virtio,bridge=vmbr0 --agent 1
qm importdisk 9001 noble-server-cloudimg-amd64.img local-lvm
qm set 9001 --scsihw virtio-scsi-single --scsi0 local-lvm:vm-9001-disk-0 --boot order=scsi0 --serial0 socket --vga serial0
qm template 9001
```

The wizard records the template's boot disk slot as `disk_interface` in `terraform.tfvars`.
That is `scsi0` for the Packer template, but some imported images use `virtio0`. Terraform then
resizes that disk instead of adding a second, empty one.

## Keep these in sync

| Setting | Where |
|---|---|
| VM IPs / gateway | `terraform/terraform.tfvars` |
| `node_cidr`, `api_vip` (unused IP in the same subnet) | `ansible/inventory/group_vars/all.yml` |
| SSH user | Packer `ssh_username` = Terraform `ssh_username` |
| Template | Packer `template_vm_id` = Terraform `template_vm_id`, or an existing template's ID (and its `disk_interface`) |

## Notes and choices

- **Spread VMs across Proxmox nodes** (`node` per VM in `vms`) for real HA. Cloning
  across nodes needs the template on shared storage, or one template per node.
- **Versions** are pinned in `group_vars/all.yml` (`kubernetes_minor`, `cilium_version`,
  `csi_driver_nfs_version`, `metrics_server_version`, `helm_version`). Check for newer releases before the first run.
- metrics-server uses `--kubelet-insecure-tls`, because kubelet serving certs are self-signed.
  For signed certs, enable `serverTLSBootstrap` and run a CSR approver.
- Hubble UI: `kubectl -n kube-system port-forward svc/hubble-ui 12000:80`.
- Restore etcd from `/var/backups/etcd/*.db` with `etcdutl snapshot restore`. See the kubeadm docs on recovering a control plane.
- Upgrades: bump `kubernetes_minor`, then follow `kubeadm upgrade` one node at a time.
  The packages are held, so unattended-upgrades never touch them.

## Linting and CI

Every pull request and push to `master` runs [.github/workflows/ci.yml](.github/workflows/ci.yml):
ShellCheck and shfmt, `terraform fmt`/`validate`, `packer fmt`/`validate`, and ansible-lint plus a
playbook syntax check. None of it needs Proxmox access or secrets. Run the same checks locally:

```bash
python3 -m venv .venv && . .venv/bin/activate
make lint-tools   # pinned shellcheck, shfmt and ansible-lint
make lint         # or one of: lint-shell, lint-terraform, lint-packer, lint-ansible
```

Terraform and Packer must already be installed. To fix shell formatting: `shfmt -i 2 -ci -w setup.sh packer/scripts/*.sh`.
