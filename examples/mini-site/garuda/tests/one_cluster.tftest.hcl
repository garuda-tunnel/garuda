# Validates the one-cluster topology: a bare border-router per edge runs on the
# hub provider pair pinned to its node, hub workloads are pinned to the hub
# node, ServiceLB (the traefik LoadBalancer, hence the portal) runs on the hub
# node only, and egress roles resolve to the edge border-router router-ids. The
# mesh precondition is covered by infra_mesh.tftest.hcl.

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

  # Outside the Kube-OVN pod/service CIDRs (10.42.0.0/16, 10.43.0.0/16) so the
  # hub garuda_k8s validations pass in one-cluster mode too. The client subnet
  # is RFC 1918 because host_lans (set below) requires it.
  backbone_subnet        = "192.0.2.0/26"
  border_subnet          = "192.0.2.64/26"
  firezone_client_subnet = "10.213.0.0/24"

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

  host_lans = { hub = "10.210.0.0/24", pt = "10.211.0.0/24" }
}

# Validates: the site is one bare border-router per edge on the hub providers
# pinned to node <edge>; hub workloads pinned to the hub node; edge egress
# roles resolve to the edge border-router router-ids.
# Code: main.tf (garuda_k8s_hub.kube_ovn, border_router_edge, node = local.hub_node),
#   locals.tf (br_edges, hub_node, mtu_policy, role_gw, pinning_egress),
#   outputs.tf (egress_deployments), modules/cnpg_database (node_selector),
#   modules/cert_manager (node_selector).
# Assertion: keys(module.border_router_edge) == ["de","pt"], node annotations,
#   role_gw, site_mtu, egress_deployments, local.hub_kube_ovn, CNPG and
#   cert-manager node selectors.
# Method: Plan and inspect module outputs, locals and outputs.
run "one_cluster_topology" {
  command = plan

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

  # The hub-ros WireGuard guest exists only with RouterOS enabled (the default).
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

  # Host-LAN ConfigMaps are per node: all owner pods share the hub cluster,
  # so one name cannot carry different routes.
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
    error_message = "an edge without a host LAN mounts its timer-only ConfigMap"
  }

  # Review Focus 4: the CNPG Cluster is pinned to the hub (its volume is the
  # hub's local-path-retain directory).
  assert {
    condition     = jsonencode(local.firezone_db_node_selector) == jsonencode({ "kubernetes.io/hostname" = "hub" })
    error_message = "the Firezone database must be pinned to the hub node"
  }

  # cert-manager's ACME/DNS traffic must leave from the hub's predictable
  # address, never from an edge node.
  assert {
    condition     = jsonencode(local.cert_manager_node_selector) == jsonencode({ "kubernetes.io/hostname" = "hub" })
    error_message = "cert-manager must be pinned to the hub node"
  }

  assert {
    condition     = jsonencode(local.hub_kube_ovn) == jsonencode({ master_node = "hub", master_node_ip = "10.200.0.10", iface = "mesh0" })
    error_message = "the hub garuda_k8s must run Kube-OVN with the one_cluster master node, IP and interface"
  }

  assert {
    condition     = jsonencode(output.egress_deployments) == jsonencode({ de = "border-router-de", pt = "border-router-pt", border = "border-router" })
    error_message = "the per-edge border-routers are the egress of their role"
  }
}

