# mini-site / infra

This Terragrunt unit provisions infrastructure and exports the connection facts
that the `garuda/` unit consumes: a hub and an idle test-client VM on Proxmox VE,
edge VMs on GCP or Yandex Cloud, **one k3s cluster over an EasyTier host mesh**
with the [infra.k3s collection](https://github.com/garuda-tunnel/k3s-bootstrap)
and the [infra.easytier collection](https://github.com/garuda-tunnel/easytier)
(hub = k3s server, edges = agents), and the stand's Cloudflare DNS records.

The composition is the one proven on the local stand
(`examples/local-stand/infra`): per node `infra.k3s.host` →
`infra.easytier.mesh` → `infra.k3s.k3s`, the hub first, then every edge joining
the hub over the mesh. There is no "one cluster per node" mode any more: two
clusters are two terraform roots.

## Responsibilities

- Provision the hub and client VMs on Proxmox (`bpg/proxmox`, native
  cloud-init `initialization` only — no snippets, no custom user-data; there
  is no SSH to the node). The Ubuntu cloud image is a one-time stand
  preparation outside Terraform; pass its volid as `proxmox.image_file_id`.
- Provision the edge VMs on GCP (`modules/gcp_compute_host`) or on Yandex
  Cloud (`modules/yc_compute_host`), chosen per edge by `edges[*].cloud`.
- Prepare every node with `module.k3s_host` (ansible-role v1.0.1, infra.k3s
  v1.0.1): the hub additionally installs `qemu-guest-agent` (the cloud image
  ships none). Host keys are trust-on-first-use: a `terraform_data` per host
  runs `ssh-keyscan` into `var.known_hosts_file` (bounded retry, then a clear
  failure). The runner has no outputs or destroy action.
- Bring up the host mesh with `module.easytier` (infra.easytier v1.0.0): every
  node gets `mesh0` with its `mesh_address`; peers are the other nodes' public
  addresses (the hub's Proxmox address, the edges' public IPv4 — whatever
  their cloud), so every node sees every other one and EasyTier relays through
  a third node when a direct path is down.
- Install k3s in two steps: `module.k3s_hub["hub"]` (`initial` server,
  `readiness = "registered"` — no CNI yet) then `module.k3s_agent[<edge>]` per
  edge (`agent`, `head = "hub"`, joining the hub's mesh address). The split
  keeps an agent's preflight from reaching the hub before it is initialised.
  The hub serves the API on its FQDN, its public and its mesh address
  (`tls-san`); `flannel-backend = "none"` until the garuda unit installs
  Kube-OVN. The managed node firewall trusts `cluster_cidrs`, the Kube-OVN join
  CIDR `100.64.0.0/16` and the mesh subnet.
- Register DNS records for the hub and the edges via the
  `cloudflare_*` outputs — every record name lives under `var.base_domain`.
- Bootstrap RouterOS tunnel parameters (gated by `routeros_enabled`).

## Outputs consumed by garuda/

| Output                  | Type                    | Used by                                       |
|-------------------------|-------------------------|-----------------------------------------------|
| `connection_data_hub`   | `connection_data` object | not read by `garuda/` (its input of that name is optional and unread; garuda-tunnel connects to the one cluster through the hub by its own config): operator SSH into the hub node |
| `connection_data_edges` | map of `connection_data` | not read by `garuda/` (the edges are k3s agents of the one cluster): operator SSH into an edge node, `tofu output -json connection_data_edges` |
| `connection_data_client`| `connection_data` object | test client (`user = "ubuntu"`; the client is not bootstrapped) |
| `mesh`                  | mesh object             | `garuda/`'s `infra_mesh`: checked against its `one_cluster` inputs |
| `cloudflare_hub`        | DNS record object       | `garuda/`'s `cloudflare_hub` (hub DNS facts)  |
| `cloudflare_edges`      | map of DNS record objects | edge DNS facts (not read by `garuda/`)      |
| `routeros`              | RouterOS bootstrap object (null when `routeros_enabled = false`) | `wireguard/routeros` module |

All `connection_data_*` bundles carry the stand private key **by path**
(`ssh_private_key_file`); `ssh_private_key` is always null — no key content
crosses the unit boundary (C7).

`mesh` is the same contract as `examples/local-stand/infra`:
`{ interface, mtu, port, subnet, hub_ip, nodes = { <name> = { address,
underlay_ip, underlay_interface } } }`, one `nodes` entry per cluster node
(`hub` and every edge slug). `underlay_interface` follows the cloud: `eth0`
on the Proxmox hub, `ens4` on a GCP edge, `eth0` on a YC edge.

## Edge clouds

Every entry of `edges` is built on one cloud, chosen by `cloud`:

- `cloud = "gcp"` (the default — existing GCP-only sites keep working):
  `machine_type`, `region` and `zone` are required; `gcp` and
  `gcp_credentials_json` must be set.
- `cloud = "yc"`: the `yc` object is required — `zone`, `subnet_id` (an
  existing subnet of an existing YC VPC; this unit creates no network),
  `cores`, `memory_gb`, optional `core_fraction` (`100`). `var.yc`
  (`folder_id`) and `yc_service_account_key_json` must then be set; a plan
  without them fails naming the variable. `yc_image_family` defaults to
  `ubuntu-2604-lts-oslogin` (k3s-bootstrap preflight asserts 26.04; only
  `*-oslogin` families ship the guest agent that syncs the metadata SSH keys).
- `boot_disk_gb` (default `20`) and `fqdn_prefix`, `mesh_address` are shared
  by both clouds. Any other `cloud` value fails the plan.

```hcl
edges = {
  pt = { # GCP, as before
    machine_type = "e2-small"
    region       = "us-central1"
    zone         = "us-central1-a"
    fqdn_prefix  = "pt"
    mesh_address = "10.200.0.11"
  }
  ya = { # Yandex Cloud
    cloud       = "yc"
    fqdn_prefix = "ya"
    mesh_address = "10.200.0.13"
    yc = {
      zone      = "ru-central1-d"
      subnet_id = "<subnet id>"
      cores     = 2
      memory_gb = 4
    }
  }
}
```

A GCP-only site needs no YC inputs or credentials: `yc` and
`yc_service_account_key_json` stay null, every `yandex_*` resource is
filtered away and the yandex provider is configured with a non-dialling
placeholder (`token = "unused"`, the same pattern as `routeros` when
disabled).

On both clouds the public address is **caller-owned** and survives instance
replacement: `google_compute_address.edge[<slug>]` /
`yandex_vpc_address.edge[<slug>]` carry `prevent_destroy` (the YC address is
also `deletion_protection = true`, so the console and CLI refuse it too).
A YC address is zonal: it is created in the edge's `yc.zone` and the module
refuses an instance in another zone.

`yc_service_account_key_json` is the **content** of the service account key
file (JSON) — a secret, kept in SOPS like `gcp_credentials_json`; the yandex
provider takes it as `service_account_key_file`. It never enters plan or
state outputs.

## Mesh inputs

- `host_mesh` (required): `hub_mesh_address` (the hub on the mesh — the agents
  join the API there), `subnet`, and `network_secret_file`, an **absolute
  controller path** to the mesh network secret (at least 16 printable ASCII
  characters, no whitespace). The collection reads the file on the controller;
  tofu never does, so the secret enters neither plan nor state. Rotate it by
  writing a new file at a new path. `interface` (`mesh0`), `mtu` (`1380`) and
  `port` (`11010`) default to the stand's values.
- `edges[*].mesh_address` (required): the node's address on the mesh — also its
  k3s node IP and name (the edge slug). Addresses are explicit inputs, never
  derived: adding or removing an edge never shifts another node's address
  (OVN remembers the Node IP). They must be inside `host_mesh.subnet`, unique,
  and differ from the hub's; a violation fails the plan.
- Firewall for the mesh port: peers dial UDP `host_mesh.port`. GCP and YC
  edges are covered by `default_ingress` (all UDP open); on the Proxmox hub the
  collection's own guard accepts the port on the underlay interface only (it
  drops it everywhere else), so the site's upstream filter must pass
  `host_mesh.port` UDP to the hub.
- The mesh MTU leaves 1280 for pods (`pod_mtu <= mtu - 100` in garuda).

## Controller prerequisites

- OpenTofu (or Terragrunt around it)
- `uv` (ansible-role runs the collection's Ansible playbooks controller-side via
  `uv run`)
- `ssh-keyscan` (openssh-client) and `flock` (util-linux) for the
  known_hosts step

**Required operator setting:** ansible-role verifies host keys by default
but has no known_hosts input of its own — the
scanned file takes effect through the controller environment:

```bash
export ANSIBLE_SSH_ARGS="-o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o UserKnownHostsFile=/absolute/path/to/known_hosts"
```

Use the absolute `known_hosts_file` value (the terragrunt wrapper exports
this). Without it SSH falls back to `~/.ssh/known_hosts`
and every bootstrap host is unknown, so the apply fails.

## Commands

Edge addresses (GCP and YC) have `prevent_destroy`; the YC ones also have YC
`deletion_protection`. See
[GCP edge addresses](../../../docs/operations/deploy-update-destroy.md#gcp-edge-addresses)
and [YC edge addresses](../../../docs/operations/deploy-update-destroy.md#yc-edge-addresses)
before destroying.

```bash
# Plan
terragrunt plan

# Apply
terragrunt apply

# Destroy (run garuda/ destroy first)
terragrunt destroy
```

## Notes

- The Proxmox API token is never a Terraform variable: export
  `PROXMOX_VE_API_TOKEN` before running.
- Keep `known_hosts_file` at a stable path: the keyscan is triggered by host /
  host_generation changes only, so moving the file does not rescan. If you move
  it, replace the scan resources explicitly —
  `terragrunt apply -replace='terraform_data.known_hosts["hub"]'`, and the same
  for `client` and each edge slug — to populate the new file.
- `ssh_public_key_file` must exist at plan time (it is read to seed the VMs);
  keep the matching private key under umask 077 outside VCS. The runner receives
  an absolute, tilde-expanded `ssh_private_key_file`; connection outputs retain
  the caller's original path.
- `env_slug` is a mandatory input for compute modules in shared-namespace
  deployments. See [modules reference](../../../docs/reference/modules.md).
- Moving a site here from the per-node releases (`module.k3s` on every node,
  flannel `wireguard-native`) is not an in-place converge: the old bootstrap
  resources are replaced by the modules above without `moved` blocks, and the
  collection refuses to turn a node that already runs its own cluster into an
  agent of another (its preflight compares the node's cluster CA with the
  head's). Rebuild the edge VMs — or reset their k3s (`k3s-killall.sh`, remove
  `/var/lib/rancher/k3s`) — before the first apply, and check the hub's plan
  against the collection's preflight (flannel backend switch, data safety).
  Back up and expect a non-empty plan.
