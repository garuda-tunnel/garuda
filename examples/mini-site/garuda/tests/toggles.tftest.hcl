# Validates the stand opt-out flags (routeros/firezone oidc), route groups and
# that the cloud defaults keep today's resource addresses and values.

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

run "defaults_unchanged" {
  command = plan

  # Today's default group-0 egress order: edges (lexicographic) then border,
  # each edge at its border-router router-id.
  assert {
    condition     = output.ipt_routes_primary_gws == ["198.51.100.33", "198.51.100.23", "198.51.100.50"]
    error_message = "default primary gws must be the de, pt border-router router-ids then the hub border router-id"
  }

  assert {
    condition     = output.ipt_routes_count == 2
    error_message = "default ipt_routes must keep two groups"
  }

  # Gated resources keep existing addresses (moved blocks map them to [0]).
  assert {
    condition     = routeros_ip_route.hub_ros_bypass_default[0].gateway == var.routeros_lan_gateway
    error_message = "RouterOS bypass route must be planned by default"
  }

  assert {
    condition     = routeros_ip_firewall_nat.hub_ros_masquerade[0].out_interface == var.routeros.uplink_interface
    error_message = "RouterOS masquerade must be planned by default"
  }

  assert {
    condition     = module.wireguard_kube_hub_ros[0].deployment_name == "wg-hub-ros"
    error_message = "hub-ros workload must be planned by default"
  }

  assert {
    condition     = length(local.firezone_oidc_providers) == 1
    error_message = "google OIDC provider must be configured by default"
  }

  assert {
    condition     = jsonencode([for g in output.ipt_route_groups_egress : g.egress]) == jsonencode([["de", "pt", "border"], ["border"]])
    error_message = "default route groups must be reported as roles"
  }
}

run "stand_flags_off" {
  command = plan

  variables {
    routeros_enabled      = false
    firezone_oidc_enabled = false

    routeros                           = null
    routeros_password                  = null
    hub_ros                            = null
    routeros_lan_gateway               = null
    firezone_oidc_google_client_id     = null
    firezone_oidc_google_client_secret = null
  }

  assert {
    condition     = length(routeros_ip_route.hub_ros_bypass_default) == 0 && length(routeros_ip_firewall_nat.hub_ros_masquerade) == 0
    error_message = "RouterOS resources must not be planned when routeros_enabled=false"
  }

  assert {
    condition     = length(module.wireguard_routeros_hub_ros) == 0 && length(module.wireguard_tunnel_hub_ros) == 0 && length(module.wireguard_kube_hub_ros) == 0
    error_message = "hub-ros tunnel modules must not be planned when routeros_enabled=false"
  }

  assert {
    condition     = length(local.firezone_oidc_providers) == 0
    error_message = "OIDC provider map must be empty when firezone_oidc_enabled=false"
  }
}

run "routeros_inputs_required_when_enabled" {
  command = plan

  variables {
    routeros = null
  }

  expect_failures = [var.routeros]
}

run "route_groups_twin" {
  command = plan

  variables {
    edges = {
      out1 = { ospf_router_id_peer = "198.51.100.23" }
      out2 = { ospf_router_id_peer = "198.51.100.33" }
    }
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1380
      wg_port_block = [52000, 52255]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.10"
      nodes = {
        hub  = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        out1 = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
        out2 = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      }
    }
    ipt_route_groups = [
      { egress = ["out1", "out2", "border"], rules = ["203.0.113.138/32"] },
      { egress = ["out2", "out1", "border"], rules = ["203.0.113.139/32"] },
    ]
  }

  assert {
    condition     = jsonencode([for g in output.ipt_route_groups_egress : g.egress]) == jsonencode([["out1", "out2", "border"], ["out2", "out1", "border"]])
    error_message = "route group egress roles must be reported as given"
  }

  assert {
    condition     = [for m in local.ipt_routes[0].route : m.gw] == ["198.51.100.23", "198.51.100.33", "198.51.100.50"]
    error_message = "group 0 gws must follow out1, out2, border order (each edge at its border-router router-id)"
  }

  assert {
    condition     = [for m in local.ipt_routes[1].route : m.gw] == ["198.51.100.33", "198.51.100.23", "198.51.100.50"]
    error_message = "group 1 gws must follow out2, out1, border order"
  }

  assert {
    condition     = jsonencode(local.ipt_routes[1].rules) == jsonencode(["203.0.113.139/32"])
    error_message = "group rules must be passed through"
  }
}

