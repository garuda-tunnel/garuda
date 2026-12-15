# Validates the opt-in one-cluster topology (var.one_cluster): the per-node
# WireGuard edges disappear, a bare border-router per edge runs on the hub
# provider pair pinned to its node, hub workloads are pinned to the hub node,
# and egress roles resolve to the edge border-router router-ids. The default
# (one_cluster = null) must plan today's topology unchanged (spec N1).

mock_provider "routeros" {}
mock_provider "wireguard" {}
mock_provider "tls" {}
mock_provider "dns" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "helm" {
  alias    = "edge"
  for_each = var.edges
}
mock_provider "kubernetes" {
  alias    = "edge"
  for_each = var.edges
}
mock_provider "helm" { alias = "hub" }
mock_provider "kubernetes" { alias = "hub" }

variables {
  env_slug = "mini-site"

  connection_data_hub = {
    host           = "192.0.2.1", user = "operator", connection = "ssh", network_os = "linux",
    password       = null, ssh_private_key_file = null, ssh_private_key = null,
    instance_token = "mock-hub",
  }

  connection_data_edges = {
    pt = {
      host           = "192.0.2.2", user = "operator", connection = "ssh", network_os = "linux",
      password       = null, ssh_private_key_file = null, ssh_private_key = null,
      instance_token = "mock-pt",
    }
    de = {
      host           = "192.0.2.3", user = "operator", connection = "ssh", network_os = "linux",
      password       = null, ssh_private_key_file = null, ssh_private_key = null,
      instance_token = "mock-de",
    }
  }

  cloudflare_hub = { zone_id = "fixture-zone", record_name = "hub.example.net" }
  cloudflare_edges = {
    pt = { zone_id = "fixture-zone", record_name = "pt.example.net" }
    de = { zone_id = "fixture-zone", record_name = "de.example.net" }
  }

  routeros = {
    hostname = "routeros-example", management_host = "203.0.113.1",
    user     = "admin", uplink_interface = "ether1"
  }
  routeros_password    = "admin"
  routeros_lan_gateway = "203.0.113.1"

  # Outside the Kube-OVN pod/service CIDRs (10.42.0.0/16, 10.43.0.0/16) so the
  # hub garuda_k8s validations pass in one-cluster mode too. The client subnet
  # is RFC 1918 because host_lans (set below) requires it.
  backbone_subnet        = "192.0.2.0/26"
  border_subnet          = "192.0.2.64/26"
  firezone_client_subnet = "10.213.0.0/24"

  hub_fqdn_prefix = "hub"
  base_domain     = "example.net"

  edges = {
    pt = {
      machine_type        = "e2-small"
      boot_disk_gb        = 20
      region              = "us-central1"
      zone                = "us-central1-a"
      fqdn_prefix         = "pt"
      hub_cidr            = "192.0.2.129/28"
      peer_cidr           = "192.0.2.130/28"
      listen_port         = 55820
      ospf_router_id_hub  = "198.51.100.20"
      ospf_router_id_peer = "198.51.100.23"
    }
    de = {
      machine_type        = "e2-small"
      boot_disk_gb        = 20
      region              = "europe-west3"
      zone                = "europe-west3-a"
      fqdn_prefix         = "de"
      hub_cidr            = "192.0.2.145/28"
      peer_cidr           = "192.0.2.146/28"
      listen_port         = 55821
      ospf_router_id_hub  = "198.51.100.30"
      ospf_router_id_peer = "198.51.100.33"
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

  host_lans = { hub = "10.210.0.0/24", pt = "10.211.0.0/24" }
}

# Validates: one_cluster = null keeps today's per-node clusters byte-for-byte
# (spec N1): the same module instance sets, the same MTU, the same egress
# gateways, one shared host-LAN ConfigMap name and no node pins.
# Code: main.tf (all for_each module blocks), locals.tf (mtu_policy, host_lan_configmap,
#   pinning_egress, role_gw), modules/garuda_guest (node).
# Assertion: per-edge module keys are ["de","pt"], module.border_router_edge is
#   empty, site_mtu 1330, edge gw = peer address, ConfigMap "frr-host-lan"
#   everywhere, no net.garuda-tunnel/node annotation.
# Method: Plan with defaults and inspect module keys, locals and outputs.
run "default_topology_unchanged" {
  command = plan

  assert {
    condition     = keys(module.garuda_k8s) == ["de", "pt"]
    error_message = "default topology keeps one garuda_k8s cluster per edge"
  }

  assert {
    condition     = keys(module.wireguard_kube_edge) == ["de", "pt"]
    error_message = "default topology keeps one edge-side WireGuard deployment per edge"
  }

  assert {
    condition     = keys(module.wireguard_kube_hub) == ["de", "pt"]
    error_message = "default topology keeps one hub-side WireGuard deployment per edge"
  }

  assert {
    condition     = length(module.border_router_edge) == 0
    error_message = "default topology plans no per-edge border-router"
  }

  assert {
    condition     = output.mtu_policy.site_mtu == 1330
    error_message = "default topology keeps site_mtu 1330"
  }

  assert {
    condition     = local.role_gw["pt"] == split("/", var.edges.pt.peer_cidr)[0]
    error_message = "default topology resolves an edge role to the WireGuard peer address"
  }

  assert {
    condition     = local.pinning_egress["pt"].gw == split("/", var.edges.pt.peer_cidr)[0]
    error_message = "default topology keeps pinning_egress edge gw = peer address"
  }

  assert {
    condition     = jsonencode(keys(module.garuda_guest_border_router.configmaps)) == jsonencode(["frr-host-lan"])
    error_message = "default topology keeps the shared host-LAN ConfigMap name frr-host-lan"
  }

  assert {
    condition     = jsonencode(keys(module.garuda_guest_wireguard_kube_edge["pt"].configmaps)) == jsonencode(["frr-host-lan"])
    error_message = "default topology keeps the shared host-LAN ConfigMap name on edges"
  }

  assert {
    condition     = !contains(keys(module.garuda_guest_ipt_server_kube.annotations), "net.garuda-tunnel/node")
    error_message = "default topology pins no workload to a node"
  }

  assert {
    condition = alltrue([
      for m in [module.garuda_guest_firezone_kube, module.garuda_guest_border_router, module.garuda_guest_wireguard_kube_hub["pt"], module.garuda_guest_wireguard_kube_edge["pt"]] : !contains(keys(m.annotations), "net.garuda-tunnel/node")
    ])
    error_message = "default topology pins no guest to a node"
  }

  assert {
    condition     = module.garuda_guest_border_router.annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-host-lan"
    error_message = "default topology keeps the hub border-router on frr-host-lan"
  }

  assert {
    condition     = local.hub_kube_ovn == null
    error_message = "default topology keeps the hub on flannel (kube_ovn null)"
  }

  assert {
    condition     = jsonencode(local.cert_manager_node_selector) == "{}"
    error_message = "default topology pins no cert-manager workload to a node"
  }

  assert {
    condition     = jsonencode(output.egress_deployments) == jsonencode({ de = "wg-de", pt = "wg-pt", border = "border-router" })
    error_message = "default topology reports the wg-<edge> deployments as egress"
  }
}

# Validates: one_cluster set collapses the site onto the hub cluster. No edge
# cluster, no WireGuard tunnel workload; one bare border-router per edge on the
# hub providers pinned to node <edge>; hub workloads pinned to the hub node;
# edge egress roles resolve to the edge border-router router-ids.
# Code: main.tf (garuda_k8s_hub.kube_ovn, border_router_edge, node = local.hub_node),
#   locals.tf (wg_edges, br_edges, hub_node, mtu_policy, role_gw, pinning_egress),
#   outputs.tf (egress_deployments), modules/cnpg_database (node_selector),
#   modules/cert_manager (node_selector).
# Assertion: module.garuda_k8s / wireguard_kube_edge / wireguard_kube_hub are empty,
#   keys(module.border_router_edge) == ["de","pt"], node annotations, role_gw,
#   site_mtu, egress_deployments, local.hub_kube_ovn, CNPG and cert-manager
#   node selectors.
# Method: Plan with one_cluster and inspect module outputs, locals and outputs.
run "one_cluster_topology" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
  }

  assert {
    condition     = length(module.garuda_k8s) == 0
    error_message = "one-cluster mode plans no edge garuda_k8s cluster"
  }

  assert {
    condition     = length(module.wireguard_kube_edge) == 0 && length(module.wireguard_kube_hub) == 0 && length(module.wireguard_tunnel) == 0
    error_message = "one-cluster mode plans no WireGuard tunnel key-pairs or deployments"
  }

  assert {
    condition     = length(module.garuda_guest_wireguard_kube_edge) == 0 && length(module.garuda_guest_wireguard_kube_hub) == 0
    error_message = "one-cluster mode plans no WireGuard guest intent"
  }

  assert {
    condition     = keys(module.border_router_edge) == ["de", "pt"]
    error_message = "one-cluster mode plans one bare border-router per edge"
  }

  assert {
    condition     = module.border_router_edge["pt"].deployment_name == "border-router-pt"
    error_message = "the pt edge border-router must be named border-router-pt"
  }

  assert {
    condition     = module.border_router_edge["de"].deployment_name == "border-router-de"
    error_message = "the de edge border-router must be named border-router-de"
  }

  assert {
    condition     = module.garuda_guest_border_router_edge["pt"].annotations["net.garuda-tunnel/node"] == "pt"
    error_message = "the pt edge border-router must be pinned to node pt"
  }

  assert {
    condition     = module.garuda_guest_border_router_edge["de"].annotations["net.garuda-tunnel/node"] == "de"
    error_message = "the de edge border-router must be pinned to node de"
  }

  assert {
    condition     = module.garuda_guest_ipt_server_kube.annotations["net.garuda-tunnel/node"] == "hub"
    error_message = "ipt_server must be pinned to the hub node"
  }

  assert {
    condition     = module.garuda_guest_firezone_kube.annotations["net.garuda-tunnel/node"] == "hub"
    error_message = "firezone must be pinned to the hub node"
  }

  assert {
    condition     = module.garuda_guest_border_router.annotations["net.garuda-tunnel/node"] == "hub"
    error_message = "the hub border-router must be pinned to the hub node"
  }

  assert {
    condition     = module.garuda_guest_wireguard_kube_hub_ros[0].annotations["net.garuda-tunnel/node"] == "hub"
    error_message = "the hub-ros WireGuard guest must be pinned to the hub node"
  }

  assert {
    condition     = local.role_gw["pt"] == var.edges.pt.ospf_router_id_peer
    error_message = "one-cluster mode resolves an edge role to its border-router router-id"
  }

  assert {
    condition     = local.pinning_egress["de"].gw == var.edges.de.ospf_router_id_peer
    error_message = "one-cluster mode resolves pinning_egress to the edge border-router router-id"
  }

  assert {
    condition     = local.role_gw["border"] == var.border_router.router_id && local.pinning_egress["border"].gw == var.border_router.router_id
    error_message = "the border role keeps the hub border-router router-id in one-cluster mode"
  }

  assert {
    condition     = output.mtu_policy.site_mtu == 1280
    error_message = "one-cluster mode takes site_mtu from one_cluster.pod_mtu"
  }

  # Review Focus 3: host-LAN ConfigMaps are per node in one-cluster mode (all
  # owner pods share the hub cluster, so one name cannot carry different
  # routes) and keep the shared name in the default topology.
  assert {
    condition     = jsonencode(keys(module.garuda_guest_border_router_edge["pt"].configmaps)) == jsonencode(["frr-host-lan-pt"])
    error_message = "the pt edge border-router must mount its own host-LAN ConfigMap frr-host-lan-pt"
  }

  assert {
    condition     = jsonencode(keys(module.garuda_guest_border_router.configmaps)) == jsonencode(["frr-host-lan-hub"])
    error_message = "the hub border-router must mount its own host-LAN ConfigMap frr-host-lan-hub"
  }

  assert {
    condition     = module.garuda_guest_border_router_edge["pt"].annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-host-lan-pt"
    error_message = "the pt edge border-router must reference frr-host-lan-pt in its intent"
  }

  assert {
    condition     = strcontains(module.garuda_guest_border_router_edge["pt"].configmaps["frr-host-lan-pt"]["host-lan.conf"], "ip route 10.211.0.0/24 192.0.2.65\n")
    error_message = "frr-host-lan-pt must hold the pt host LAN static route"
  }

  assert {
    condition     = module.garuda_guest_border_router_edge["de"].annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-backbone-border-router-de"
    error_message = "an edge without a host LAN mounts its timer-only ConfigMap in one-cluster mode"
  }

  # Review Focus 4: the CNPG Cluster is pinned to the hub (its volume is the
  # hub's local-path-retain directory).
  assert {
    condition     = jsonencode(local.firezone_db_node_selector) == jsonencode({ "kubernetes.io/hostname" = "hub" })
    error_message = "the Firezone database must be pinned to the hub node in one-cluster mode"
  }

  # cert-manager's ACME/DNS traffic must leave from the hub's predictable
  # address, never from an edge node.
  assert {
    condition     = jsonencode(local.cert_manager_node_selector) == jsonencode({ "kubernetes.io/hostname" = "hub" })
    error_message = "cert-manager must be pinned to the hub node in one-cluster mode"
  }

  assert {
    condition     = jsonencode(local.hub_kube_ovn) == jsonencode({ master_node = "hub", master_node_ip = "10.200.0.10", iface = "mesh0" })
    error_message = "the hub garuda_k8s must run Kube-OVN with the one_cluster master node, IP and interface"
  }

  assert {
    condition     = jsonencode(output.egress_deployments) == jsonencode({ de = "border-router-de", pt = "border-router-pt", border = "border-router" })
    error_message = "one-cluster mode reports the per-edge border-routers as egress"
  }
}

