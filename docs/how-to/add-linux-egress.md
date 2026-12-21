# How to Add a Linux Egress

This guide shows how to add a new Linux egress to an existing mini-site deployment
by extending the `edges` map. The edge joins the hub's k3s cluster as an agent
over the WireGuard + OSPF host mesh; there is no garuda tunnel module between
the hub and an edge.
See the [reference topology](../getting-started/reference-topology.md) for the
one-cluster layout.

## Prerequisites

- An applied mini-site (`infra/` then `garuda/`), with the hub reachable over
  the host mesh.
- A cloud project (GCP by default, or Yandex Cloud with `cloud = "yc"`) for the
  new edge VM — the `infra/` unit provisions it; no pre-existing VM is needed.

## Step 1: Add the edge to your inputs

An edge is a k3s **agent** of the one cluster, reached over the host mesh; there
is no WireGuard tunnel to configure. In the `infra/` inputs add a new key under
`edges` with the node's cloud sizing, its DNS prefix and its address on the mesh
(`infra/terraform.tfvars.example`):

```hcl
edges = {
  pt = {
    machine_type = "e2-small"
    region       = "us-central1"
    zone         = "us-central1-a"
    fqdn_prefix  = "pt"
    mesh_address = "10.200.0.11"
  }
  de = { # new edge
    machine_type = "e2-small"
    region       = "europe-west3"
    zone         = "europe-west3-a"
    fqdn_prefix  = "de"
    mesh_address = "10.200.0.12"
  }
}
```

- `mesh_address` is required, must lie inside `host_mesh.subnet`, and must be
  unique and differ from `host_mesh.hub_mesh_address` (validated). Addresses are
  explicit inputs so that adding or removing an edge never shifts another
  node's address.
- The key is the node's **k3s node name** and matches `^[a-z][a-z0-9]{0,11}$`
  (the node's host mesh link is `wg-<key>`, at most 15 characters). `hub`,
  `client` and `ospf` are reserved.
- `cloud = "yc"` builds the edge on Yandex Cloud instead of GCP and needs the
  `yc` object (`zone`, `subnet_id`, `cores`, `memory_gb`); GCP edges need
  `machine_type`, `region` and `zone`.

In the `garuda/` inputs add the same key under `edges` with the OSPF router-id
of the border-router that will be pinned to the new node:

```hcl
edges = {
  pt = { ospf_router_id_peer = "198.51.100.23" }
  de = { ospf_router_id_peer = "198.51.100.33" } # new edge
}
```

`ospf_router_id_peer` is a /32 outside `backbone_subnet` and `border_subnet`,
distinct from every other OSPF router-id of the mesh (edges, `border_router`,
`ospf_router_ids.*`, `hub_ros`). It becomes the next-hop of the ipt_server
egress role `de`.

## Step 2: Apply infra

If the new edge's cloud NIC MTU (GCP 1460, YC 1500) is below
`host_mesh.underlay_mtu`, the plan fails: lowering it changes every MTU of the
site, so do that first as its own maintenance
([MTU runbook §2](../operations/operator-runbook-mtu-mss-clamping.md)).

The `infra/` unit's `for_each` over `edges` provisions the VM (GCP or YC), joins
it to the mesh and installs k3s on it as an agent of the hub's cluster:

```bash
cd examples/mini-site/infra
terragrunt apply
```

`infra` reports the node in its `mesh` output (`nodes["de"]`).

## Step 3: Apply garuda

The `garuda/` unit's `for_each` over `edges` creates, on the one cluster:

- a `garuda_guest` for the new node's border-router (`border` profile, networks
  `backbone`/`border`, pinned to node `de` through `garuda_guest.node`);
- the `border-router-de` Helm release, with `ospf.router_id = ospf_router_id_peer`.

No namespace bootstrap, no WireGuard module and no provider alias per edge: the
node uses the hub's `garuda_k8s` namespace and the single `helm.hub` /
`kubernetes.hub` pair.

```bash
cd examples/mini-site/garuda
terragrunt apply
```

The unit checks `one_cluster` against the infra `mesh` output (`infra_mesh`)
at plan time.

## Step 4: Route traffic through the new edge

The node's border-router is an ipt_server egress role named after the edge key.
To use it, add a route group through `ipt_route_groups` — a role is an `edges`
key or `"border"` (the hub border-router), and the unit resolves each role to
its next-hop (`ospf_router_id_peer`, or `border_router.router_id`):

```hcl
ipt_route_groups = [
  {
    egress = ["de", "border"]   # through the de edge, fall back to the local uplink
    rules  = ["DE", ".*\\.de"]
  },
  # ... other groups, catch-all last: the first matching entry wins
]
```

Apply garuda again to update `ipt_server`. See
[Define routing policy](define-routing-policy.md) for the full schema.

## Notes

- Each `edges` key must be unique within the stack and identical in both units.
- Removing an edge removes its VM and its border-router; pick the new edge's
  `mesh_address` so that it does not reuse an address another node may get
  later.
- OSPF router IDs must be globally unique within the mesh.

## Further reading

- [Reference topology](../getting-started/reference-topology.md)
- [Define routing policy](define-routing-policy.md)
- [Module index](../reference/modules.md)