# Validates: a site that keeps the built-in routing (ipt_route_groups null) may
#   give no extra germany nets: the plan succeeds on the default route groups.
# Code: locals.tf::default_route_groups, locals.tf::ipt_route_groups_effective
# Assertion: the plan succeeds and the effective groups are the defaults (every
#   edge then border, catch-all rules only; the RU group on border).
# Method: Plan with ipt_route_groups = null and ipt_routes_germany_nets = []; a
#   failing plan is itself the failure (the run has no expect_failures).
run "route_groups_default_with_empty_germany_nets" {
  command = plan

  variables {
    ipt_route_groups        = null
    ipt_routes_germany_nets = []
  }

  assert {
    condition     = jsonencode(output.ipt_route_groups_egress) == jsonencode([{ egress = ["de", "pt", "border"], rules = [".*", "0.0.0.0/0"] }, { egress = ["border"], rules = ["RU", ".*\\.ru"] }])
    error_message = "with ipt_route_groups null the effective route groups must be the defaults, whatever ipt_routes_germany_nets holds"
  }
}

run "route_groups_bad_role" {
  command = plan

  variables {
    ipt_route_groups = [{ egress = ["nope"], rules = [".*"] }]
  }

  expect_failures = [var.ipt_route_groups]
}

run "route_groups_require_egress" {
  command = plan

  variables {
    ipt_route_groups = [{ egress = [], rules = [] }]
  }

  expect_failures = [var.ipt_route_groups]
}

run "route_groups_require_a_group" {
  command = plan

  variables {
    ipt_route_groups = []
  }

  expect_failures = [var.ipt_route_groups]
}

run "pod_reaper_max_unready_accepts_duration" {
  command = plan

  variables {
    pod_reaper_max_unready = "900s"
  }

  assert {
    condition     = module.garuda_k8s_hub.namespace == "garuda"
    error_message = "a pod reaper override must plan the garuda module unchanged"
  }
}

run "host_lans_default_empty" {
  command = plan

  # Empty host_lans must add no redistribute annotation and no host-LAN
  # ConfigMap anywhere. Backbone speakers still mount their own timer-only
  # ConfigMap (frr-backbone-<guest>): all of them share the one cluster.
  assert {
    condition = alltrue([
      for k in ["pt", "de"] : !contains(keys(module.garuda_guest_border_router_edge[k].annotations), "net.garuda-tunnel/redistribute")
      && module.garuda_guest_border_router_edge[k].annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-backbone-border-router-${k}"
      && length(module.garuda_guest_border_router_edge[k].configmaps) == 1
      && contains(keys(module.garuda_guest_border_router_edge[k].configmaps), "frr-backbone-border-router-${k}")
    ])
    error_message = "default edge border-routers must carry no host LAN intent, only their timer ConfigMap"
  }

  assert {
    condition = (
      !contains(keys(module.garuda_guest_border_router.annotations), "net.garuda-tunnel/redistribute")
      && module.garuda_guest_border_router.annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-backbone-border-router"
      && length(module.garuda_guest_border_router.configmaps) == 1
      && contains(keys(module.garuda_guest_border_router.configmaps), "frr-backbone-border-router")
    )
    error_message = "default hub border-router guest must carry no host LAN intent, only its timer ConfigMap"
  }
}

