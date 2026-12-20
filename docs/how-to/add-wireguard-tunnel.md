# How to Add a WireGuard Tunnel

> **Mini-site is one cluster.** The hub and every egress edge are nodes of the
> same k3s cluster, joined over the WireGuard + OSPF host mesh, so there is **no
> garuda tunnel module between the hub and an edge**. An edge is added as a k3s
> agent with a bare `border_router` pinned to its node — see
> [How to add a Linux egress](add-linux-egress.md) and the
> [reference topology](../getting-started/reference-topology.md). In mini-site
> the only WireGuard tunnel is hub ↔ RouterOS (`hub_ros`), described below;
> user tunnels terminate on Firezone.

The `wireguard` component (from `garuda-tunnel/wireguard`) still supports two
tunnel types for deployments outside mini-site:

1. **k3s-to-k3s** — both endpoints run as `wireguard/kube` deployments on two
   separate k3s clusters. mini-site no longer uses this pattern.
2. **k3s-to-RouterOS** — the hub-side endpoint runs as `wireguard/kube`; the
   RouterOS side is configured by `wireguard/routeros`.

> **Historical note.** Prior to the k3s migration, WireGuard was deployed as a Docker container
> on bare Linux hosts via a compose-era module that has since been removed. The current pattern
> is `wireguard/kube` (from `garuda-tunnel/wireguard`) for all Linux-side WireGuard endpoints.

> **Port rule.** A tunnel port is exposed as a pod `hostPort` (a PREROUTING DNAT),
> so it must not collide with any other listener on the node. k3s flannel
> (`wireguard-native` backend) listens on UDP 51820 (IPv4) and 51821 (IPv6) on
> every node — never use 51820/51821 for a tunnel; any other port is fine
> (Firezone client WireGuard on 51620 is unaffected). Each tunnel also needs its
> own unique hub UDP port (every hub-side endpoint binds a `hostPort` on the shared
> hub node). Mini-site currently uses 51822 for `hub_ros`; for a new tunnel pick
> any free hub port that is not 51820/51821 and not in the host mesh's UDP
> block (`infra` output `mesh.wg_port_block`, 52000-52255 by default).

## k3s-to-k3s tunnel

`examples/mini-site` no longer has one: its nodes form one k3s cluster over the
host mesh, so edges need no WireGuard tunnel to the hub (see
[Reference topology](../getting-started/reference-topology.md)). A tunnel
between two separate clusters is two terraform roots, each deploying its own
`wireguard/kube` endpoint; see the `wireguard` component README for the
current interface.

## k3s-to-RouterOS tunnel

Three modules work together:

| Module               | Role                                                          |
|----------------------|---------------------------------------------------------------|
| `wireguard/tunnel`   | Generates keys and exports per-peer config objects           |
| `wireguard/kube`     | Deploys the WireGuard endpoint on the hub k3s cluster        |
| `wireguard/routeros` | Configures the WireGuard interface and OSPF on RouterOS      |

The hub-to-RouterOS tunnel (`wireguard_tunnel_hub_ros`, `wireguard_kube_hub_ros`,
`wireguard_routeros_hub_ros`) in `examples/mini-site/garuda/main.tf` is the
canonical reference for this pattern — the snippets below are its shape, with
the component versions mini-site pins. It is gated by `routeros_enabled` and
is the only WireGuard tunnel of the site.

### Key distinction: tunnel_name vs kernel_ifname

- `wireguard/kube` uses `kernel_ifname` (raw, no env prefix) as the Linux kernel
  interface name inside the pod.
- `wireguard/routeros` uses `tunnel_name` (env-prefixed) for all RouterOS resource
  names to prevent collisions on shared devices.

Both fields come from the same `wireguard/tunnel` output — pass the same `peers[...]`
object to each module.

### Step 1: Define the tunnel

`endpoint_host` on both peers so each side can initiate the handshake; the hub
side is reached through the Cloudflare record, the RouterOS side through its
management address:

```hcl
module "wireguard_tunnel_ros" {
  source   = "git::https://github.com/garuda-tunnel/wireguard.git//tunnel?ref=v1.2.0"
  name     = "wg_hub_ros"
  env_slug = var.env_slug
  subnet   = "192.0.2.160/28"          # hub_cidr and routeros_cidr sit inside it
  peers = {
    core = {
      address       = "192.0.2.161/28" # var.hub_ros.hub_cidr
      listen_port   = 51822            # var.hub_ros.listen_port
      endpoint_host = var.cloudflare_hub.record_name
    }
    edge = {
      address       = "192.0.2.162/28" # var.hub_ros.routeros_cidr
      listen_port   = 51822
      endpoint_host = var.routeros.management_host
    }
  }
}
```

### Step 2: Deploy hub side (k3s)

```hcl
module "wireguard_kube_hub_ros" {
  source = "git::https://github.com/garuda-tunnel/wireguard.git//kube?ref=v4.0.2"

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace       = module.garuda_k8s_hub.namespace
  name            = "wg-hub-ros"
  self            = module.wireguard_tunnel_ros.peers["core"]
  remote          = module.wireguard_tunnel_ros.peers["edge"]
  wireguard_image = var.wireguard_image
  annotations     = module.garuda_guest_wireguard_kube_hub_ros[0].annotations
  labels          = module.garuda_guest_wireguard_kube_hub_ros[0].labels
  configmaps      = module.garuda_guest_wireguard_kube_hub_ros[0].configmaps
  mtu_policy      = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}
```

The pod is pinned to the hub node through its `garuda_guest` module
(`garuda_guest.node`), like every hub workload.

### Step 3: Deploy RouterOS side

```hcl
module "wireguard_routeros_ros" {
  source = "git::https://github.com/garuda-tunnel/wireguard.git//routeros?ref=v2.0.0"

  hostname       = var.routeros.hostname
  self           = module.wireguard_tunnel_ros.peers["edge"]
  remote         = module.wireguard_tunnel_ros.peers["core"]
  subnet         = "192.0.2.160/28"
  allowed_nets   = ["0.0.0.0/0", "224.0.0.0/4"]
  interface_list = "LAN"
  mtu_policy     = local.mtu_policy

  ospf_router_id = "192.0.2.162"       # split("/", var.hub_ros.routeros_cidr)[0]
  ospf_area      = "0.0.0.0"
}
```

RouterOS resource names are prefixed with `env_slug` (e.g. `mini-site-wg_hub_ros`).

## Further reading

- [`wireguard/tunnel` README](https://github.com/garuda-tunnel/wireguard/blob/main/tunnel/README.md)
- [`wireguard/kube` README](https://github.com/garuda-tunnel/wireguard/blob/main/kube/README.md)
- [`wireguard/routeros` README](https://github.com/garuda-tunnel/wireguard/blob/main/routeros/README.md)
- [How to add a workload](add-workload.md)
- [Architecture — WireGuard naming split](../concepts/architecture.md#wireguard-tunnel-naming-split)
