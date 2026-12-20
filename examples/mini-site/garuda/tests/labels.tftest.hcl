# Validates label wiring and OSPF router-id propagation.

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

}

run "ipt_server_garuda_guest_router_id" {
  command = plan

  # OSPF intent now flows through garuda_guest, not legacy ipt_server_kube_ospf local.
  assert {
    condition     = module.garuda_guest_ipt_server_kube.annotations["net.garuda-tunnel/router-id"] == var.ospf_router_ids.ipt_server
    error_message = "ipt_server garuda_guest must emit router-id from var.ospf_router_ids.ipt_server"
  }
}

run "pt_default_originate_via_garuda_guest" {
  command = plan

  # Prod ground truth (2026-06-25-vxxlcx-prod-frr-ground-truth.md Q4): edge
  # workloads do NOT originate a default route — ONLY ipt-server
  # (transit-provider) does. An edge's border-router emits no default-originate.
  assert {
    condition     = !contains(keys(module.garuda_guest_border_router_edge["pt"].annotations), "net.garuda-tunnel/default-originate")
    error_message = "pt border-router garuda_guest must NOT emit default-originate (prod: only ipt-server originates the default)"
  }
}

run "firezone_runtime_wiring" {
  # A passing plan proves the reference graph is valid and types are compatible.
  command = plan
}