run "host_lans_render" {
  command = plan

  variables {
    host_lans              = { hub = "10.210.0.0/24", pt = "10.211.0.0/24" }
    firezone_client_subnet = "10.213.0.0/24"
  }

  assert {
    condition = (
      module.garuda_guest_border_router.annotations["net.garuda-tunnel/redistribute"] == "static"
      && module.garuda_guest_border_router.annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-host-lan-hub"
      && module.garuda_guest_border_router_edge["pt"].annotations["net.garuda-tunnel/redistribute"] == "static"
      && module.garuda_guest_border_router_edge["pt"].annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-host-lan-pt"
    )
    error_message = "hub and pt owner pods must redistribute static and mount their per-node host LAN snippet"
  }

  assert {
    condition     = module.garuda_guest_border_router_edge["de"].annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-backbone-border-router-de"
    error_message = "an edge without a host LAN must keep its timer-only ConfigMap"
  }

  assert {
    condition = (
      strcontains(module.garuda_guest_border_router.configmaps["frr-host-lan-hub"]["host-lan.conf"], "ip route 10.210.0.0/24 192.0.2.65\n")
      && strcontains(module.garuda_guest_border_router_edge["pt"].configmaps["frr-host-lan-pt"]["host-lan.conf"], "ip route 10.211.0.0/24 192.0.2.65\n")
      && strcontains(module.garuda_guest_border_router.configmaps["frr-host-lan-hub"]["host-lan.conf"], "ip address 169.254.1.1/32\n")
    )
    error_message = "snippet must hold the static route via the border gateway and the border alias"
  }
}

run "host_lans_reject_public_cidr" {
  command = plan

  variables {
    host_lans              = { hub = "203.0.113.0/24" }
    firezone_client_subnet = "10.213.0.0/24"
  }

  expect_failures = [var.host_lans]
}

# 10.0.0.0/7 and 192.168.0.0/15 only look private: RFC 1918 supersets that
# spill into public space are rejected like any other public CIDR.
run "host_lans_reject_lookalike_cidrs" {
  command = plan

  variables {
    host_lans              = { hub = "10.0.0.0/7", pt = "192.168.0.0/15" }
    firezone_client_subnet = "172.20.0.0/24"
  }

  expect_failures = [var.host_lans]
}

run "host_lans_reject_unknown_key" {
  command = plan

  variables {
    host_lans              = { nope = "10.210.0.0/24" }
    firezone_client_subnet = "10.213.0.0/24"
  }

  expect_failures = [var.host_lans]
}

run "host_lans_reject_overlap_with_client_subnet" {
  command = plan

  variables {
    host_lans              = { hub = "10.213.0.0/25" }
    firezone_client_subnet = "10.213.0.0/24"
  }

  expect_failures = [var.host_lans]
}

run "host_lans_reject_overlap_with_border" {
  command = plan

  variables {
    host_lans              = { hub = "192.168.0.0/16" }
    firezone_client_subnet = "10.213.0.0/24"
    border_subnet          = "192.168.7.0/24"
  }

  expect_failures = [var.host_lans]
}

run "host_lans_require_private_client_subnet" {
  command = plan

  # The fixture client subnet is 198.51.100.128/25 (not RFC 1918).
  variables {
    host_lans = { hub = "10.210.0.0/24" }
  }

  expect_failures = [var.host_lans]
}

run "host_lan_alias_must_stay_outside_border" {
  command = plan

  variables {
    host_lan_alias = "192.0.2.126"
  }

  expect_failures = [var.host_lan_alias]
}

run "host_lan_alias_must_be_an_address" {
  command = plan

  variables {
    host_lan_alias = "not-an-ip"
  }

  expect_failures = [var.host_lan_alias]
}

run "host_lan_alias_rejects_non_ipv4" {
  command = plan

  variables {
    host_lan_alias = "2001:db8::1"
  }

  expect_failures = [var.host_lan_alias]
}

# Validates: The Firezone database is addressed by one name end to end: the
# e2e output, the Cluster/release and the Secret handed to Firezone agree, on
# the Retain StorageClass.
# Code: main.tf::firezone_db, main.tf::firezone_kube (database_secret_name), outputs.tf::firezone_database
# Assertion: cluster postgres, Secret postgres-app, StorageClass local-path-retain.
# Method: Plan with defaults and inspect the module outputs and the root output.
run "firezone_database_is_one_retained_cluster" {
  command = plan

  assert {
    condition = alltrue([
      output.firezone_database.cluster_name == module.firezone_db.cluster_name,
      module.firezone_db.secret_name == "${output.firezone_database.cluster_name}-app",
      output.firezone_database.storage_class == "local-path-retain",
    ])
    error_message = "e2e output, Cluster and Firezone's Secret must name the same postgres cluster on local-path-retain."
  }
}