# Validates: one-cluster backbone guests override the rendered 5/15 timers via
# their single Tier 2 ConfigMap, preserving host-LAN snippets in that same map.
# Code: locals.tf::backbone_guests, guest_frr; main.tf::garuda_guest_*.
# Assertion: every backbone guest mounts hello 10/dead 40; host-LAN owners keep
# their existing ConfigMap and route, guests without a LAN get timer-only maps.
# Method: Plan with RouterOS enabled and both host-LAN and non-host-LAN guests,
# then inspect actual guest outputs for every speaker in the shared registry.
run "one_cluster_backbone_timers" {
  command = plan

  variables {
    one_cluster      = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
    routeros_enabled = true
  }

  assert {
    condition = alltrue([
      for guest in [
        for name in keys(local.backbone_guests) : merge(
          {
            ipt-server    = module.garuda_guest_ipt_server_kube
            firezone      = module.garuda_guest_firezone_kube
            border-router = module.garuda_guest_border_router
          },
          { for g in module.garuda_guest_wireguard_kube_hub_ros : "wg-hub-ros" => g },
          { for k, g in module.garuda_guest_border_router_edge : "border-router-${k}" => g },
        )[name]
        ] : length(guest.configmaps) == 1 && anytrue([
          for files in values(guest.configmaps) : try(
            strcontains(files["backbone-timers.conf"], "interface backbone\n") &&
            strcontains(files["backbone-timers.conf"], " ip ospf hello-interval 10\n") &&
            strcontains(files["backbone-timers.conf"], " ip ospf dead-interval 40\n"),
            false
          )
      ]) && try(contains(keys(guest.configmaps), guest.annotations["net.garuda-tunnel/frr-extra-configmap"]), false)
    ])
    error_message = "every backbone guest must mount hello 10/dead 40 from exactly one Tier 2 ConfigMap"
  }

  assert {
    condition = (
      jsonencode(keys(module.garuda_guest_border_router.configmaps["frr-host-lan-hub"])) == jsonencode(["backbone-timers.conf", "host-lan.conf"]) &&
      jsonencode(keys(module.garuda_guest_border_router_edge["pt"].configmaps["frr-host-lan-pt"])) == jsonencode(["backbone-timers.conf", "host-lan.conf"]) &&
      strcontains(module.garuda_guest_border_router_edge["pt"].configmaps["frr-host-lan-pt"]["host-lan.conf"], "ip route 10.211.0.0/24 192.0.2.65\n")
    )
    error_message = "timer overrides must share the host-LAN ConfigMap without dropping its route snippet"
  }

  assert {
    condition = (
      jsonencode(keys(module.garuda_guest_ipt_server_kube.configmaps)) == jsonencode(["frr-backbone-ipt-server"]) &&
      jsonencode(keys(module.garuda_guest_firezone_kube.configmaps)) == jsonencode(["frr-backbone-firezone"]) &&
      jsonencode(keys(module.garuda_guest_wireguard_kube_hub_ros[0].configmaps)) == jsonencode(["frr-backbone-wg-hub-ros"]) &&
      jsonencode(keys(module.garuda_guest_border_router_edge["de"].configmaps)) == jsonencode(["frr-backbone-border-router-de"])
    )
    error_message = "backbone guests without host LANs must get their own frr-backbone-<guest> timer ConfigMap"
  }
}

