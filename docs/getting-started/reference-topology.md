# Reference Topology Walkthrough

The `examples/mini-site/` directory inside this repository is the canonical
sanitized reference topology. It demonstrates a three-node Garuda deployment —
**one k3s cluster** whose nodes are joined over a WireGuard + OSPF host mesh:

| Node       | Role          | Responsibilities                                                          |
|------------|---------------|---------------------------------------------------------------------------|
| hub        | k3s server    | Proxmox VE VM; Firezone, `ipt_server`, `wg-hub-ros`, the hub border-router |
| pt, de     | k3s agents    | egress edges on GCP or Yandex Cloud; one border-router each, pinned to its node |
| routeros   | server-client | RouterOS branch device behind the hub↔RouterOS WireGuard tunnel            |

There is no tunnel between the hub and the edges: the nodes reach each other
over the host mesh (`mesh0`), and Kube-OVN runs the pod network on top of it.
Two clusters are two terraform roots, not a mode of this example.

This is a template for operators to adapt — not production credentials or real
cloud IDs. See `examples/mini-site/infra/terraform.tfvars.example` and
`examples/mini-site/garuda/terraform.tfvars.example` for the variable shape.

## Unit structure

```
examples/mini-site/
  infra/           # Provisions compute, DNS, the host mesh and the k3s cluster
  garuda/          # Deploys workloads (consumes infra outputs)
```

## infra/ unit

The `infra/` unit provisions cloud compute, DNS records, the host mesh and
k3s, composed as on the local stand (`examples/local-stand/infra`): per node
`infra.k3s.host` → `infra.wgmesh.mesh` → `infra.k3s.k3s` through the
ansible-role `v1.0.1` runner (controller-side Ansible over SSH), the hub first
as the `initial` server, then every edge as an `agent` joining the hub's mesh
address. Host keys are trust-on-first-use — a per-host `terraform_data` runs
`ssh-keyscan` into the stand known_hosts file before the bootstrap. The details
(edge clouds, mesh inputs, the controller prerequisites) are in
[`infra/README.md`](../../examples/mini-site/infra/README.md).

It exports facts that `garuda/` consumes:

| Output                  | Type                     | Consumer                                       |
|-------------------------|--------------------------|------------------------------------------------|
| `connection_data_hub`   | `connection_data` object | SSH identity for tunstrap (the one cluster is reached through the hub); optional for `garuda/`, which does not read it |
| `connection_data_edges` | map of `connection_data` | Not read by `garuda/`: operator SSH into an edge node (a k3s agent) |
| `connection_data_client`| `connection_data` object or `null` | The idle test-client VM (not a cluster node; `null` when `proxmox.client` is not set) |
| `cloudflare_hub`        | DNS record object        | Hub FQDN: k3s API `tls-san` and the `wg-hub-ros` endpoint host |
| `cloudflare_edges`      | map of DNS records       | Edge FQDNs (not read by `garuda/`)             |
| `cloudflare_portal`     | DNS record object or `null` | The Firezone portal CNAME when `firezone_fqdn` is set to its own name (not read by `garuda/`; informational); `null` otherwise |
| `mesh`                  | mesh object              | `garuda/` input `infra_mesh`                   |
| `routeros`              | RouterOS bootstrap object (null when `routeros_enabled = false`) | `wireguard/routeros` module |

`mesh` is `{ interface, mtu, port, subnet, hub_ip, nodes = { <name> = { address,
underlay_ip, underlay_interface } } }`, one `nodes` entry per cluster node (`hub`
and every edge slug). Node names are the k3s node names.

## garuda/ unit

The `garuda/` unit deploys all workloads onto the one cluster in dependency
order using the Helm and Kubernetes Terraform providers:

1. `garuda_k8s_hub` — namespace bootstrap (Multus, the `backbone`/`border`
   NADs) in Kube-OVN mode: `kube_ovn = { master_node, master_node_ip, iface }`
   from `one_cluster`, so Kube-OVN is the primary CNI of the cluster. In that
   mode the `backbone` NAD is a Kube-OVN attachment (`Subnet <namespace>-backbone`
   in its own Vpc, addresses from `backbone_subnet` allocated by the Kube-OVN
   controller); the `border` NAD is a host bridge with `host-local` IPAM from
   `border_subnet`.