# Validates: the k3s ServiceLB allow-list label sits on the hub node and on no
#   other node. With any node labelled svccontroller.k3s.cattle.io/enablelb,
#   ServiceLB hosts LoadBalancer pods (svclb-traefik, so the Firezone portal)
#   only on labelled nodes; unlabeled, it uses every node, and the portal then
#   answers on every edge's public IP too.
# Code: main.tf::kubernetes_labels.hub_service_lb (one_cluster.hub_node)
# Assertion: the resource labels Node <one_cluster.hub_node>, with exactly
#   that key, and that node is none of the edges keys.
# Method: Plan with a hub node name unlike the literal "hub" (so the label is
#   proven to follow one_cluster.hub_node, not a constant) and inspect the
#   resource (mock kubernetes.hub provider).
run "service_lb_only_on_the_hub_node" {
  command = plan

  variables {
    one_cluster = { hub_node = "k3s-hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
    infra_mesh = {
      interface     = "mesh0"
      mtu           = 1380
      wg_port_block = [52000, 52255]
      subnet        = "10.200.0.0/24"
      hub_ip        = "10.200.0.10"
      nodes = {
        k3s-hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
        pt      = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
        de      = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      }
    }
    host_lans = {}
  }

  assert {
    condition     = kubernetes_labels.hub_service_lb.metadata[0].name == var.one_cluster.hub_node
    error_message = "the ServiceLB allow-list label must sit on one_cluster.hub_node, the node the hub pins and Kube-OVN master share"
  }

  assert {
    condition     = jsonencode(kubernetes_labels.hub_service_lb.labels) == jsonencode({ "svccontroller.k3s.cattle.io/enablelb" = "true" })
    error_message = "the hub node must carry exactly svccontroller.k3s.cattle.io/enablelb=true (the k3s ServiceLB allow-list label) and no other label"
  }

  # Only the hub: the edge keys are cluster nodes too, and the labelled node
  # must not be one of them.
  assert {
    condition     = alltrue([for k in keys(var.edges) : k != kubernetes_labels.hub_service_lb.metadata[0].name])
    error_message = "no edge node may carry the ServiceLB allow-list label"
  }
}

# The child's output reads the OSPF instance, so this checks the full wiring.
run "ospf_filter_passthrough" {
  command = plan

  variables {
    routeros_enabled = true
    hub_ros = {
      hub_cidr             = "192.0.2.161/28"
      routeros_cidr        = "192.0.2.162/28"
      listen_port          = 51822
      ospf_router_id_hub   = "198.51.100.21"
      ospf_in_filter_chain = "migration-pref"
    }
  }

  assert {
    condition     = module.wireguard_routeros_hub_ros[0].ospf_in_filter_chain == "migration-pref"
    error_message = "The hub-ros OSPF instance must receive the requested filter chain."
  }
}

# Validates: backbone guests override the rendered 5/15 timers via their single
# Tier 2 ConfigMap, preserving host-LAN snippets in that same map.
# Code: locals.tf::backbone_guests, guest_frr; main.tf::garuda_guest_*.
# Assertion: every backbone guest mounts hello 10/dead 40; host-LAN owners keep
# their existing ConfigMap and route, guests without a LAN get timer-only maps.
# Method: Plan with RouterOS enabled and both host-LAN and non-host-LAN guests,
# then inspect actual guest outputs for every speaker in the shared registry.
run "backbone_timers" {
  command = plan

  variables {
    routeros_enabled = true
  }

  assert {
    condition     = module.wireguard_routeros_hub_ros[0].ospf_in_filter_chain == null
    error_message = "Without a configured filter the OSPF instance must have no input filter chain."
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
run "backbone_timers_without_hub_lan" {
  command = plan

  variables {
    host_lans = { pt = "10.211.0.0/24" }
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

# Validates: pod_mtu outside 1280..1420 is rejected at the trust boundary (the
# IPv6 minimum below, the mesh encapsulation headroom above).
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

# Validates: pod_mtu above 1420 is rejected as well.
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
    host_lans = {}
    edges = {
      "edge12345678901234567890123456789012345678" = { ospf_router_id_peer = "198.51.100.23" }
    }
  }

  expect_failures = [var.edges]
}

# Validates: an edge key becomes a nodeSelector label value
# (kubernetes.io/hostname=<key>), so it must be a DNS-1123 label; a key that
# is not would only fail at pod admission, after the release is installed.
# Code: variables.tf::edges validation
# Assertion: Plan fails on var.edges for an uppercase key.
# Method: Plan with edges = { "Out1" = ... } and expect the validation failure.
run "edges_reject_key_that_is_not_a_node_label" {
  command = plan

  variables {
    host_lans = {}
    edges     = { Out1 = { ospf_router_id_peer = "198.51.100.23" } }
  }

  expect_failures = [var.edges]
}

# Validates: the edge type carries only what the one-cluster path reads. An
# entry without hub_cidr, peer_cidr, listen_port or ospf_router_id_hub plans;
# those fields belonged to the hub↔edge WireGuard tunnel, which no longer
# exists (Step 4 grep: no reader left in the unit).
# Code: variables.tf::edges (type)
# Assertion: Plan succeeds and the edge border-router takes its router-id from
#   the only field left, ospf_router_id_peer.
# Method: Plan with minimal edges and inspect the per-edge guest intent.
run "edges_have_no_tunnel_fields" {
  command = plan

  assert {
    condition = alltrue([
      for k, e in var.edges : module.garuda_guest_border_router_edge[k].annotations["net.garuda-tunnel/router-id"] == e.ospf_router_id_peer
    ])
    error_message = "an edge entry needs only ospf_router_id_peer, and its border-router must use it as router-id"
  }
}