# Without a hub LAN, the border-router still needs the same backbone timers
# as every other speaker; no host-LAN route should be invented.
run "one_cluster_backbone_timers_without_hub_lan" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
    host_lans   = { pt = "10.211.0.0/24" }
  }

  assert {
    condition = (
      module.garuda_guest_border_router.annotations["net.garuda-tunnel/frr-extra-configmap"] == "frr-backbone-border-router" &&
      jsonencode(keys(module.garuda_guest_border_router.configmaps)) == jsonencode(["frr-backbone-border-router"]) &&
      jsonencode(keys(module.garuda_guest_border_router.configmaps["frr-backbone-border-router"])) == jsonencode(["backbone-timers.conf"]) &&
      strcontains(module.garuda_guest_border_router.configmaps["frr-backbone-border-router"]["backbone-timers.conf"], " ip ospf hello-interval 10\n") &&
      strcontains(module.garuda_guest_border_router.configmaps["frr-backbone-border-router"]["backbone-timers.conf"], " ip ospf dead-interval 40\n")
    )
    error_message = "without a hub LAN, the hub border-router must mount only backbone-timers.conf from frr-backbone-border-router"
  }
}

# Validates: per-node clusters retain their existing Tier 2 inputs, including
# no extra ConfigMap on Firezone/ipt-server and only host-lan.conf on LAN owners.
# Code: locals.tf::guest_frr, host_lan_frr; main.tf::garuda_guest_*.
# Assertion: no timer override or extra ConfigMap in default per-node mode.
# Method: Plan without one_cluster and inspect the effective guest inputs.
run "default_backbone_timers_unchanged" {
  command = plan

  assert {
    condition = (
      length(module.garuda_guest_ipt_server_kube.configmaps) == 0 &&
      length(module.garuda_guest_firezone_kube.configmaps) == 0 &&
      jsonencode(keys(module.garuda_guest_border_router.configmaps["frr-host-lan"])) == jsonencode(["host-lan.conf"]) &&
      jsonencode(keys(module.garuda_guest_wireguard_kube_edge["pt"].configmaps["frr-host-lan"])) == jsonencode(["host-lan.conf"])
    )
    error_message = "default per-node topology must keep its original Tier 2 ConfigMap inputs"
  }
}