2. One `border_router_edge` per `edges` key (`for_each`), release
   `border-router-<edge>`, pinned to the node of that name through
   `garuda_guest.node`.
3. Pinned to `hub_node`: `cert_manager`, `k8s_gateway_bootstrap`,
   `cnpg_operator` + `cnpg_database` (the Firezone database), `firezone/kube`,
   `ipt_server/kube`, the hub `border_router`.
4. The RouterOS path when `routeros_enabled`: `wireguard/tunnel`,
   `wireguard/routeros` and `wireguard/kube` (`wg-hub-ros`), one module block
   each.

Kubernetes workload modules depend only on the cluster's `garuda_k8s` module:

```hcl
module "ipt_server_kube" {
  # ...
  depends_on = [module.garuda_k8s_hub]
}
```

## Provider aliases and kubeconfigs

The site is one cluster, so `providers.tf` has one `helm.hub` / `kubernetes.hub`
pair; every workload module is passed that pair. The hub kubeconfig path is
read from the tunnel state JSON (`local.hub_kubeconfig_path`). When
`var.tunnel_path` is empty (unit tests, `tofu init`), the providers take an
inert loopback branch.

## Key variable concepts

**`one_cluster` (required) and `infra_mesh` (required).** `one_cluster` holds
the static facts of the cluster — `hub_node` (the hub's k3s node name),
`hub_node_ip` (its mesh address, Kube-OVN `MASTER_NODES`) and `mesh_interface`
(Kube-OVN `IFACE`). `infra_mesh` is the infra output `mesh` as-is; its `mtu`
is the only MTU the unit reads: the pod MTU is `infra_mesh.mtu − 60` (given
to Kube-OVN as `kube_ovn.mtu`, output `pod_mtu`) and `mtu_policy.site_mtu` is
`pod_mtu − 60`. A precondition (`terraform_data.mesh_check`)
fails the plan when they disagree: `hub_node_ip == infra_mesh.hub_ip`,
`mesh_interface == infra_mesh.interface`, `infra_mesh.mtu >= 1400` (so
`site_mtu >= 1280`), every `edges` key and `hub_node` is in `infra_mesh.nodes`,
and `nodes[hub_node].address == hub_node_ip` — `hub_node` is the mesh node
that owns `hub_node_ip`, so the node pins and Kube-OVN's `MASTER_NODES` land on
the same host. The hub is not an edge (`hub_node` is no key of `edges`), and with
RouterOS enabled `hub_ros.listen_port` outside `infra_mesh.wg_port_block`.

**`edges` map.** Each key is one edge and **must be that node's k3s node name**
(`^[a-z][a-z0-9]{0,11}$`: the node's host mesh link is `wg-<key>`, and an
interface name has at most 15 characters): it becomes `nodeSelector kubernetes.io/hostname=<key>` for
the edge's border-router. An entry carries only `ospf_router_id_peer`. Adding an
edge is an `infra/` `edges` entry (with its `mesh_address`) plus a `garuda/`
`edges` entry — no provider aliases or module blocks to add.

**`env_slug`.** Mandatory for `yc_compute_host`, `gcp_compute_host`,
`wireguard/tunnel`. Scopes all cloud and RouterOS resource names so multiple
stacks can share the same substrate. Two stacks must use different slugs.

**`tunnel_path`.** Absolute path to the JSON file written by `tunstrap`.
The `garuda/` unit reads the hub kubeconfig path from this file via
`local.hub_kubeconfig_path`.

## Routing policy

The hub's `ipt_server` module accepts `ipt_routes_germany_nets` (extra rules of
the default group) and, optionally, `ipt_route_groups`. Each group lists rules
and an ordered list of egress roles; a role is an `edges` key (its
border-router's `ospf_router_id_peer` is the gateway) or `"border"` (the hub
border-router's router-id). The default routes everything through the edges in
key order with `border` as the last resort, and `RU` / `*.ru` through `border`.

Full schema: [routing policy reference](../reference/routing-policy.md).

## Further reading

- [First deploy](first-deploy.md) — step-by-step commands.
- [Architecture](../concepts/architecture.md) — planes and node roles.
- [Module execution model](../reference/module-execution-model.md)
