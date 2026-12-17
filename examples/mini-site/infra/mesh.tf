# The host mesh and the one k3s cluster on top of it, composed as in
# examples/local-stand/infra/main.tf: per node infra.k3s.host (k3s.tf) ->
# infra.easytier.mesh -> infra.k3s.k3s, the hub first (initial server), then
# every edge as an agent joining the hub's mesh address.
#
# Differences from the stand: the mesh peers are the nodes' PUBLIC addresses
# (the Proxmox hub address and the cloud edge public IPv4), and the mesh secret
# is a controller path (var.host_mesh.network_secret_file) read by the
# collection only.

locals {
  # renovate: datasource=gitlab-tags depName=garuda/easytier
  easytier_collection = { source = "git+${var.sources_prefix}/easytier.git", ref = "v1.0.0" }

  # Underlay interface each node reaches its peers on, by cloud: the only NIC
  # of the Proxmox VM (eth0, seen on a live hub), of the GCP instance (ens4)
  # and of the YC VM (eth0). A wrong name is silent: the mesh guard then drops
  # inbound mesh traffic on the real NIC.
  underlay_interface = { hub = "eth0", gcp = "ens4", yc = "eth0" }

  # Every mesh node: its mesh address (the k3s node IP), the public address it
  # is reached on and the NIC that address lives on. Mesh addresses are inputs
  # only: adding or removing an edge never shifts another node's address (OVN
  # remembers the Node IP).
  mesh_nodes = merge(
    {
      hub = {
        address            = var.host_mesh.hub_mesh_address
        underlay_ip        = var.proxmox.hub.address
        underlay_interface = local.underlay_interface.hub
      }
    },
    {
      for k, e in var.edges : k => {
        address            = e.mesh_address
        underlay_ip        = local.edge_public_ipv4[k]
        underlay_interface = local.underlay_interface[e.cloud]
      }
    },
  )

  # Peers of a node: the public (underlay) addresses of every other node, never
  # its own (the collection refuses that). EasyTier relays through any peer.
  mesh_peers = {
    for name, node in local.mesh_nodes :
    name => [for other, n in local.mesh_nodes : n.underlay_ip if other != name]
  }

  # The mesh facts mini-site/garuda and the e2e suite consume (output "mesh").
  mesh = {
    interface = var.host_mesh.interface
    mtu       = var.host_mesh.mtu
    port      = var.host_mesh.port
    subnet    = var.host_mesh.subnet
    hub_ip    = var.host_mesh.hub_mesh_address
    nodes     = local.mesh_nodes
  }

  # What a cloud edge accepts from the internet (gcp.tf, yc.tf): SSH (the
  # operator and the controller's bootstrap, mesh and k3s steps dial the public
  # IP), the EasyTier listener on the mesh port over both protocols the
  # collection listens on (infra.easytier.mesh: udp:// and tcp://0.0.0.0:<port>;
  # peers dial udp), and ICMP (PMTU discovery, diagnostics). Nothing else is
  # served on an edge's public IP: the portal, Firezone's WireGuard and the
  # ServiceLB pods run on the hub (mini-site/garuda), the edge border-routers
  # only egress. Protocols in the YC SG enum form; the GCP module lower-cases.
  edge_ingress_ports = [
    { protocol = "TCP", port = 22, description = "ssh" },
    { protocol = "UDP", port = var.host_mesh.port, description = "easytier-mesh" },
    { protocol = "TCP", port = var.host_mesh.port, description = "easytier-mesh" },
    { protocol = "ICMP", description = "pmtu" },
  ]

  # k3s flags as k3s config keys. Workload pods set these sysctls in their
  # netns; kubelet treats them as unsafe unless allow-listed.
  #
  # node-ip is the mesh address on every node; the hub also advertises it and
  # serves the API there (tls-san: the hub FQDN and both addresses). The hub
  # runs no CNI until the garuda unit installs Kube-OVN: flannel-backend none,
  # no network policy.
  hub_config = {
    "advertise-address"      = local.mesh.hub_ip
    "tls-san"                = [local.hub_fqdn, var.proxmox.hub.address, local.mesh.hub_ip]
    "flannel-backend"        = "none"
    "disable-network-policy" = true
  }
  # Server-only keys go to the hub alone: the splat spreads zero maps for an
  # agent, one for the hub (an agent takes its flannel and API settings from the hub).
  k3s_config = {
    for name, node in local.mesh_nodes : name => merge(
      {
        "node-name"   = name
        "node-ip"     = node.address
        "kubelet-arg" = ["allowed-unsafe-sysctls=net.ipv4.ip_forward,net.ipv4.conf.all.src_valid_mark,net.ipv4.conf.all.rp_filter"]
      },
      (name == "hub" ? [local.hub_config] : [])...
    )
  }
}

# The host mesh: every node gets mesh0 with its mesh address before k3s (the
# collection orders k3s.service and k3s-agent.service after easytier.service).
module "easytier" {
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source   = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  for_each = local.mesh_nodes
  # The hub's data disk (when configured) is mounted before anything that
  # runs k3s on the hub: the chain easytier -> k3s_hub carries it forward.
  depends_on = [module.k3s_host, module.k3s_data_disk]

  collection = local.easytier_collection
  playbook   = "infra.easytier.mesh"
  hosts      = { (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = local.k3s_nodes[each.key].host_generation
  vars = {
    mesh_address            = "${each.value.address}/${split("/", local.mesh.subnet)[1]}"
    mesh_interface          = local.mesh.interface
    mesh_mtu                = local.mesh.mtu
    mesh_port               = local.mesh.port
    mesh_peers              = local.mesh_peers[each.key]
    mesh_underlay_interface = each.value.underlay_interface
    # Controller-only file; read there by the collection, never by tofu. Passed
    # absolute and tilde-expanded, like the SSH key path in k3s.tf.
    mesh_network_secret_file = abspath(pathexpand(var.host_mesh.network_secret_file))
  }
}

# The k3s step in two modules: an agent's preflight reads the hub's cluster CA
# and server token over SSH and asserts at once that the hub is an initialised
# server (roles/preflight/tasks/head.yml); it does not wait. In one for_each
# over all nodes an agent could reach that check before the hub is installed
# and fail the apply on a fresh site.
module "k3s_hub" {
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source   = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  for_each = { hub = local.mesh_nodes.hub }
  # Direct, not only through the easytier chain: k3s must never write below
  # /var/lib/rancher/k3s before the data disk (when configured) is mounted.
  depends_on = [module.easytier, module.k3s_data_disk]

  collection = local.k3s_collection
  playbook   = "infra.k3s.k3s"
  hosts      = { hub = local.k3s_hosts.hub }
  limit      = [each.key]
  generation = local.k3s_nodes[each.key].host_generation
  vars = {
    node_type   = "initial"
    readiness   = "registered"
    k3s_version = var.k3s_version
    k3s_config  = local.k3s_config[each.key]
  }
}

module "k3s_agent" {
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source     = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  for_each   = { for k, n in local.mesh_nodes : k => n if k != "hub" }
  depends_on = [module.k3s_hub]

  collection = local.k3s_collection
  playbook   = "infra.k3s.k3s"
  # The hub is in the inventory for delegation only (token minting, the head
  # checks); `limit` keeps the play on the agent itself.
  hosts      = { hub = local.k3s_hosts.hub, (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = local.k3s_nodes[each.key].host_generation
  vars = {
    node_type    = "agent"
    head         = "hub"
    join_address = local.mesh.hub_ip
    readiness    = "registered"
    k3s_version  = var.k3s_version
    k3s_config   = local.k3s_config[each.key]
  }
}
