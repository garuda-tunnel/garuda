# Validates the mesh precondition: the one cluster this unit deploys must be
# the cluster infra built. one_cluster carries static values (Kube-OVN needs
# them before the mesh is readable), so the infra output "mesh" is passed as
# infra_mesh and a terraform_data precondition fails the plan when the two
# disagree. A mismatch applied silently would point Kube-OVN's master at an
# address no node has, or pin an edge border-router to a node that is not in
# the cluster.
# Code: variables.tf::infra_mesh, main.tf::terraform_data.mesh_check
# Method: plan with a matching mesh (must pass), then with one drifted fact
# each (hub_ip, mtu, a missing edge node, a hub_node that is not the hub_ip
# owner) and expect the precondition failure.

mock_provider "routeros" {}
mock_provider "wireguard" {}
mock_provider "tls" {}
mock_provider "dns" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "helm" { alias = "hub" }
mock_provider "kubernetes" { alias = "hub" }

variables {
  env_slug = "mini-site"

  connection_data_hub = {
    host           = "192.0.2.1", user = "operator", connection = "ssh", network_os = "linux",
    password       = null, ssh_private_key_file = null, ssh_private_key = null,
    instance_token = "mock-hub",
  }

  cloudflare_hub       = { zone_id = "fixture-zone", record_name = "hub.example.net" }
  routeros_enabled     = false
  routeros             = null
  routeros_password    = null
  hub_ros              = null
  routeros_lan_gateway = null

  # Outside the Kube-OVN pod/service CIDRs (10.42.0.0/16, 10.43.0.0/16) so the
  # hub garuda_k8s validations pass.
  backbone_subnet        = "192.0.2.0/26"
  border_subnet          = "192.0.2.64/26"
  firezone_client_subnet = "198.51.100.128/25"

  hub_fqdn_prefix = "hub"
  base_domain     = "example.net"

  # The edge fields the one-cluster path reads: the key is the node's k3s
  # name, ospf_router_id_peer is the router-id of its border-router.
  edges = {
    pt = { ospf_router_id_peer = "198.51.100.23" }
    de = { ospf_router_id_peer = "198.51.100.33" }
  }

  one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }

  # infra output "mesh" for a hub at 10.200.0.10 on mesh0 (mtu 1380) with two agents.
  infra_mesh = {
    interface     = "mesh0"
    mtu           = 1380
    wg_port_block = [52000, 52255]
    subnet        = "10.200.0.0/24"
    hub_ip        = "10.200.0.10"
    nodes = {
      hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
      pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
      de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
    }
  }

  ospf_router_ids = {
    firezone   = "198.51.100.22"
    ipt_server = "198.51.100.99"
  }

  border_router = {
    router_id = "198.51.100.50"
  }

  ipt_routes_germany_nets = ["203.0.113.0/26", "203.0.113.64/26"]

  firezone_admin_password            = "test-password"
  firezone_wireguard_private_key     = "cAdtCnMYpX08FsFyUbJmRd9ML4frwJkqsXf7pR25LGo=" # RFC 7748 test vector
  firezone_oidc_google_client_id     = "test-id"
  firezone_oidc_google_client_secret = "test-secret"
}

# Validates: a one_cluster that equals the infra mesh passes the precondition
# and the cluster is deployed with exactly those facts.
# Code: main.tf::terraform_data.mesh_check, locals.tf::hub_kube_ovn, main.tf::mtu_policy
# Assertion: the plan succeeds; Kube-OVN gets the mesh hub address and interface;
#   site_mtu is one_cluster.pod_mtu; an edge border-router is planned per edge key.
# Method: Plan with matching one_cluster and infra_mesh.
run "mesh_matches" {
  command = plan

  assert {
    condition = alltrue([
      local.hub_kube_ovn.master_node_ip == var.infra_mesh.hub_ip,
      local.hub_kube_ovn.iface == var.infra_mesh.interface,
      output.mtu_policy.site_mtu == var.one_cluster.pod_mtu,
      keys(module.border_router_edge) == ["de", "pt"],
    ])
    error_message = "a one_cluster equal to the infra mesh must deploy Kube-OVN on the mesh hub address and interface with one border-router per edge"
  }
}

