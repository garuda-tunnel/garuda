# Mini-Site Reference Example

This directory is the public sanitized reference topology for Garuda. It contains
a template that operators can copy and adapt — not production credentials or real
cloud IDs.

Each unit is a plain OpenTofu root (`tofu` >= 1.10) with a `terragrunt.hcl` entry
point. The garuda component modules, their charts and images are selected by two
environment variables, identical for both units and for `init`, `plan`, `test`
and `apply`:

| Variable | Unset (public surface) | Selects |
|---|---|---|
| `SOURCES_PREFIX` | `https://github.com/garuda-tunnel` | git host of `git::${sources_prefix}/<component>.git//…` |
| `OCI_PREFIX` | `ghcr.io/garuda-tunnel` | registry namespace of `oci://<oci_prefix>/charts/<name>` and `garuda-<name>` images |

Module sources are resolved at `init`: re-run `terragrunt init` after switching
(a checkout made against another host is refused, never reused) and have a git
credential for the selected host ready first. Third-party providers/charts
are not selectable. `modules/garuda_k8s` is a reusable module
and takes `oci_prefix` without a default, so the root always forwards it.

## Units

The site is **one k3s cluster**: the Proxmox VE hub is the k3s server, the cloud
edges (GCP or Yandex Cloud) are agents joined over a WireGuard + OSPF host mesh, and
Kube-OVN runs the pod network on top of it. Two clusters are two terraform
roots. Deploy in order:

1. **`infra/`** — Provisions compute, the host mesh, k3s, DNS, and RouterOS
   bootstrap resources. Exports: `connection_data_hub` (optional for
   `garuda/`, which does not read it), `connection_data_edges`,
   `connection_data_client` (`null` without the optional test client),
   `cloudflare_hub`, `cloudflare_edges`, `cloudflare_portal` (`null` unless
   `firezone_fqdn` is set to a name of its own), `mesh`,
   `routeros`. See [`infra/README.md`](infra/README.md).

2. **`garuda/`** — Consumes `infra/` outputs and deploys the workloads onto
   the cluster: backbone network, the Firezone database, Firezone, `ipt_server`,
   the hub border-router, one border-router per edge node (pinned to that
   node), and the hub↔RouterOS WireGuard tunnel when enabled. Requires
   `one_cluster` + `infra_mesh`. See [`garuda/README.md`](garuda/README.md).

## Quick start

```bash
cd examples/mini-site/infra
terragrunt apply

cd ../garuda
terragrunt apply
terragrunt plan -detailed-exitcode   # 0 = the apply left no drift
```

End-to-end tests live in the local stand only:
[`../local-stand/e2e/README.md`](../local-stand/e2e/README.md).

## Upgrading to 0.20.0

Callers of `examples/mini-site/garuda` pinned at `v0.19.x` must act on these
removals before moving the `?ref=` to `v0.20.0`:

- **Variable `smoke_client_firezone` is removed.** Stop passing it; an unknown
  input is an error. The Firezone test client now lives in the local stand
  (`examples/local-stand`).
- **Outputs `ansible_smoke_inventory` and `ansible_client_inventory` are
  removed.** Drop any dependency or consumer that reads them.
- **`keys.tf` and the `hashicorp/local` provider requirement are removed.** The
  first apply after the upgrade destroys three `local_sensitive_file` resources
  (the hub key and one key per edge, under `.keys/`). This is a one-time,
  expected plan; nothing on the hosts changes.
- **`examples/mini-site/smoke/` (the z2g Ansible smoke) is removed.** End-to-end
  tests now run on the local stand: [`../local-stand/e2e/README.md`](../local-stand/e2e/README.md).

Additions are opt-in and default to the previous behaviour: `routeros_enabled`,
`firezone_oidc_enabled`, `ipt_route_groups`, the
`cert_manager_*` RFC 2136 solver inputs, `pod_reaper_max_unready`, and the
`mtu_policy` output.

## Upgrading to 0.21.0

Callers of `examples/mini-site/infra` pinned at `v0.20.x` must act on these
changes before moving the `?ref=` to `v0.21.0`. This is a migration, not a bump:

- **The Yandex Cloud hub is removed.** The hub-specific inputs `hub` and
  `hub_ingress_port_ranges` are gone; an unknown input is an error. **Callers
  whose hub runs on Yandex Cloud must stay on `v0.20.x`** until a YC hub
  returns. The hub and a test client are now Proxmox VE VMs (`bpg/proxmox`).
  The `yandex` provider and the inputs `yc` and `yc_service_account_key_json`
  exist again for **YC edges** (`edges[*].cloud = "yc"`, both optional for a
  GCP-only site; see [`infra/README.md`](infra/README.md) → "Edge clouds").
- **New required inputs:** `proxmox` (endpoint, node, pool, datastore, bridge,
  image, gateway, DNS, `hub` and `client` sizing), `ssh_public_key_file`,
  `ssh_private_key_file`, `known_hosts_file` (absolute), `k3s_version` and
  `cluster_cidrs`. **New optional inputs:** `api_trusted_cidrs`, `gcp_image`
  (default Ubuntu 26.04) and `routeros_enabled` (default `true`, so RouterOS
  callers see no change). The Proxmox API token comes from the
  `PROXMOX_VE_API_TOKEN` environment variable, not an input.
- **k3s comes from infra.k3s (`v1.0.0`), not cloud-init.** `infra/` chains
  `module.k3s_host` and `module.k3s` through ansible-role `v1.0.1`. The controller
  needs `uv`, `ssh-keyscan` and `flock`, and must export `ANSIBLE_SSH_ARGS` with
  `-o UserKnownHostsFile=<known_hosts_file>`; see [`infra/README.md`](infra/README.md).
  New edges default to Ubuntu 26.04, but an existing edge VM is **not**
  recreated: `modules/gcp_compute_host` ignores boot-image changes, so a 24.04
  edge keeps running its image and then fails the infra.k3s
  preflight (`ansible_distribution_version == '26.04'`). To move such an edge
  to 26.04, check the plan, then replace it explicitly:
  `terragrunt apply -replace='module.gcp_edges["pt"].google_compute_instance.this'`
  (once per edge slug).
- **Output contract:** `connection_data_hub` and `connection_data_edges` carry
  `user = "garuda"` and the key **path** (`ssh_private_key_file`);
  `ssh_private_key` is always `null`. New output `connection_data_client`. The
  `routeros` output is `null` when `routeros_enabled = false`. `garuda/` does
  not read `connection_data_hub` (its input of that name is optional): it is
  operator SSH into the hub, like `connection_data_edges` for an edge node.
- **`required_version` is now `>= 1.9.0`.**
- **`modules/gcp_compute_host`:** new optional `ssh_public_key`; `instance_id`
  is now the numeric instance id (the former self-link is `instance_self_link`);
  `tls_private_key.admin` moves to `[0]` through a `moved` block, so state and
  the generated key are kept.
- `examples/mini-site/garuda` is unchanged.

## Upgrading to 0.24.0

`examples/mini-site/garuda` moves Firezone to v3 on a CNPG database. This is a
data migration, not just a ref bump:

- **Migrate the v2 database before the upgrade apply.** Firezone v3 starts on
  an empty `firezone` database unless the old one is dumped and restored
  first. Follow the [CNPG migration runbook](https://github.com/garuda-tunnel/firezone/blob/main/docs/operations/operator-runbook-cnpg-migration.md)
  in the firezone repository, including its kernel/AppArmor precondition.
- The v2 hostPath `postgres-data` directory is neither mounted nor deleted by
  v3; remove it manually only after the migration has soaked.
- Durability of the new database (data disk placement, re-attach after a VM rebuild) is an
  operator duty: see
  [`garuda/README.md`](garuda/README.md) → "Operator prerequisites".

## Upgrading to 3.0.0

The host mesh is WireGuard + OSPF (`infra.wgmesh`) instead of EasyTier. The
upgrade takes the site down for a maintenance window and removes EasyTier by
hand: follow [`infra/README.md`](infra/README.md) → "Upgrading a site from
EasyTier".

- `infra/`: `host_mesh.port` and `host_mesh.network_secret_file` are removed;
  `host_mesh.key_dir` is required and `host_mesh.wg_base_port` (52000) is new.
  Edge keys must match `^[a-z][a-z0-9]{0,11}$`. The site must encrypt its
  state: it holds the mesh keys.
- `garuda/`: `infra_mesh` takes the infra output as-is, now with
  `wg_port_block` instead of `port`; `hub_ros.listen_port` must be outside it.

## Upgrading to 2.0.0

The site becomes **one k3s cluster** over an EasyTier host mesh: the Proxmox
hub is the k3s server, every edge is a k3s agent with a bare border-router, and
the only WireGuard tunnels left are `hub_ros` (hub ↔ RouterOS) and the Firezone
client. The per-node sites, their hub ↔ edge WireGuard tunnels and the per-node
provider aliases are gone. **Moving an existing per-node site is a cluster
rebuild, not an apply**: a k3s node cannot be switched from flannel to Kube-OVN
in place, so build a new site and move the data (Firezone: the
[CNPG migration runbook](https://github.com/garuda-tunnel/firezone/blob/main/docs/operations/operator-runbook-cnpg-migration.md)).

During migration, set `hub_ros.ospf_in_filter_chain` to a pre-created RouterOS
chain with a rule such as `set distance 130; accept` so the new OSPF instance
does not compete with the existing route; remove the setting at cutover.

`examples/mini-site/infra`:

- **New required input `host_mesh`** (`hub_mesh_address`, `subnet`,
  `network_secret_file`; `interface`, `mtu`, `port` have defaults): the mesh
  every node joins before k3s.
- **`edges[*].mesh_address` is required** (an IPv4 inside `host_mesh.subnet`,
  unique, not the hub's). A YC edge (`edges[*].cloud = "yc"`, new) additionally
  needs `yc` (`folder_id`) and `yc_service_account_key_json`; see
  [`infra/README.md`](infra/README.md) → "Edge clouds".
- **The WireGuard fields are removed from `edges`**: `hub_cidr`, `peer_cidr`,
  `listen_port`, `ospf_router_id_hub`. An unknown attribute is an error; drop
  them. Edge keys must be DNS-1123 labels of at most 39 characters (they are
  the k3s node names).

`examples/mini-site/garuda`:

- **`one_cluster` is required** (it was optional: null kept the per-node
  clusters) **and so is the new `infra_mesh`** (the infra output `mesh`,
  as-is). A precondition fails the plan when they disagree;
  see [`garuda/README.md`](garuda/README.md).
- **Inputs `connection_data_edges` and `cloudflare_edges` are removed**: the
  unit reaches the cluster through the hub only. `connection_data_hub` is no
  longer part of the contract: the unit keeps it as an optional, unread input
  (`null` by default, removed in the next major release) so callers that still
  pass it keep working. `cloudflare_hub` is unchanged. The WireGuard fields are
  removed from `edges` entries too (`hub_cidr`, `peer_cidr`, `listen_port`,
  `ospf_router_id_hub`): an entry carries only `ospf_router_id_peer`, the
  router-id of the edge's border-router.
- `hub_ros.listen_port` must differ from `infra_mesh.port` (the mesh port on
  the hub node).

## Upgrading: caller-owned GCP addresses

This upgrade requires OpenTofu 1.10.0 or newer.

GCP edges now require caller-owned regional external addresses, declared in
the example as `google_compute_address.edge` with `prevent_destroy`. **Before
applying**, move each existing module-owned address in state, once per edge
key (list them with `terragrunt state list | grep google_compute_address.this`):

```bash
terragrunt state mv \
  'module.gcp_edges["<key>"].google_compute_address.this[0]' \
  'google_compute_address.edge["<key>"]'
```

Check the plan shows no change to any `google_compute_address`. **Do not
apply if the plan shows `forget` for a `google_compute_address`**: a missed
move removes the legacy address from state and plans a new address of the
same name, which fails at apply (the name exists) and leaves the old IP
unmanaged until imported. Run the missing `state mv` and re-plan. If an
edge previously had no static address, it needs a new or imported address. See
the [module migration instructions](../../modules/gcp_compute_host/README.md).

To keep, release or remove these addresses later, see
[GCP edge addresses](../../docs/operations/deploy-update-destroy.md#gcp-edge-addresses).

## Site MTU/MSS policy (`mtu_policy`)

`local.mtu_policy` in `garuda/main.tf` is `{ site_mtu = pod_mtu - 60 }`, where
`pod_mtu = infra_mesh.mtu - 60` (output `pod_mtu`) is the MTU Kube-OVN is
given. It is the one site-level MTU/MSS setting, derived from the site's one
MTU input, `host_mesh.underlay_mtu` (infra; layer table and formulas in the
[MTU/MSS runbook](../../docs/operations/operator-runbook-mtu-mss-clamping.md)):
underlay 1460 (a GCP edge) → mesh 1400 → pods 1340 → `site_mtu` 1280; at the
default 1500: 1440 / 1380 / 1320. Every
component module takes the same `mtu_policy` object (`site_mtu`, `effective_mtu`,
`fixed_mss`, `mss_clamp_enabled`, same validation) and derives its own values;
mini-site passes `mtu_policy = local.mtu_policy` to each of them. Two forms:
`site_mtu` alone (`effective_mtu = site_mtu`, `fixed_mss = site_mtu - 40`), or
an explicit `effective_mtu` + `fixed_mss`.

| Hop | What the policy sets |
|---|---|
| `wg-hub-ros` pod (RouterOS tunnel) | tunnel interface MTU `effective_mtu`; inbound TCP MSS clamp `fixed_mss` (the route-PMTU clamp on the outbound side is always on) |
| RouterOS tunnel `wg-hub-ros` | interface MTU `effective_mtu`; MSS by `clamp-to-pmtu` (`fixed_mss` is not applied) |
| ipt-server, border-router (hub and per edge) | TCP MSS clamp `fixed_mss` |
| Firezone (>= 6.0.2) | `wg-firezone` and default client-config MTU `effective_mtu`; unprivileged users always get the site defaults, an admin's device MTU above `effective_mtu` is refused by the database and existing ones are normalized on deploy; TCP MSS clamp `fixed_mss` |
| `border` NAD (since #216) | bridge and pod veth MTU `effective_mtu`, through the `garuda_k8s` module's `mtu_policy` |

The hub↔edge paths carry no WireGuard tunnel any more (the host mesh is the
underlay), so there is no edge tunnel hop to size.

`mss_clamp_enabled = false` switches the fixed-MSS clamps off (rollback and per-layer details:
[MTU/MSS runbook](../../docs/operations/operator-runbook-mtu-mss-clamping.md)).

`border` must match the tunnels: with the default 1500 bridge an oversized inbound packet is
forwarded into a pod whose tunnel egress is narrower, and the pod's frag-needed reply leaves via the
pod's default route and is dropped by the host as a martian, so UDP PMTUD black-holes; at the tunnel
MTU the host itself answers with frag-needed.

To change it, change `host_mesh.underlay_mtu` in `infra/` (in a maintenance window), apply `infra/` then `garuda/` (the runbook's
"Changing the site MTU"). The wireguard, border-router and ipt-server pods roll
because their pod templates carry the derived values (env, ConfigMap checksum); a NAD MTU reaches only
new sandboxes, so the `garuda_guest` of every `border`-attached workload also takes `mtu_policy` as a
hash-only input (since #216), which rolls Firezone (its MSS is capped by the client MTU and does not
change). The host's `border` bridge MTU then follows its smallest port by itself; do not set it by hand.
The Kube-OVN MTU reaches only pods created afterwards, so every pod must be recreated (a maintenance
window: pods with different MTUs on one network drop each other's full-size packets).

## Adapting for real deployments

1. Copy `inputs.tfvars.yaml.example` to `inputs.tfvars.yaml` (or your SOPS-encrypted
   equivalent) and replace every placeholder value.
2. Replace `example.net` with your actual base domain.
3. Replace RFC 5737 CIDRs (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`)
   with your actual mesh (`host_mesh.subnet`, `edges[*].mesh_address`) and
   backbone/border address ranges.
4. Add real cloud provider credentials and SSH keys.

Do not commit real secrets to version control.

## Further reading

- [Reference topology walkthrough](../../docs/getting-started/reference-topology.md)
- [First deploy guide](../../docs/getting-started/first-deploy.md)
- [Module index](../../docs/reference/modules.md)
