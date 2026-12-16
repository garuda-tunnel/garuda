# How to Define a Routing Policy

This guide shows how to change where categories of traffic exit the mesh. In
mini-site that means editing `ipt_route_groups` (and `ipt_routes_germany_nets`),
from which the unit derives `routes` and `pinning_egress`; a direct
`ipt_server/kube` call takes those two in their raw form.

For the full schema, see [routing policy reference](../reference/routing-policy.md).

## Mini-site: route groups

In `examples/mini-site` the `ipt_server` policy is derived, not written by
hand: `ipt_route_groups` lists destination rules per group and the ordered
egress **roles** that should carry them. A role is an `edges` key (the
border-router pinned to that edge's node) or `"border"` (the hub's own
border-router); the unit resolves every role to its next-hop — the edge's
`ospf_router_id_peer`, or `border_router.router_id` — and builds `routes` and
`pinning_egress` from it. Leave `ipt_route_groups` null to keep the built-in
country/domain routing (then `ipt_routes_germany_nets` adds rules to the
default group).

### Add a country rule

Route all traffic matching country `DE` through the `usa` edge, falling back to
the hub's local uplink:

```hcl
ipt_route_groups = [
  {
    egress = ["usa", "border"]     # roles: the edge's node, then the local border
    rules  = ["DE", ".*\\.de"]
  },
  # ... other groups, the catch-all last: the first matching entry wins
]
```

The first entry catches traffic for German domains and IPs and sends it through
the `usa` edge. Rules are evaluated in order; put specific rules before
catch-all. `egress` must name existing `edges` keys or `"border"` (validated).

### Add a CIDR rule

Route a specific IP range through an egress:

```hcl
ipt_route_groups = [
  {
    egress = ["usa"]
    rules  = ["203.0.113.0/24"]
  },
  # ... other rules ...
]
```

### Extra rules for the default group

Without an override, `ipt_routes_germany_nets` appends rules to the first
(default) route group, which egresses through every edge and then `border`:

```hcl
ipt_routes_germany_nets = ["203.0.113.0/26", "203.0.113.64/26"]
```

## Component level: `routes` and `pinning_egress`

When you call `ipt_server/kube` directly (outside mini-site), pass the same
policy in its raw form — the schema mini-site compiles the groups into. For the
full schema, see the routing policy reference above.

```hcl
routes = [
  {
    route = [{ gw = "192.0.2.2" }]   # next-hop of the egress (an OSPF router-id)
    rules = ["DE", ".*\\.de"]
  },
  {
    route = [{ dev = "border" }]     # local uplink
    rules = [".*", "0.0.0.0/0"]
  },
]
```

Pinning assigns individual source clients to a specific egress for `pinning_ttl`
seconds. Add the egress to `pinning_egress` (mini-site emits one entry per edge
key plus `border`, or the names you give `pinning_egress` as name → role):

```hcl
pinning_egress = {
  usa = { gw = "192.0.2.2" }
}
pinning_ttl = 86400  # 24 hours
```

Key must match `^[a-z0-9_-]+$`. Value is `{ gw = "<ip>" }` or `{ dev = "<iface>" }`.
An empty map disables pinning.

## Apply the change

```bash
cd examples/mini-site/garuda
terragrunt apply
```

`ipt_server` will re-deploy with the new policy. Existing connections may briefly
use the old egress until conntrack entries expire.

## Further reading

- [Routing policy reference](../reference/routing-policy.md)
- [Routing model concept](../concepts/routing-model.md)
