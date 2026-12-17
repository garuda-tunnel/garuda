# mini-site / garuda

This Terragrunt unit deploys Garuda workloads. It depends on `infra/` outputs.

## Responsibilities

- Deploy the workloads of the site's **one k3s cluster** (the hub, whose nodes
  are joined over the host mesh): backbone network, CNPG operator, Firezone
  database, Firezone v3, `ipt_server`, one border-router per edge node.
- Keep ServiceLB on the hub node: the hub node is labelled
  `svccontroller.k3s.cattle.io/enablelb=true`, so k3s places LoadBalancer pods
  (`svclb-traefik`, hence the portal) on the hub only, never on an edge whose
  public IP must not serve it.
- Deploy the hub-to-RouterOS WireGuard tunnel (single path, when enabled).
- Configure routing policy via `ipt_route_groups` and `pinning_egress`.

## Inputs consumed from infra/

| Input                 | Source          |
|-----------------------|-----------------|
| `infra_mesh`          | `infra/` output `mesh` |
| `cloudflare_hub`      | `infra/` output |
| `routeros`            | `infra/` output |

`connection_data_hub` (`infra/` output) is still accepted but not read: the
hub kubeconfig comes through `garuda-tunnel` (`tunnel_path`). It is optional
(`null` by default) and will be removed in the next major release.

## Stand opt-out flags and overrides

Defaults reproduce the cloud plan. A local stand can turn pieces off:

| Input | Default | Effect |
|---|---|---|
| `routeros_enabled` | `true` | `false` drops the hub-ros tunnel, RouterOS NAT/route; `routeros*`, `hub_ros` and `routeros_lan_gateway` may then be null. Use only for stands without RouterOS objects in state. |
| `firezone_oidc_enabled` | `true` | `false` configures no OIDC provider; the Google client id/secret may be null. |
| `firezone_fqdn` | `null` | DNS name the Firezone portal is served on instead of the hub FQDN (`hub_fqdn_prefix.base_domain`): Firezone `EXTERNAL_URL`/HTTPRoute host and the platform Gateway listener, whose cert-manager Certificate is issued for it. Pass the same value to `infra/`, which creates the CNAME to the hub record. WireGuard clients dial this name (it is the host of Firezone's client `Endpoint`). See "Firezone portal name" below. |
| `ipt_route_groups` | `null` | List of `{ egress = [edge key or "border"], rules = [...] }` replacing the built-in routing; effective roles are exposed as output `ipt_route_groups_egress`. |
| `pinning_egress` | `null` | Portal names of the pinning egresses, name → role (`{ usa = "usa", mexico = "mexico", yandex = "yandex", russia = "border" }`); a role is an edge key or `"border"`. `null` derives one entry per edge key plus `border`; `{}` is refused (it would disable pinning). Any change restarts ipt-server and drops all pins. See "Pinning names" below. |
| `cert_manager_solver`, `cert_manager_rfc2136`, `cert_manager_acme_ca_bundle`, `cert_manager_extra_args` | `http01`, `null`, `null`, `[]` | RFC 2136 DNS-01 solver, ACME CA bundle and controller args (see `modules/cert_manager`). |
| `host_lans` | `{}` | RFC 1918 LANs behind a node host, keyed by `hub` or an edge key: that node's border-router gets a static route, redistributes it into OSPF and holds `host_lan_alias`; the node gets a return route for `firezone_client_subnet` (see `examples/local-stand`). |
| `host_lan_alias` | `"169.254.1.1"` | Next hop of the node's return route, deliberately outside `border_subnet`. Avoid on Calico clusters, where this address is the pod gateway. |
| `pod_reaper_max_unready` | `null` | `podReaper.maxUnready` override on the cluster: how long a crash-looping unready pod is tolerated before eviction, for example `"600s"`. |
| `ipt_powerdns_extra_config` | `""` | Raw PowerDNS Recursor YAML drop-in for the ipt-server workload Recursor (`forward_zones_recurse`, `dnssec.negative_trustanchors`); empty adds nothing. |
| `one_cluster` | required | Static facts of the cluster over the host mesh (Kube-OVN master, interface, pod MTU); checked against `infra_mesh`. Rebuild-only to move to; see "One cluster" below. |
| `infra_mesh` | required | The infra unit's output `mesh` as-is; the plan fails when it disagrees with `one_cluster` or `edges`. |

The gated resources use `count`; `moved` blocks in `main.tf` keep their state
addresses (`x` to `x[0]`) so default plans show no destroy/create.

## Firezone portal name (`firezone_fqdn`)

The portal runs on `local.firezone_fqdn = coalesce(var.firezone_fqdn, local.hub_fqdn)`:
the hub FQDN (`hub_fqdn_prefix.base_domain`) unless `firezone_fqdn` is set.
One value feeds both the Firezone workload (`server_fqdn`: `EXTERNAL_URL` and
the HTTPRoute host) and the platform Gateway listener `hub` (cert secret
`hub-tls`), so the certificate is always issued for the name the route
answers on.

Set the **same** `firezone_fqdn` in `infra/` too (one flat inputs YAML): that
unit creates the CNAME to the hub record and refuses a name outside the
Cloudflare zone or equal to an edge FQDN. The hub FQDN keeps serving the
k3s API and the hub-ros WireGuard endpoint.

**WireGuard clients dial the portal name.** Firezone (0.7.36, chart v5.0.3)
builds each client config's `Endpoint` as `<host of EXTERNAL_URL>:<WIREGUARD_PORT>`
and, at first boot, stores that value in its database as the default client
endpoint (Settings → Client Defaults → Endpoint; the chart sets no
`DEFAULT_CLIENT_ENDPOINT` override, so the database value wins). With
`firezone_fqdn` set every client therefore dials the portal name — which is
why the CNAME must be unproxied — and **renaming `firezone_fqdn` changes
neither the client configs already issued nor the endpoint Firezone
stored**: existing clients keep dialling the old name, new ones get the
old name too, until the stored default is updated in Firezone and each
client config is re-imported. A site migrated by restoring an old Firezone
database keeps the old endpoint the same way. The cutover procedure in
`../infra/README.md` ("Cutover to an existing portal record") therefore
keeps the old record until the clients have moved.

Changing `firezone_fqdn` on a live site replaces the Gateway listener
hostname: cert-manager issues a new certificate (`hub-tls`) and the portal
is briefly unavailable until it is ready. Firezone's OIDC redirect URI
(`https://<portal name>/auth/oidc/google/callback`) follows the name too:
every name the site uses — staging and final — must be an authorised
redirect URI of the Google OIDC client. The portal DNS record is replaced
in `infra/` (the provider recreates it on a `name` change) and a final
name that already exists in the zone is adopted there — `state rm` the
staging instance first, an import block never displaces an instance
already in state (see `../infra/README.md`, "Cutover to an existing
portal record").

## Pinning names (`pinning_egress`)

The self-service portal of ipt-server lists the keys of `pinning_egress`; a
user picks one and their traffic leaves through that entry's next-hop. By
default the unit derives one entry per edge key plus `border` (the hub's
local border-router), so the portal shows node names. `pinning_egress` names
the entries the way users know them — the production shape:

```hcl
pinning_egress = {
  usa    = "usa"     # the edge keyed usa: gw = edges.usa.ospf_router_id_peer
  mexico = "mexico"
  yandex = "yandex"
  russia = "border"  # the hub border-router: gw = border_router.router_id
}
```

Each value is a role (`edges` key or `"border"`) and resolves to the same
next-hop `ipt_route_groups` use; the names replace the derived keys, nothing
is added. A name must match `^[a-z0-9_-]+$` and must not be `auto` — the rule
the ipt-server image applies at pod start, enforced at plan time here — and
`{}` is refused: ipt-server reads an empty map as "pinning off" while the
plan would stay green. `null` keeps the derived catalog. A role whose
border-router is gone fails the plan.

**Any change to `pinning_egress` restarts ipt-server and drops every pin.**
ipt-server keeps the pins in memory only, and the map reaches it through
its env ConfigMap, whose checksum is a pod annotation — so a rename, a new
or dropped entry or another role all roll the pod. Those clients follow the
routing policy until they pick an egress again; a name that is gone cannot
be picked. Plan the change for a quiet moment.

## One cluster (`one_cluster`, `infra_mesh`)

The site is **one k3s cluster** (the hub), whose nodes are joined over the host
mesh the infra unit builds (`infra/` output `mesh`, passed here unchanged as
`infra_mesh`; see `examples/local-stand`). Every workload runs on the hub
provider pair; an edge is a cluster node with a border-router of its own, not a
cluster of its own, and there is no WireGuard tunnel between hub and edges.
Kube-OVN and the node pins need the cluster facts before the mesh output is
readable, so they are given statically and checked against the mesh:

```hcl
one_cluster = {
  hub_node       = "hub"         # k3s node name of the hub
  hub_node_ip    = "10.200.0.10" # its mesh address (Kube-OVN MASTER_NODES) = infra_mesh.hub_ip
  mesh_interface = "mesh0"       # Kube-OVN tunnel interface             = infra_mesh.interface
  pod_mtu        = 1280          # 1280..1420, <= infra_mesh.mtu - 100; becomes mtu_policy.site_mtu
}
infra_mesh = { # infra output "mesh", as-is
  interface = "mesh0"
  mtu       = 1380
  port      = 11010
  subnet    = "10.200.0.0/24"
  hub_ip    = "10.200.0.10"
  nodes = {
    hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
    pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
    de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
  }
}
```

A precondition (`terraform_data.mesh_check`) fails the plan when
`hub_node_ip != infra_mesh.hub_ip`, `mesh_interface != infra_mesh.interface`,
`pod_mtu > infra_mesh.mtu - 100` (Geneve headroom), a key of `edges` or the
`hub_node` is not in `infra_mesh.nodes`, `hub_node` is a key of `edges` (the hub
is not an edge), or — with RouterOS enabled — `hub_ros.listen_port` equals
`infra_mesh.port` — a mismatch applied silently would point Kube-OVN's master at
an address no node has, or pin a border-router to a node that never joins.
`hub_node` is the mesh node whose `address` is `hub_node_ip`: the hub pins
(`node = hub_node`) and Kube-OVN (`MASTER_NODES = hub_node_ip`) must land on
the same host.

What the topology gives:

- **A border-router per edge** (`border-router-<edge>`) runs on the hub
  cluster, pinned to node `<edge>`: the same `border` profile and the same
  chart as the hub `border-router`, owning that node's local border egress
  (dummy0 /32 advertised via OSPF). Its router-id is `edges[<edge>].ospf_router_id_peer`,
  so `ipt_route_groups` resolve roles to gateways: egress `<edge>` is
  `gw = edges[<edge>].ospf_router_id_peer`, `border` the hub border-router
  router-id. Output `egress_deployments` names the Deployment behind each role.
- **Workloads are pinned to nodes** (`net.garuda-tunnel/node` →
  `nodeSelector kubernetes.io/hostname`): ipt-server, Firezone,
  wg-hub-ros (when RouterOS is enabled), the hub
  border-router and the Firezone database (CNPG `spec.affinity.nodeSelector`,
  its volume is the hub's `local-path-retain` directory) to `hub_node`; each
  edge border-router to its own node. cert-manager (controller, webhook,
  cainjector, startupapicheck) is likewise pinned to `hub_node` through
  `cert_manager.node_selector`: the ACME API and the RFC 2136 update are
  reached from the hub's address, which is the one the upstream allows (an
  ISP that admits ACME and DNS updates from the hub's source address only
  refuses them from an edge; on the stand the issuer then stays
  `ErrRegisterACMEAccount` and the Gateway gets no certificate). Everything
  else floats.
- **ServiceLB stays on the hub** (`kubernetes_labels.hub_service_lb`): the hub
  node carries `svccontroller.k3s.cattle.io/enablelb=true`, the k3s allow-list
  that makes ServiceLB host LoadBalancer pods (`svclb-traefik`, so the portal
  and the Gateway) on labelled nodes only. The label is set through the API,
  so a plain apply moves the LB pods off the edges of a running site; the
  portal is then served through the hub's address only, not the edge public
  IPs.
- **Kube-OVN** is the primary CNI (`garuda_k8s.kube_ovn`), and
  `mtu_policy.site_mtu` is `pod_mtu`. `backbone_subnet` and `border_subnet`
  must lie outside the Kube-OVN pod/service CIDRs (`10.42.0.0/16`,
  `10.43.0.0/16`).
- **Host LANs** (`host_lans`): every owner pod shares one cluster and
  namespace, so the Tier 2 ConfigMap is per node (`frr-host-lan-<node>`).
- **Backbone OSPF timers** are hello **10 s** / dead **40 s** on every speaker,
  including `wg-hub-ros` when RouterOS is enabled. A Tier 2
  `backbone-timers.conf` shares the host-LAN ConfigMap where present; otherwise
  the guest gets `frr-backbone-<guest>`.

Requirements and caveats:

- **Edge failure can blackhole transit for up to 40 s** while OSPF waits for
  the dead timer before withdrawing the edge's routes. This is the accepted
  D11 trade-off: longer timers tolerate host-mesh rerouting without adjacency
  churn.
- **Edge key = k3s node name.** `edges` keys become `nodeSelector` label values
  (`kubernetes.io/hostname=<key>`), so each key must be that node's k3s node
  name (DNS-1123 label), at most **39 characters** so the Helm release name
  `border-router-<key>` stays within Helm's 53-character limit.
  `hub_node` is limited to 63 characters (the nodeSelector label value). An
  `edges` entry carries only `ospf_router_id_peer`.
- **Router (ipt-server) v2.0.3 or newer.** On one broadcast backbone
  ipt-server and an edge border-router can be DROther↔DROther, which OSPF correctly keeps in
  `2-Way` (only a DR/BDR forms a `Full` adjacency with every router). Before
  v2.0.3 the router's next-hop monitor required a `Full` direct neighbor for a
  router-id gateway, so out1 looked dead to ipt-server: the route group
  selected out2 instead, and a pin on out1 installed a blackhole. v2.0.3 counts
  a direct gateway in `2-Way/DROther` as alive (router MR !104). This mini-site
  pins v2.0.3; the stand's `test_60_pinning.py`/`test_35_mss.py` cover both symptoms.
- **Moving an existing site here is a rebuild.** A k3s node cannot be switched
  between flannel and Kube-OVN in place (the OVN database remembers node IPs),
  and the per-node clusters, their WireGuard tunnels and the `wg-<edge>`
  deployments this topology replaces must be removed from state by hand
  (`terragrunt state rm` / a targeted destroy **before** applying this unit on
  a site that still has them): the modules that owned them no longer exist.

## Operator prerequisites

Firezone uses the CNPG `postgres` cluster in the hub workload namespace, on
`local-path-retain`; it receives connection credentials from `postgres-app`.
Node precondition: infra.k3s `v1.0.1` (`infra/` chains its host and k3s playbooks
through ansible-role `v1.0.1`), or legacy k3s-bootstrap `v0.3.2` or newer — the
runc AppArmor attachment fix is required on Ubuntu kernels `7.0.0-41` and
later, or the Postgres instance never becomes ready.
The database lives only on the hub's `local-path-retain` volume. That volume
is a directory under `/var/lib/rancher/k3s`, so with `proxmox.hub.data_disk_gb`
set in `infra/` it is already on the backed-up disk that unit mounts there
before k3s starts — local-path and CNPG need no setting of their own
(`../infra/README.md`, "Hub data disk"). Without a data disk the volume sits on
the hub's boot disk and dies with the VM. After a VM rebuild re-attach the
old directory by hand: firezone runbook section 9 ("Re-attach the old volume
after a VM rebuild"). Object-store backups were
removed as unused (history at garuda-internal `b12124c4`); re-add them as a separate task when
needed.
`firezone_encryption_secrets` supplies only application encryption/signing keys,
not a database password. Preserve those keys and `firezone_wireguard_private_key`
when restoring a database. For existing installations, migrate the old database
**before** applying v3; do not switch an existing app to an empty database. See
the [Firezone v3 migration instructions](https://github.com/garuda-tunnel/firezone/blob/v3.0.0/kube/README.md#migrating-from-2x-to-3x).
The old host data directories are neither mounted nor deleted by this unit.

This unit's Terragrunt wrapper invokes `garuda-tunnel` through `uvx` in a
`before_hook` to open an SSH local-forward to the hub k3s apiserver
and fetch its kubeconfig in the same SSH session (one cluster: the hub's is
the only kubeconfig this unit reads, `connections.hub` of the tunnel state).
The only operator prerequisite is `uv` on `$PATH`:

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
```

The hook pins `garuda-tunnel` to
`git+https://github.com/garuda-tunnel/garuda-tunnel.git@main`. `uvx` caches
the install in `~/.cache/uv/` and only re-resolves when the `main` HEAD
moves. To freeze, replace `@main` with `@<sha>` or `@<tag>` in the
consumer `terragrunt.hcl`.

## Commands

```bash
# Plan
terragrunt plan

# Apply
terragrunt apply

# Destroy
terragrunt destroy
```

The before-step that spawns `garuda-tunnel` passes
`daemon.auto_stop_idle_seconds = 300`, so a daemon that nobody connects
to for five minutes SIGTERMs itself. Orphan recovery is automatic —
no manual `pkill` needed even if Terragrunt is killed mid-apply, parse-
only commands (`output`, `hclvalidate`) leave the tunnel up, or a
SIGINT skips the `after_hook`. Stale marker files in `$TMPDIR` are
harmless once the daemon exits; the next invocation allocates a fresh
`mktemp -u` name.

## Notes

- The per-edge border-routers are deployed with `for_each` over the `edges` map.
- Linux workload modules depend only on the same-host backbone module.
- See [module execution model](../../../docs/reference/module-execution-model.md)
  for the compute -> garuda-tunnel -> Helm/k3s workload chain.
- See [routing policy reference](../../../docs/reference/routing-policy.md)
  for `routes` and `pinning_egress` schemas.