# Validates: Kube-OVN's master address must be the mesh address infra gave the
# hub; another address would name a node that does not exist.
# Code: main.tf::terraform_data.mesh_check
# Assertion: Plan fails on the mesh precondition with hub_node_ip != infra_mesh.hub_ip.
# Method: Override values must be literal, so repeat infra_mesh with hub_ip changed.
run "mesh_hub_ip_mismatch" {
  command = plan

  variables {
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1380
      wg_port_block = [52000, 52255]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.20"
      nodes = {
        hub = { address = "10.200.0.20", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
        de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      }
    }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: pod_mtu must leave the mesh encapsulation headroom below the mesh
# MTU; a larger pod MTU would make pods send frames the mesh silently drops.
# Code: main.tf::terraform_data.mesh_check
# Assertion: Plan fails on the mesh precondition with pod_mtu > infra_mesh.mtu - 100.
# Method: Same mesh, pod_mtu = 1280 against mtu = 1379 (1280 > 1279).
run "mesh_mtu_too_small" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1379
      wg_port_block = [52000, 52255]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.10"
      nodes = {
        hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
        de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      }
    }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: hub_node names the node that owns hub_node_ip. The hub workloads
# and Kube-OVN are pinned to hub_node, so naming an edge there (an edge is a
# mesh node too) would move them to the edge while every other check passes.
# Code: main.tf::terraform_data.mesh_check, main.tf (node = local.hub_node)
# Assertion: Plan fails on the mesh precondition when the address of the node
#   one_cluster.hub_node names differs from one_cluster.hub_node_ip.
# Method: hub_node = "pt" (a mesh node at 10.200.0.11), hub_node_ip unchanged.
run "mesh_hub_node_is_not_the_hub_ip_owner" {
  command = plan

  variables {
    one_cluster = { hub_node = "pt", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: the hub is not an edge. infra_mesh.nodes contains the hub, so the
#   "every edge is a node" check alone would accept edges = { hub = ... } and
#   deploy a second border-router on the hub node under the hub's OSPF role.
# Code: main.tf::terraform_data.mesh_check
# Assertion: Plan fails on the mesh precondition when one_cluster.hub_node is
#   a key of var.edges.
# Method: edges keyed by the hub node name (all other facts unchanged).
run "mesh_hub_is_not_an_edge" {
  command = plan

  variables {
    edges = {
      hub = { ospf_router_id_peer = "198.51.100.23" }
    }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: the hub-ros WireGuard hostPort on the hub node must be outside
#   the host mesh port block: the hostPort DNAT would take a mesh link's UDP
#   packets on the node every agent joins through.
# Code: main.tf::terraform_data.mesh_check
# Assertion: Plan fails on the mesh precondition when routeros is enabled and
#   hub_ros.listen_port is inside wg_port_block; a port off the block plans.
# Method: block 52000-52255, hub_ros.listen_port = 52013.
run "hub_ros_port_outside_the_mesh_block" {
  command = plan

  variables {
    routeros_enabled     = true
    routeros             = { hostname = "routeros-example", management_host = "203.0.113.1", user = "admin", uplink_interface = "ether1" }
    routeros_password    = "admin"
    routeros_lan_gateway = "203.0.113.1"
    hub_ros              = { hub_cidr = "192.0.2.161/28", routeros_cidr = "192.0.2.162/28", listen_port = 52013, ospf_router_id_hub = "198.51.100.21" }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: with RouterOS enabled and the hub-ros port off the block, the
#   precondition passes (the port check is not an unconditional rejection).
# Code: main.tf::terraform_data.mesh_check
# Assertion: the plan succeeds and the hub-ros tunnel listens on the given port.
# Method: listen_port = 52300, past the block.
run "hub_ros_port_off_the_mesh_block" {
  command = plan

  variables {
    routeros_enabled     = true
    routeros             = { hostname = "routeros-example", management_host = "203.0.113.1", user = "admin", uplink_interface = "ether1" }
    routeros_password    = "admin"
    routeros_lan_gateway = "203.0.113.1"
    hub_ros              = { hub_cidr = "192.0.2.161/28", routeros_cidr = "192.0.2.162/28", listen_port = 52300, ospf_router_id_hub = "198.51.100.21" }
  }

  assert {
    condition     = module.wireguard_tunnel_hub_ros[0].peers["core"].listen_port == 52300
    error_message = "a hub-ros port off the mesh block must plan with that port"
  }
}

# Validates: Firezone's WireGuard hostPort (51620, passed explicitly) must be
#   outside the host mesh port block; the garuda unit re-checks what infra
#   already refuses, because infra_mesh is a static copy of its output.
# Code: main.tf::terraform_data.mesh_check, locals.tf::firezone_listen_port
# Assertion: Plan fails on the mesh precondition with RouterOS disabled and
#   wg_port_block = [51609, 51864].
run "firezone_port_outside_the_mesh_block" {
  command = plan

  variables {
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1380
      wg_port_block = [51609, 51864]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.10"
      nodes = {
        hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
        de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      }
    }
  }

  expect_failures = [terraform_data.mesh_check]
}

# Validates: every edge's border-router is pinned to node <edge key>; that node
# must be a member of the cluster infra built.
# Code: main.tf::terraform_data.mesh_check
# Assertion: Plan fails on the mesh precondition when an edges key is missing from infra_mesh.nodes.
# Method: Same mesh without the "de" node.
run "mesh_missing_edge" {
  command = plan

  variables {
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1380
      wg_port_block = [52000, 52255]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.10"
      nodes = {
        hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
      }
    }
  }

  expect_failures = [terraform_data.mesh_check]
}