# Validates: pod_mtu below the WireGuard-in-mesh floor is rejected at the trust
# boundary (Kube-OVN Geneve needs headroom above 1280).
# Code: variables.tf::one_cluster validation
# Assertion: Plan fails on var.one_cluster.
# Method: Plan with pod_mtu = 1279 and expect the variable validation failure.
run "one_cluster_rejects_small_pod_mtu" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1279 }
  }

  expect_failures = [var.one_cluster]
}

# Validates: pod_mtu above the mesh MTU ceiling is rejected as well.
# Code: variables.tf::one_cluster validation
# Assertion: Plan fails on var.one_cluster with pod_mtu = 1421.
# Method: Plan and expect the variable validation failure.
run "one_cluster_rejects_large_pod_mtu" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1421 }
  }

  expect_failures = [var.one_cluster]
}

# Validates: the hub node name must be usable as a nodeSelector label value
# (garuda_guest.node contract) and the hub IP must be IPv4 (Kube-OVN
# MASTER_NODES); both are rejected at the site boundary, not deep in a module.
# Code: variables.tf::one_cluster validation
# Assertion: Plan fails on var.one_cluster.
# Method: Plan with an overlong node name, then with an IPv6 hub IP.
run "one_cluster_rejects_bad_hub_node_name" {
  command = plan

  variables {
    one_cluster = { hub_node = "Hub_Node", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
  }

  expect_failures = [var.one_cluster]
}

run "one_cluster_rejects_ipv6_hub_node_ip" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "2001:db8::10", mesh_interface = "mesh0", pod_mtu = 1280 }
  }

  expect_failures = [var.one_cluster]
}

run "one_cluster_rejects_bad_mesh_interface" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh-0", pod_mtu = 1280 }
  }

  expect_failures = [var.one_cluster]
}

# The 14-character border-router- prefix leaves 39 characters for an edge key.
run "one_cluster_rejects_overlong_edge_release_name" {
  command = plan

  variables {
    one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
    host_lans   = {}
    edges = {
      "edge12345678901234567890123456789012345678" = {
        machine_type       = "e2-small", boot_disk_gb = 20, region = "us-central1",
        zone               = "us-central1-a", fqdn_prefix = "edge",
        hub_cidr           = "192.0.2.129/28", peer_cidr = "192.0.2.130/28", listen_port = 55820,
        ospf_router_id_hub = "198.51.100.20", ospf_router_id_peer = "198.51.100.23",
      }
    }
  }

  expect_failures = [var.edges]
}
