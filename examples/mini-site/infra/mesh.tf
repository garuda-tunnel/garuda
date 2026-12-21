# The host mesh and the one k3s cluster on top of it, composed as in
# examples/local-stand/infra/main.tf: per node infra.k3s.host (k3s.tf) ->
# infra.wgmesh.mesh -> infra.k3s.k3s, the hub first (initial server), then
# every edge as an agent joining the hub's mesh address.
#
# Differences from the stand: the link endpoints are the nodes' PUBLIC
# addresses (the Proxmox hub address and the cloud edge public IPv4).

locals {
  # renovate: datasource=gitlab-tags depName=garuda/wgmesh
  wgmesh_collection = { source = "git+${var.sources_prefix}/wgmesh.git", ref = "v1.2.0" }

  # The only NIC of the Proxmox VM (eth0, seen on a live hub), of the GCP
  # instance (ens4) and of the YC VM (eth0): the address the node is reached on.
  underlay_interface = { hub = "eth0", gcp = "ens4", yc = "eth0" }

  # shortcut: the default VPC MTUs (GCP 1460, YC 1500), not read from the
  # network; a custom VPC with a smaller MTU sets host_mesh.underlay_mtu.
  # Only checked against host_mesh.underlay_mtu (variables.tf), never applied:
  # an edge must not change every MTU of a running site on its own.
  underlay_nic_mtu = { gcp = 1460, yc = 1500 }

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

  # One WireGuard link per node pair. On node A the link to B listens on
  # wg_base_port + last octet of B, and A reaches B at B's port for A: adding
  # a node never changes an existing link.
  # From the address inputs alone: the edge firewalls (gcp.tf, yc.tf) need the
  # ports before the edges' public addresses exist.
  mesh_port = {
    for name, address in merge(
      { hub = var.host_mesh.hub_mesh_address },
      { for k, e in var.edges : k => e.mesh_address },
    ) : name => var.host_mesh.wg_base_port + tonumber(split(".", address)[3])
  }
  mesh_links = {
    for name, node in local.mesh_nodes : name => [
      for other, n in local.mesh_nodes : {
        peer            = other
        peer_address    = n.address
        peer_public_key = wireguard_asymmetric_key.mesh[other].public_key
        listen_port     = local.mesh_port[other]
        endpoint        = "${n.underlay_ip}:${local.mesh_port[name]}"
      } if other != name
    ]
  }

  # The mesh facts mini-site/garuda and the e2e suite consume (output "mesh").
  # mtu: the underlay minus WireGuard over IPv4 (IP 20 + UDP 8 + WireGuard 32).
  mesh = {
    interface     = var.host_mesh.interface
    mtu           = var.host_mesh.underlay_mtu - 60
    wg_port_block = [var.host_mesh.wg_base_port, var.host_mesh.wg_base_port + 255]
    subnet        = var.host_mesh.subnet
    hub_ip        = var.host_mesh.hub_mesh_address
    nodes         = local.mesh_nodes
  }

  # What a cloud edge accepts from the internet (gcp.tf, yc.tf): SSH (the
  # operator and the controller's bootstrap, mesh and k3s steps dial the public
  # IP), the edge's WireGuard port for every other node, and ICMP (PMTU
  # discovery, diagnostics). Nothing else is served on an edge's public IP:
  # the portal, Firezone's WireGuard and the ServiceLB pods run on the hub
  # (mini-site/garuda), the edge border-routers only egress. Protocols in the
  # YC SG enum form; the GCP module lower-cases.
  edge_ingress_ports = {
    for name in keys(var.edges) : name => concat(
      [{ protocol = "TCP", port = 22, description = "ssh" }],
      [for other, port in local.mesh_port : { protocol = "UDP", port = port, description = "wg-${other}" } if other != name],
      [{ protocol = "ICMP", description = "pmtu" }],
    )
  }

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

# Keys live in state (the site repo encrypts it) and reach the collection as
# controller files under key_dir: inputs carry paths, never keys.
resource "wireguard_asymmetric_key" "mesh" {
  for_each = local.mesh_nodes
}

# 16 characters: the longest key FRR accepts for OSPF MD5.
resource "random_password" "ospf" {
  length  = 16
  special = false
}

resource "local_sensitive_file" "mesh_key" {
  for_each             = local.mesh_nodes
  filename             = "${abspath(pathexpand(var.host_mesh.key_dir))}/${each.key}.key"
  content              = wireguard_asymmetric_key.mesh[each.key].private_key
  file_permission      = "0600"
  directory_permission = "0700"
}

resource "local_sensitive_file" "ospf_key" {
  filename             = "${abspath(pathexpand(var.host_mesh.key_dir))}/ospf.key"
  content              = random_password.ospf.result
  file_permission      = "0600"
  directory_permission = "0700"
}

# The host mesh: every node gets mesh0 and its links before k3s (the
# collection orders k3s.service and k3s-agent.service after frr.service).
module "wgmesh" {
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source   = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  for_each = local.mesh_nodes
  # The hub's data disk (when configured) is mounted before anything that
  # runs k3s on the hub: the chain wgmesh -> k3s_hub carries it forward.
  depends_on = [module.k3s_host, module.k3s_data_disk]

  collection = local.wgmesh_collection
  playbook   = "infra.wgmesh.mesh"
  hosts      = { (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = local.k3s_nodes[each.key].host_generation
  vars = {
    mesh_node       = each.key
    mesh_address    = each.value.address
    mesh_subnet     = local.mesh.subnet
    mesh_interface  = local.mesh.interface
    mesh_mtu        = local.mesh.mtu
    mesh_links      = local.mesh_links[each.key]
    mesh_public_key = wireguard_asymmetric_key.mesh[each.key].public_key
    # A rotation (-replace) changes the inputs and re-runs the role.
    mesh_ospf_key_sha256  = nonsensitive(sha256(random_password.ospf.result))
    mesh_private_key_file = local_sensitive_file.mesh_key[each.key].filename
    mesh_ospf_key_file    = local_sensitive_file.ospf_key.filename
    # A longer transmit queue for WireGuard's bursts (the collection's default).
    mesh_underlay_interface = each.value.underlay_interface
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
  # Direct, not only through the wgmesh chain: k3s must never write below
  # /var/lib/rancher/k3s before the data disk (when configured) is mounted.
  depends_on = [module.wgmesh, module.k3s_data_disk]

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
