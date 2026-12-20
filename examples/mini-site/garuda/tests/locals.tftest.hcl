# Validates computed locals in the garuda unit.
# Covers ipt_routes (roles resolved to gateways), the hub kubeconfig path and
# the garuda_guest intents of the hub workloads. The hub-ros tunnel facts are
# covered by toggles.tftest.hcl (routeros on/off).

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

  cloudflare_hub = { zone_id = "fixture-zone", record_name = "hub.example.net" }

  routeros = {
    hostname = "routeros-example", management_host = "203.0.113.1",
    user     = "admin", uplink_interface = "ether1"
  }
  routeros_password    = "admin"
  routeros_lan_gateway = "203.0.113.1"

  backbone_subnet        = "192.0.2.0/26"
  border_subnet          = "192.0.2.64/26"
  firezone_client_subnet = "198.51.100.128/25"

  hub_fqdn_prefix = "hub"
  base_domain     = "example.net"

  # The edge key is the node's k3s name; the only field is the router-id of the
  # node's border-router (the egress next-hop of that role).
  edges = {
    pt = { ospf_router_id_peer = "198.51.100.23" }
    de = { ospf_router_id_peer = "198.51.100.33" }
  }

  one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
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

  hub_ros = {
    hub_cidr           = "192.0.2.161/28"
    routeros_cidr      = "192.0.2.162/28"
    listen_port        = 51822
    ospf_router_id_hub = "198.51.100.21"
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


  tunnel_path = "tests/fixtures/tunnel-state-hub-pt-de.json"
}

run "ipt_routes_two_entries" {
  command = plan

  assert {
    condition     = length(local.ipt_routes) == 2
    error_message = "ipt_routes must have exactly two action groups"
  }

  assert {
    condition     = length(local.ipt_routes[0].route) == 3
    error_message = "default action group must have three route members (de gw, pt gw, border gw)"
  }

  assert {
    # Terraform maps iterate in lexicographic key order: de < pt. An edge role
    # resolves to its border-router router-id (the /32 advertised from its node).
    condition = (
      local.ipt_routes[0].route[0].gw == var.edges.de.ospf_router_id_peer &&
      local.ipt_routes[0].route[1].gw == var.edges.pt.ospf_router_id_peer &&
      local.ipt_routes[0].route[2].gw == "198.51.100.50"
    )
    error_message = "route order must be de -> pt -> border, each edge at its border-router router-id (lexicographic map iteration)"
  }
}

run "ipt_routes_use_border_router_gw" {
  command = plan

  # RU group and non-RU fallback must target gw=<router_id>, not dev=border.
  assert {
    condition     = strcontains(jsonencode(local.ipt_routes), "\"gw\":\"198.51.100.50\"")
    error_message = "ipt_routes must route to border_router via gw=<router_id>"
  }

  assert {
    condition     = !strcontains(jsonencode(local.ipt_routes), "\"dev\":\"border\"")
    error_message = "ipt_routes must not use dev=border (gateway-less nexthop bug)"
  }
}

run "pinning_egress_includes_border" {
  command = plan

  assert {
    condition     = local.pinning_egress["border"].gw == "198.51.100.50"
    error_message = "pinning_egress must expose a border entry gw=<router_id>"
  }
}

run "regression_catchall_domain_in_ipt_routes" {
  command = plan

  assert {
    condition     = output.ipt_routes_count > 0
    error_message = "ipt_routes must not be empty"
  }
}

run "hub_tunnel_kubeconfig_path_contract" {
  command = plan

  # One cluster: every kubectl goes to the hub, so connections.hub is the only
  # entry of the tunnel state this unit reads (the fixture also lists pt, de).
  assert {
    condition     = local.hub_kubeconfig_path == "/var/tmp/garuda-tunnel-fixture/tunnel-data/hub-k3s"
    error_message = "hub_kubeconfig_path must be the materialized file path from local.tunnel.connections.hub.kube_targets.k3s.path"
  }
}

# Validates: each edge's border-router guest carries the edge router-id and the
# ospf-router profile; the annotation is what the MAP turns into the frr
# sidecar's ROUTER_ID, so a wrong value would duplicate another speaker on the
# backbone.
# Code: main.tf::module.garuda_guest_border_router_edge, locals.tf::br_edges
# Assertion: router-id annotation == edges[<edge>].ospf_router_id_peer, profile
#   label border, node annotation == the edge key.
# Method: Plan and inspect the per-edge guest intent.
run "garuda_guest_edge_border_router_intent" {
  command = plan

  assert {
    condition = alltrue([
      for k, e in var.edges : module.garuda_guest_border_router_edge[k].annotations["net.garuda-tunnel/router-id"] == e.ospf_router_id_peer
    ])
    error_message = "each edge border-router must emit router-id from its edges entry"
  }

  assert {
    condition = alltrue([
      for k, e in var.edges : module.garuda_guest_border_router_edge[k].labels["net.garuda-tunnel/profile"] == "border"
    ])
    error_message = "each edge border-router must emit the border profile label"
  }

  assert {
    condition     = !contains(keys(module.garuda_guest_border_router_edge["pt"].annotations), "net.garuda-tunnel/default-originate")
    error_message = "an edge border-router must NOT emit default-originate (prod: only ipt-server originates the default)"
  }
}

run "garuda_guest_hub_workloads_intent" {
  command = plan

  assert {
    condition     = module.garuda_guest_firezone_kube.annotations["net.garuda-tunnel/router-id"] == var.ospf_router_ids.firezone
    error_message = "firezone garuda_guest must emit router-id from var.ospf_router_ids.firezone"
  }

  assert {
    condition     = module.garuda_guest_firezone_kube.annotations["net.garuda-tunnel/passive-interfaces"] == "wg-firezone"
    error_message = "firezone garuda_guest must emit passive-interfaces=wg-firezone (prod: wg-firezone is OSPF-passive)"
  }

  assert {
    condition     = module.garuda_guest_ipt_server_kube.annotations["net.garuda-tunnel/router-id"] == var.ospf_router_ids.ipt_server
    error_message = "ipt_server garuda_guest must emit router-id from var.ospf_router_ids.ipt_server"
  }

  assert {
    condition     = module.garuda_guest_ipt_server_kube.labels["net.garuda-tunnel/profile"] == "transit-provider"
    error_message = "ipt_server garuda_guest must emit profile=transit-provider label"
  }

  assert {
    condition     = module.garuda_guest_border_router.labels["net.garuda-tunnel/profile"] == "border"
    error_message = "border_router garuda_guest must emit profile=border label"
  }
}
