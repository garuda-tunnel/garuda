# mini-site / infra

This Terragrunt unit provisions infrastructure and exports the connection facts
that the `garuda/` unit consumes: a hub VM on Proxmox VE (and, optionally, an
idle test-client VM), edge VMs on GCP or Yandex Cloud, **one k3s cluster over a
WireGuard + OSPF host mesh**
with the [infra.k3s collection](https://github.com/garuda-tunnel/k3s-bootstrap)
and the [infra.wgmesh collection](https://github.com/garuda-tunnel/wgmesh)
(hub = k3s server, edges = agents), and the stand's Cloudflare DNS records.

The composition is the one proven on the local stand
(`examples/local-stand/infra`): per node `infra.k3s.host` →
`infra.wgmesh.mesh` → `infra.k3s.k3s`, the hub first, then every edge joining
the hub over the mesh. There is no "one cluster per node" mode any more: two
clusters are two terraform roots.

## Responsibilities

- Provision the hub VM on Proxmox (`bpg/proxmox`, native cloud-init
  `initialization` only — no snippets, no custom user-data; there is no SSH to
  the node), and the optional test-client VM beside it (see "Test client"
  below). The Ubuntu cloud image is a one-time stand preparation outside
  Terraform; pass its volid as `proxmox.image_file_id`.
- Provision the edge VMs on GCP (`modules/gcp_compute_host`) or on Yandex
  Cloud (`modules/yc_compute_host`), chosen per edge by `edges[*].cloud`. An
  edge's public IP accepts from the internet only SSH (TCP 22), its WireGuard
  port for every other node (UDP, from `host_mesh.wg_base_port`) and ICMP; see
  "Edge exposure" below.
- Prepare every node with `module.k3s_host` (ansible-role v1.0.1, infra.k3s
  v1.0.1): the hub additionally installs `qemu-guest-agent` (the cloud image
  ships none). Host keys are trust-on-first-use: a `terraform_data` per host
  runs `ssh-keyscan` into `var.known_hosts_file` (bounded retry, then a clear
  failure). The runner has no outputs or destroy action. The step authorizes
  the stand key and every `operator_ssh_keys` entry (its `username:` prefix
  stripped) for user `garuda` on the hub and every edge, so an operator SSHes
  into any node with `garuda@<host>` and their own key; a changed key list is
  applied on the next apply without recreating VMs, and a key removed from
  the list stays on the nodes (the role only adds).
- With `proxmox.hub.data_disk_gb` set: give the hub a second, backed-up disk
  and mount the k3s data directory on it with `module.k3s_data_disk`
  (`infra.k3s.data_disk`) between the host step and the mesh (see below).
- Bring up the host mesh with `module.wgmesh` (infra.wgmesh): every node gets
  `mesh0` with its `mesh_address` and one WireGuard link per other node,
  dialling its public address (the hub's Proxmox address, the edges' public
  IPv4 — whatever their cloud); host OSPF routes around a blocked direct path
  through a third node. See "Host mesh" below.
- Install k3s in two steps: `module.k3s_hub["hub"]` (`initial` server,
  `readiness = "registered"` — no CNI yet) then `module.k3s_agent[<edge>]` per
  edge (`agent`, `head = "hub"`, joining the hub's mesh address). The split
  keeps an agent's preflight from reaching the hub before it is initialised.
  The hub serves the API on its FQDN, its public and its mesh address
  (`tls-san`); `flannel-backend = "none"` until the garuda unit installs
  Kube-OVN. The managed node firewall trusts `cluster_cidrs`, the Kube-OVN join
  CIDR `100.64.0.0/16` and the mesh subnet.
- Register DNS records for the hub and the edges via the
  `cloudflare_*` outputs — both under `var.base_domain`; optionally the
  Firezone portal CNAME (`firezone_fqdn`, any name inside the Cloudflare
  zone, see below).
- Bootstrap RouterOS tunnel parameters (gated by `routeros_enabled`).

## Outputs consumed by garuda/

| Output                  | Type                    | Used by                                       |
|-------------------------|-------------------------|-----------------------------------------------|
| `connection_data_hub`   | `connection_data` object | not read by `garuda/` (its input of that name is optional and unread; tunstrap connects to the one cluster through the hub by its own config): operator SSH into the hub node |
| `connection_data_edges` | map of `connection_data` | not read by `garuda/` (the edges are k3s agents of the one cluster): operator SSH into an edge node, `tofu output -json connection_data_edges` |
| `connection_data_client`| `connection_data` object or `null` | test client (`user = "ubuntu"`; the client is not bootstrapped); `null` when `proxmox.client` is not set |
| `mesh`                  | mesh object             | `garuda/`'s `infra_mesh`: checked against its `one_cluster` inputs |
| `cloudflare_hub`        | DNS record object       | `garuda/`'s `cloudflare_hub` (hub DNS facts)  |
| `cloudflare_edges`      | map of DNS record objects | edge DNS facts (not read by `garuda/`)      |
| `cloudflare_portal`     | DNS record object or `null` | the Firezone portal CNAME when `firezone_fqdn` is set (not read by `garuda/`; informational) |
| `routeros`              | RouterOS bootstrap object (null when `routeros_enabled = false`) | `wireguard/routeros` module |

All `connection_data_*` bundles carry the stand private key **by path**
(`ssh_private_key_file`); `ssh_private_key` is always null — no key content
crosses the unit boundary (C7).

`mesh` is the same contract as `examples/local-stand/infra`:
`{ interface, mtu, wg_port_block = [first, last], subnet, hub_ip, nodes = {
<name> = { address, underlay_ip, underlay_interface } } }`, one `nodes` entry per cluster node
(`hub` and every edge slug). `underlay_interface` follows the cloud: `eth0`
on the Proxmox hub, `ens4` on a GCP edge, `eth0` on a YC edge.

## Proxmox CPU model

`proxmox.hub.cpu_type` and `proxmox.client.cpu_type` default to `"host"`:
these VMs are pinned to their Proxmox node, and `qemu64` lacks CPU instructions
that current runtime images (such as ipt-server with DuckDB) need. When
overriding the model, choose one that exposes the instructions your workloads
require. Changing the model updates the VM in place and causes one reboot
through the Proxmox provider's default `reboot_after_update` behavior. Schedule
the hub reboot as downtime and do not apply a plan that replaces the VM.

## Test client (`proxmox.client`, optional)

The test client is an idle, egress-only VM on the Proxmox node: no firewall
rules, no NAT, sshd with key-only login as its only listener, not bootstrapped
with k3s. It exists so an operator can check the site from the inside as a
plain user. **A production site has no test client**: leave `client` out of
`proxmox` (or set it to `null`).

```yaml
proxmox:
  client:            # optional: omit (or null) for a site without a test client
    address: 203.0.113.185
    cores: 1
    memory_mb: 2048
    disk_gb: 20
```

Without a client the unit plans no client VM, no `terraform_data.known_hosts["client"]`
keyscan entry and `connection_data_client = null`. The hub and the edges lose
nothing: their keyscan entries, host step and connection bundles are unchanged.

**Upgrading a site that has the client** (every site created before the input
became optional): keep `proxmox.client` set as before. The resource address
changed to `proxmox_virtual_environment_vm.client[0]`; a `moved` block adopts
the existing VM at the new address (its keyscan entry keeps its address), so the
plan holds no create or destroy for them. Check the plan before applying: it must not list
`client[0]` under "must be replaced".

**Removing the client from a site** (`client = null` or omitted against a state
that holds one) destroys the VM and its keyscan entry on purpose — nothing
else. Do it in a quiet moment and read the plan: exactly two resources go.

## Edge clouds

Every entry of `edges` is built on one cloud, chosen by `cloud`:

- `cloud = "gcp"` (the default — existing GCP-only sites keep working):
  `machine_type`, `region` and `zone` are required; `gcp` and
  `gcp_credentials_json` must be set. Changing `machine_type` stops and
  starts the edge (a reboot; the static address and the boot disk stay).
  Shared-core types (`e2-micro`, `e2-small`, `e2-medium`) sustain only part
  of a vCPU and limit the mesh's WireGuard crypto.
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

## Host mesh

The k3s cluster runs on a host mesh: every node has a dummy `mesh0` with its
mesh address /32 (also its k3s node IP), and one kernel WireGuard link
`wg-<peer>` per other node. Host OSPF (FRR) routes the node addresses over the
links. It is shaped by these assumptions:

- Nodes are replaced, not repaired: roles converge and never uninstall, so a
  leftover goes with a reinstall or one manual command (below).
- Every node has a public address, so every pair gets a direct link; nodes
  behind NAT are a later change.
- A site is one cluster; client traffic transits the nodes, so a packet on a
  link proves nothing about its sender and OSPF is MD5-authenticated.
- The site's secrets live in its tofu state, which the site repo encrypts.
- The mesh is only the cluster's underlay: it routes node /32s, never user
  routes (those belong to the in-cluster OSPF).
- The real failure is a blocked path between countries, not a dead node:
  transit takes seconds, and the data plane is the kernel's, not a process.
- Mesh changes are rare and planned, in a maintenance window under
  [AR-0001](../../../docs/decisions/AR-0001-host-mesh-maintenance.md): user
  traffic off the site before the change; before it returns, every node has
  the `unreachable` route for the mesh subnet and reaches every peer address
  through the mesh.

What that gives:

| Topic | How |
|---|---|
| Links | One point-to-point WireGuard interface per peer, `allowed-ips 0.0.0.0/0`; networkd installs no route for it, OSPF decides. Unnumbered: every link carries the node /32. |
| Routing | OSPF area 0, point-to-point, hello 1 s / dead 4 s, `mesh0` passive, MD5 key 1 on every link, no redistribution: only node /32s. Routes carry `src` = the node address (Geneve leaves from it). `mesh0` holds `unreachable <subnet>`, so a missing route fails locally. |
| Host settings | The host step sets `net.ipv4.ip_forward = 1` (transit) and `net.ipv4.conf.all.rp_filter = 0`; the collection relaxes only its links. |
| Keys | `wireguard_asymmetric_key` per node and a 16-character `random_password` for OSPF, in state; written `0600` under `host_mesh.key_dir` for the collection, which writes them only into the netplan file (`0600`) and `frr.conf` (`frr:frr 0640`). Rotate with `-replace`, as a planned mesh change under AR-0001: a node's links (its WireGuard key) or every adjacency (the one OSPF key) are down until every node is applied. |
| MTU | `host_mesh.underlay_mtu` (default 1500, the internet path between the nodes) is the site's one MTU input; it must not exceed any edge cloud's NIC MTU (GCP 1460, YC 1500): the plan fails instead of lowering it, since that changes every MTU of a running site (runbook §2). `mesh0` and every link get it minus WireGuard's 60 (`mesh.mtu`: 1440, or 1400 at 1460). The mesh role then checks, after configuring a node, that the underlay carries `mesh.mtu + 60` bytes with DF to every peer and fails naming the link (a peer that answers no ping only gets a warning). |
| Underlay queue | The collection sets the underlay NIC's transmit queue to 10000 (now and at every boot, by a udev rule): WireGuard hands encrypted packets to the NIC in bursts that overflow the default 1000. |

### Ports

On node A the link to node B listens on `wg_base_port + last octet of B`; A
dials B's public address at B's port for A. Adding a node never changes an
existing link. Example with the default `wg_base_port = 52000`:

| Node (mesh address) | Listens for hub (.10) | for edge .11 | for edge .12 |
|---|---|---|---|
| hub (10.200.0.10) | — | 52011 | 52012 |
| edge (10.200.0.11) | 52010 | — | 52012 |
| edge (10.200.0.12) | 52010 | 52011 | — |

The UDP block `[wg_base_port, wg_base_port + 255]` is the perimeter contract
(output `mesh.wg_port_block`). The plan refuses a block containing Firezone's
51620 or the overlay ports 6081/8472 (the node firewall accepts those only
from trusted node CIDRs) here and, in `garuda/`, one containing `hub_ros.listen_port`. Every
cloud edge opens its own ports (below); the site's upstream filter in front
of the Proxmox hub must pass UDP `wg_base_port + last octet` of every edge to
the hub.

### Inputs

- `host_mesh` (required): `hub_mesh_address` (the hub on the mesh — the agents
  join the API there), `subnet`, and `key_dir`, a stable **absolute
  controller directory** for the key files (outside the terragrunt cache, so a
  fresh cache does not recreate them). `interface` (`mesh0`), `underlay_mtu`
  (`1500`, 1460 to 1500, at most every edge cloud's NIC MTU: 1460 with a GCP
  edge) and `wg_base_port`
  (`52000`) have defaults.
- `edges[*].mesh_address` (required): the node's address on the mesh — also its
  k3s node IP and name (the edge slug). Addresses are explicit inputs, never
  derived: adding or removing an edge never shifts another node's address
  (OVN remembers the Node IP). They must be inside `host_mesh.subnet`, unique,
  differ from the hub's, and have unique last octets (they select the ports);
  a violation fails the plan.
- Edge keys match `^[a-z][a-z0-9]{0,11}$`: the link to a node is `wg-<key>`,
  and an interface name has at most 15 characters.

### State encryption

A site root must encrypt its tofu state: the mesh private keys and the OSPF
key live there, like the hub-ros keys.

### Removing a node

The collection never deletes a link, and FRR cannot drop the OSPF interface of
a link that is still up. Right before the apply that removes the node, run
`ip link delete wg-<node>` on every remaining node; otherwise that apply fails
on them. After such a failed apply, delete the links, run
`systemctl restart frr` on those nodes (the failed reload leaves FRR's
configuration locked) and apply again.

### Upgrading a site from EasyTier

The site is down from the first command below until the apply is done, so
follow [AR-0001](../../../docs/decisions/AR-0001-host-mesh-maintenance.md):
user traffic off the site first; before it returns, check the `unreachable`
route and peer reachability on every node.

1. Repin both units and set `host_mesh.key_dir`; drop `host_mesh.port` and
   `host_mesh.network_secret_file`, and `port` from `garuda/`'s `infra_mesh`
   (now `wg_port_block`).
2. On the site's upstream filter in front of the Proxmox hub, open UDP
   `wg_base_port + last octet` of every edge to the hub (see "Ports") and close
   the old EasyTier port. Without it, handshakes the edges start are dropped.
3. Read the infra plan. Expected: the key resources and files, the `wgmesh`
   module, reruns of the ansible steps, and the edge firewall rules (UDP
   ports in, the old mesh port out). No VM, disk or address change; anything
   else, stop.
4. On every node, as root (safe to re-run):

   ```sh
   systemctl disable --now easytier.service
   rm -f /etc/systemd/system/easytier.service /etc/systemd/system/*.d/*easytier*
   rm -rf /etc/easytier /usr/local/lib/easytier /var/cache/easytier
   nft list table inet easytier_guard >/dev/null 2>&1 && nft delete table inet easytier_guard
   systemctl daemon-reload
   sed -i '/^net\.core\.[rw]mem_default/d' /etc/sysctl.d/90-k3s-bootstrap.conf
   ```

   Then set `net.core.rmem_default` and `net.core.wmem_default` back to the
   kernel default with `sysctl -w` (read the value on a freshly installed
   node with `sysctl net.core.rmem_default`), so the node matches a new one.
5. Apply. If the cluster does not converge, reinstall the site.

## Edge exposure

A cloud edge (`gcp.tf`, `yc.tf`) is an internet-facing k3s agent. Its firewall
(GCP) or security group (YC) accepts from `0.0.0.0/0` exactly:

| Rule | Why |
|---|---|
| TCP 22 | The operator (`garuda@<public IP>`) and the controller: the k3s-bootstrap host step, the mesh and the k3s plays connect to the public IP (`connection_data_edges`). |
| UDP `wg_base_port + last octet` of every other node | The edge's WireGuard link to that node (see "Host mesh"). |
| ICMP | PMTU discovery (the mesh MTU is below the underlay's) and diagnostics. |

Nothing else: the portal, Firezone's WireGuard listener and the ServiceLB
pods run on the hub only (`mini-site/garuda`), the per-edge border-routers
only egress, and Kube-OVN's Geneve runs on the mesh, not on the public NIC.
The edges therefore use `default_ingress = false` plus `ingress_ports`
(`mesh.tf::local.edge_ingress_ports`); `default_ingress` would add TCP 80/443
and **all of UDP 0-65535** from the internet. Until v2.1.3 the edges used it;
applying this unit on such a site updates the firewall / security group rules
in place — no VM or address is recreated (`tests/infra.tftest.hcl`,
`edge_ingress_is_ssh_mesh_and_icmp_only`).

Output `mesh.mtu` (the underlay minus WireGuard's 60) is the only MTU
`garuda/` reads: the pod MTU is `mesh.mtu − 60` and `mtu_policy.site_mtu`
`pod_mtu − 60`; `garuda/` requires `mesh.mtu >= 1400` so the clients keep
1280 (see the [MTU/MSS runbook](../../../docs/operations/operator-runbook-mtu-mss-clamping.md)).

## Firezone portal name (`firezone_fqdn`)

By default the Firezone portal is served on the hub FQDN
(`hub_fqdn_prefix.base_domain`), the same record as the k3s API and the
hub-ros WireGuard endpoint. To serve it on its own name, set the same
`firezone_fqdn` in **both** units (one flat inputs YAML, one key):

```yaml
firezone_fqdn: vpn.example.net
```

- The name must lie inside the Cloudflare zone `cloudflare.zone_name` —
  the zone itself or a name below it; a name outside it, or one equal to an
  edge FQDN (`<edges[*].fqdn_prefix>.<base_domain>`, an A record this unit
  owns), fails the plan (this unit owns no records elsewhere).
- This unit creates `cloudflare_record.portal`: an **unproxied CNAME** to the
  hub record with **TTL 60**, so a cutover to the hub address is one record
  change that propagates within a minute.
- A `firezone_fqdn` equal to the hub FQDN plans no record (a CNAME to itself
  is a loop); the output `cloudflare_portal` is then `null`, as with the
  input unset.
- The `garuda/` unit takes the same value: Firezone serves the portal on it
  (`EXTERNAL_URL`, HTTPRoute host) and the platform Gateway issues its
  certificate for it.

**WireGuard clients dial this name.** Firezone builds every client config's
`Endpoint` as `<host of EXTERNAL_URL>:<WIREGUARD_PORT>` — the portal name —
and on first boot it stores that value as the default client endpoint in its
database (Settings → Client Defaults → Endpoint; the chart sets no
`DEFAULT_CLIENT_ENDPOINT` env override, so the database value is what is
served). Devices use that default unless one was given an endpoint of its
own (`use_default_endpoint`, on by default). So with `firezone_fqdn` set,
clients hand out the portal name, which is why the CNAME must stay
**unproxied**: the handshake has to reach the hub address, never
Cloudflare's edge. Without `firezone_fqdn` the same holds for the hub FQDN.

Consequences on a live site:

- **Renaming `firezone_fqdn` changes neither the client configs already
  issued nor the endpoint Firezone stored.** They keep dialling the old name
  until each client is re-imported, and the stored default must be updated
  in Firezone (Settings → Client Defaults → Endpoint) for new configs to get the new
  name. Keep the old DNS record until every client has moved — see the
  cutover procedure below.
- **A site migrated by restoring an old Firezone database keeps the old
  endpoint**: the stored value comes from the donor's `EXTERNAL_URL` host,
  not from this unit's input. Update it in Firezone after the restore.
- **Firezone's OIDC redirect URI follows the portal name.** The firezone
  chart's `oidc-reconcile` sidecar stores
  `https://<portal name>/auth/oidc/google/callback` in the provider config
  (Firezone would otherwise derive the same path with a trailing slash from
  its own `EXTERNAL_URL`). Every portal name a site uses — the staging name
  and the final one — must be an authorised redirect URI of the Google OIDC
  client, or the sign-in fails on that name. Add the final URI before the
  cutover apply and keep the staging one until the rollback window closes.

**Changing `firezone_fqdn` on a live site** replaces the portal record (`name`
and `type` force a new record in the cloudflare provider: delete, then
create — a short DNS gap) and reissues the certificate (the Gateway listener
hostname changes), so expect a brief portal outage. WireGuard clients are
not affected by the apply itself — they dial the name Firezone gave them,
which is why the old record must survive the rename (above). The record
itself is only ever adopted or retargeted — see the cutover procedure below
before the first apply that sets it on a site whose final name already
exists.

### Cutover to an existing portal record

The final portal name usually already exists in Cloudflare — created by
hand, by the site's previous stack, or kept from an earlier staging name.
Two rules make the adoption safe:

- **Never two stacks owning one record.** The donor stack must forget the
  record first; otherwise both apply it.
- **One Terraform address, one object.** An `import` block only fills an
  address that is *empty* in state. OpenTofu 1.13 does not refuse an import
  onto an address that already holds an instance: the block is silently
  ignored and the plan updates the instance already in state toward the new
  configuration — i.e. it would retarget your **staging** record and never
  touch the final one. Hence step 2 below.

Starting point: the site runs with a staging `firezone_fqdn`, so
`cloudflare_record.portal[0]` holds the staging record in this unit's
state; the final name is owned elsewhere.

1. **Donor stack:** `tofu state rm 'cloudflare_record.<its address>'` (or
   the equivalent in that stack). Nothing changes in Cloudflare.
2. **This unit:** `tofu state rm 'cloudflare_record.portal[0]'`. The staging
   record stays in Cloudflare, owned by nobody: that is wanted, the clients
   still dial it (see "WireGuard clients dial this name"). Delete it only
   after every client config has been re-imported with the final endpoint
   and Firezone's stored default client endpoint has been updated (Settings
   → Client Defaults → Endpoint).
3. In `cloudflare.tf`, next to the resource, for one apply:

   ```hcl
   import {
     to = cloudflare_record.portal[0]
     # Cloudflare record id: dashboard, or
     # `curl .../zones/<zone_id>/dns_records?name=vpn.example.net`
     id = "<zone_id>/<record_id>"
   }
   ```

   and set `firezone_fqdn: vpn.example.net` in the inputs YAML.
4. `terragrunt apply` (both units: `garuda/` reissues the certificate for the
   new name). Remove the `import` block afterwards — leaving it in place is
   harmless (`No changes`) but there is no reason to keep it.
5. In Firezone: Settings → Client Defaults, field Endpoint → set it
   to `vpn.example.net:<WIREGUARD_PORT>`, then re-import the client configs.
   `https://vpn.example.net/auth/oidc/google/callback` must already be an
   authorised redirect URI of the Google OIDC client (added before step 4).

**What the apply does to the adopted record** depends on what it is:

- Already a **CNAME of the same name**: updated in place to the target, TTL
  60 and unproxied (`content`, `ttl`, `proxied` are in-place updates).
- Any other type (**A**, **AAAA**, **TXT**…): `type` forces replacement —
  delete, then create. A short DNS gap on the portal name; WireGuard clients
  dialling this name cannot connect for that minute. Retarget it to a CNAME
  out of band first if the gap is not acceptable.

**Rollback** (the final name did not work; back to the staging name), each
step in this order:

1. **This unit:** `tofu state rm 'cloudflare_record.portal[0]'` — the final
   record leaves this state (it stays in Cloudflare, untouched).
2. **Donor stack:** put the final record back under its original address
   with its own one-apply `import` block (`id = "<zone_id>/<record_id>"`,
   the same id as in step 3 above), then remove the block. Until this is
   done the record is owned by nobody — do not leave it so.
3. **This unit:** restore `firezone_fqdn: <staging name>` in the inputs
   YAML and apply both units. `cloudflare_record.portal[0]` is created anew
   unless the staging record still exists in Cloudflare (step 2 of the
   cutover left it there): then import it the same way (`import` block,
   one apply) so the staging name is never deleted and recreated.
4. In Firezone set the default client endpoint back to the staging name and
   re-import the client configs that were moved to the final name.

## Hub data disk (`proxmox.hub.data_disk_gb`)

A production hub keeps the CloudNativePG database on this disk: k3s's
local-path provisioner stores the cluster's volumes under
`/var/lib/rancher/k3s/storage`, so whatever holds `/var/lib/rancher/k3s`
holds the database. Without the input everything stays on the boot disk
(`scsi0`). Both disks are included in the Proxmox backup (the provider's
`backup` defaults to true and vzdump backs up the whole VM); the data disk
sets `backup = true` explicitly.

```yaml
proxmox:
  hub:
    data_disk_gb: 50   # optional, integer GiB >= 1
    protection: true   # required with data_disk_gb; optional otherwise (default false)
```

With `data_disk_gb` set:

- The hub VM gets a second disk: `virtio1`, **serial `garuda-data`**, on the
  same datastore as the boot disk, `backup = true` so the Proxmox backup job
  of that datastore includes it. The Proxmox backup (vzdump) captures the disk
  as part of the VM; there is no file-level or database-level backup here —
  a restore is a VM restore. Schedule the backup job on the Proxmox side.
- `module.k3s_data_disk["hub"]` runs `infra.k3s.data_disk` on the hub only:
  it formats the **empty** disk ext4 and mounts it by UUID at
  `/var/lib/rancher/k3s` (fstab `nofail`, 30 s device wait) with a systemd
  drop-in that makes the k3s units wait for the mount. The device is addressed
  by the serial, `/dev/disk/by-id/virtio-garuda-data` — a virtio device name
  (`vdb`) depends on enumeration order. The step runs after
  `module.k3s_host` and before `module.wgmesh` and, directly,
  `module.k3s_hub`, so k3s never starts on the root disk's empty directory.
- The role **never overwrites**: a disk with a filesystem or a partition
  table is left as is (an existing ext4 of the right type is mounted), and an
  unmounted, non-empty `/var/lib/rancher/k3s` makes the play fail instead of
  hiding data under the mount. Moving existing data onto the disk is the
  operator's job.

**The disk dies with the VM.** The data disk is a `disk` block of the hub
VM resource, not a standalone volume. Any plan that **replaces** the hub VM
(a changed `name`, `node_name`, boot disk import, …), a **destroy** of the
unit, or **unsetting `data_disk_gb`** deletes the data disk together with
the database on it: the provider's default
`delete_unreferenced_disks_on_destroy = true` removes it, and on the next
apply the role finds a fresh empty disk and formats it. **The only recovery
is the Proxmox backup** of the VM. For that reason a data disk requires
`protection = true` — the plan refuses `data_disk_gb` without it.

**Grow-only.** Raising `data_disk_gb` resizes the disk in place (the hub VM
is updated, not replaced — the data disk step is bound to the VM, not to its
size, so it does not re-run). The role does not grow the filesystem on a
re-run: after the apply, run `resize2fs /dev/disk/by-id/virtio-garuda-data`
on the hub (ext4 online; the filesystem spans the whole device, no partition
to grow). Lowering `data_disk_gb` fails at the provider: Proxmox cannot
shrink a disk. Take a Proxmox backup before the first apply that sets the
input on a running hub.

**Enabling it on a running hub.** The hub already has data under
`/var/lib/rancher/k3s` (k3s state, local-path volumes), so the data disk
play would refuse the non-empty mount point. Stop k3s on the hub, move the
directory aside, apply, then move the data back under the mount and restart
k3s. Plan a maintenance window: the cluster API is on the hub.

**Protection (`proxmox.hub.protection`).** Sets the Proxmox VM protection
flag: the UI and API refuse to remove the VM or delete its disks while it
is set. Optional (default `false`) for a hub without a data disk — set it
on any hub that must not be lost to a stray click; **required `true` with
`data_disk_gb`**.

What the flag really does on a bad plan — read this before trusting it:

- **A replacing or destroying apply first hard-stops the hub, then fails.**
  The hub VM is `stop_on_destroy = true`, and the provider stops a VM
  before it deletes it (bpg/proxmox `vmDelete`: stop, then `DeleteVM`). The
  stop succeeds; the delete is what Proxmox refuses. So the data survives,
  but **the service is down** — the whole site (k3s API, Firezone,
  ipt-server) until someone runs `qm start <vmid>` on the Proxmox node, and
  the failed apply leaves the hub stopped and still in state.
- **Never apply such a plan.** The flag is the last line of defence, not
  the procedure. A hub VM showing `must be replaced` with a data disk
  configured is exactly the plan to cancel and read again.
- **Clearing the flag is a Proxmox UI/API action.** With `data_disk_gb` set
  the plan refuses `protection = false` (the validation below), so the only
  way to lift it is the Proxmox UI (VM → Options → Protection) or
  `qm set <vmid> --protection 0`. Do that only for a deliberate replace,
  destroy or removal of the data disk — **take a Proxmox backup first** —
  and expect the next plan to show the flag as drift until the disk is
  gone or the flag is set back in the inputs.

## RouterOS bootstrap (`routeros_enabled`)

`routeros-bootstrap.tf` is for a **fresh** RouterOS: it creates the
interface list `LAN` and sets its DNS servers —
primitives a site's previous stack may already have shaped differently.
**A site whose RouterOS already exists (a migration) must not run it**:
this unit has no import for those two objects, so on an existing router
the plan either fights over the `LAN` list (already present, with its own
members and comment) or fails, and `routeros_ip_dns` overwrites the
router's resolvers with the two above.

Both units read the same `routeros_enabled` key, and `garuda/` needs it
`true` to deploy the hub-ros tunnel, so the flag cannot simply be set
`false` in the shared inputs. Override it **for the infra unit only** in
the site's `infra/terragrunt.hcl` — the committed one only sets
`sources_prefix`; the site wrapper adds the flag to the same `inputs`
block, next to how it already passes its inputs YAML:

```hcl
# infra/terragrunt.hcl of the site wrapper
inputs = {
  sources_prefix    = get_env("SOURCES_PREFIX", "https://github.com/garuda-tunnel")
  routeros_enabled  = false # RouterOS exists: no LAN list / DNS bootstrap
  # ...the site's inputs.tfvars.yaml, however the wrapper already passes it
}
```

With `routeros_enabled = false` this unit plans no `routeros_*` resource
and outputs `routeros = null`; the `routeros` and `routeros_password`
inputs may stay set (they are only required when the flag is true).
`garuda/` keeps `routeros_enabled = true` from the shared inputs and
deploys the tunnel against the existing device.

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
  for `client` (when the site has one) and each edge slug — to populate the new file.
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
