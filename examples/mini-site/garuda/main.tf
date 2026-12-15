locals {
  # site_mtu: the WireGuard tunnel overhead (default) or the mesh encapsulation
  # headroom the infra unit reports as one_cluster.pod_mtu.
  mtu_policy = {
    site_mtu = var.one_cluster == null ? 1330 : var.one_cluster.pod_mtu
  }

  # Garuda chart version deployed via module.garuda_k8s_*.
  # Derived from modules/garuda_k8s/charts/garuda/Chart.yaml (single source of truth)
  # so the profile-rev hash always tracks the actually-deployed chart and cannot go stale.
  garuda_chart_version = module.garuda_k8s_hub.chart_version

  firezone_database = {
    namespace     = module.garuda_k8s_hub.namespace
    cluster_name  = "postgres"
    storage_class = module.cnpg_operator.storage_class_name
  }
}

# --- WireGuard tunnel key-pairs (one tunnel object per edge) ---

module "wireguard_tunnel" {
  for_each = local.wg_edges

  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//tunnel?ref=v1.2.0"

  name     = "wg_${each.key}"
  env_slug = var.env_slug
  subnet   = local.tunnel_facts[each.key].subnet_cidr
  peers = {
    core = {
      address       = each.value.hub_cidr
      listen_port   = each.value.listen_port
      endpoint_host = var.cloudflare_hub.record_name
    }
    edge = {
      address       = each.value.peer_cidr
      listen_port   = each.value.listen_port
      endpoint_host = var.cloudflare_edges[each.key].record_name
    }
  }
}

# --- Kubernetes namespace and CNI bootstrap: edges ---
# One instanced module over var.edges. Each instance receives its own
# helm.edge[<slug>] / kubernetes.edge[<slug>] provider from providers.tf.
# Adding a third edge is now a single var.edges (inputs.tfvars.yaml) entry.

module "garuda_k8s" {
  for_each = local.wg_edges
  source   = "./modules/garuda_k8s"

  providers = {
    helm       = helm.edge[each.key]
    kubernetes = kubernetes.edge[each.key]
  }

  namespace              = "garuda"
  backbone_subnet        = var.backbone_subnet
  border_subnet          = var.border_subnet
  mtu_policy             = local.mtu_policy
  pod_reaper_max_unready = var.pod_reaper_max_unready
  oci_prefix             = var.oci_prefix
}

# --- garuda_guest intent for edge WireGuard workloads ---
# Edge wg: ospf-router profile. Edge WireGuard workloads do NOT originate a default
# route — prod ground truth confirms ONLY ipt-server (transit-provider) originates the
# default (docs/artifacts/2026-06-25-vxxlcx-prod-frr-ground-truth.md §2 / Q4). The
# earlier default_originate="true" (disproven spec §14 #7) is removed.

module "garuda_guest_wireguard_kube_edge" {
  for_each = local.wg_edges
  source   = "./modules/garuda_guest"

  profile              = "ospf-router"
  garuda_chart_version = local.garuda_chart_version
  ospf_router_id       = each.value.ospf_router_id_peer
  networks             = ["backbone", "border"]
  mtu_policy           = local.mtu_policy # hash-only: rolls the pods when the border NAD MTU changes
  interfaces           = module.wireguard_tunnel[each.key].peers["edge"].kernel_ifname

  redistribute        = lookup(local.host_lan_frr, each.key, local.host_lan_frr_none).redistribute
  frr_extra_configmap = lookup(local.host_lan_frr, each.key, local.host_lan_frr_none).frr_extra_configmap
  configmaps          = lookup(local.host_lan_frr, each.key, local.host_lan_frr_none).configmaps
}

# --- WireGuard Kubernetes workloads: edge side (one deployment per edge) ---

module "wireguard_kube_edge" {
  for_each = local.wg_edges
  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//kube?ref=v4.0.2"
  # renovate: datasource=docker depName=charts/wireguard
  chart_version = "4.0.2"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.edge[each.key]
    kubernetes = kubernetes.edge[each.key]
  }

  namespace       = module.garuda_k8s[each.key].namespace
  name            = "wg-${each.key}"
  self            = module.wireguard_tunnel[each.key].peers["edge"]
  remote          = module.wireguard_tunnel[each.key].peers["core"]
  wireguard_image = var.wireguard_image
  annotations     = module.garuda_guest_wireguard_kube_edge[each.key].annotations
  labels          = module.garuda_guest_wireguard_kube_edge[each.key].labels
  configmaps      = module.garuda_guest_wireguard_kube_edge[each.key].configmaps
  mtu_policy      = local.mtu_policy
  # No depends_on: module.garuda_k8s[each.key].namespace already builds a
  # per-edge dependency. A module-wide depends_on=[module.garuda_k8s] would
  # serialize every edge against every namespace — do NOT add it.
}

# --- WireGuard tunnel key-pair for hub-ros (RouterOS <-> hub) ---

module "wireguard_tunnel_hub_ros" {
  count = var.routeros_enabled ? 1 : 0
  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//tunnel?ref=v1.2.0"

  name     = "wg_hub_ros"
  env_slug = var.env_slug
  subnet   = local.hub_ros_facts.subnet_cidr
  peers = {
    core = {
      address       = var.hub_ros.hub_cidr
      listen_port   = var.hub_ros.listen_port
      endpoint_host = var.cloudflare_hub.record_name
    }
    edge = {
      address       = var.hub_ros.routeros_cidr
      listen_port   = var.hub_ros.listen_port
      endpoint_host = var.routeros.management_host
    }
  }
}

# --- WireGuard RouterOS module: RouterOS side of hub-ros tunnel ---

module "wireguard_routeros_hub_ros" {
  count = var.routeros_enabled ? 1 : 0
  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//routeros?ref=v2.0.0"

  hostname       = var.routeros.hostname
  self           = module.wireguard_tunnel_hub_ros[0].peers["edge"]
  remote         = module.wireguard_tunnel_hub_ros[0].peers["core"]
  subnet         = local.hub_ros_facts.subnet_cidr
  allowed_nets   = ["0.0.0.0/0", "224.0.0.0/4"]
  interface_list = "LAN"
  mtu_policy     = local.mtu_policy

  ospf_router_id = split("/", var.hub_ros.routeros_cidr)[0]
  ospf_area      = "0.0.0.0"
}

# Default route into the hub-ros bypass routing table. Without this route,
# the per-tunnel PBR rule installed by the endpoint sync script has no nexthop
# and the WG handshake packets are dropped.
resource "routeros_ip_route" "hub_ros_bypass_default" {
  count         = var.routeros_enabled ? 1 : 0
  dst_address   = "0.0.0.0/0"
  gateway       = var.routeros_lan_gateway
  routing_table = module.wireguard_routeros_hub_ros[0].bypass_table_name
  comment       = "garuda: WG handshake bypass default for wg_hub_ros"
}

# --- RouterOS masquerade for VPN -> LAN traffic ---

resource "routeros_ip_firewall_nat" "hub_ros_masquerade" {
  count         = var.routeros_enabled ? 1 : 0
  chain         = "srcnat"
  action        = "masquerade"
  out_interface = var.routeros.uplink_interface
  comment       = "garuda: masquerade VPN -> LAN"

  depends_on = [module.wireguard_routeros_hub_ros]
}

# --- Hub-side k3s namespace and CNI bootstrap ---

module "garuda_k8s_hub" {
  source = "./modules/garuda_k8s"

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace              = "garuda"
  backbone_subnet        = var.backbone_subnet
  border_subnet          = var.border_subnet
  mtu_policy             = local.mtu_policy
  pod_reaper_max_unready = var.pod_reaper_max_unready
  oci_prefix             = var.oci_prefix
  # One cluster over the host mesh: Kube-OVN primary CNI; null keeps flannel.
  kube_ovn = local.hub_kube_ovn
}

# --- garuda_guest intent for hub-side edge WireGuard workloads (per edge) ---
# Hub-side wg: ospf-router profile; runs OSPF on backbone + per-edge tunnel iface.
# No default_originate (hub does not inject a default route into OSPF).

module "garuda_guest_wireguard_kube_hub" {
  for_each = local.wg_edges
  source   = "./modules/garuda_guest"

  profile              = "ospf-router"
  garuda_chart_version = local.garuda_chart_version
  ospf_router_id       = each.value.ospf_router_id_hub
  networks             = ["backbone", "border"]
  mtu_policy           = local.mtu_policy # hash-only: rolls the pods when the border NAD MTU changes
  interfaces           = "backbone,${module.wireguard_tunnel[each.key].peers["core"].kernel_ifname}"
}

# --- Hub-side WireGuard kube deployments (one per edge tunnel) ---

module "wireguard_kube_hub" {
  for_each = local.wg_edges
  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//kube?ref=v4.0.2"
  # renovate: datasource=docker depName=charts/wireguard
  chart_version = "4.0.2"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace       = module.garuda_k8s_hub.namespace
  name            = "wg-${each.key}"
  self            = module.wireguard_tunnel[each.key].peers["core"]
  remote          = module.wireguard_tunnel[each.key].peers["edge"]
  wireguard_image = var.wireguard_image
  annotations     = module.garuda_guest_wireguard_kube_hub[each.key].annotations
  labels          = module.garuda_guest_wireguard_kube_hub[each.key].labels
  configmaps      = module.garuda_guest_wireguard_kube_hub[each.key].configmaps
  mtu_policy      = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}

# --- garuda_guest intent for hub-ros WireGuard workload ---
# Hub-ros: ospf-router profile; redistributes kernel routes so RouterOS learns
# backbone subnets via OSPF. Transit consumer (PBR) for RouterOS traffic.

module "garuda_guest_wireguard_kube_hub_ros" {
  count  = var.routeros_enabled ? 1 : 0
  source = "./modules/garuda_guest"

  profile              = "ospf-router"
  garuda_chart_version = local.garuda_chart_version
  ospf_router_id       = var.hub_ros.ospf_router_id_hub
  networks             = ["backbone"]
  interfaces           = "backbone,${module.wireguard_tunnel_hub_ros[0].peers["core"].kernel_ifname}"
  redistribute         = "kernel"
  transit_interfaces   = "wg-hub-ros"

  frr_extra_configmap = local.guest_frr["wg-hub-ros"].frr_extra_configmap
  configmaps          = local.guest_frr["wg-hub-ros"].configmaps

  # Pin to the hub node in one-cluster mode ("" = no pin).
  node = local.hub_node
}

# --- Hub-side WireGuard kube deployment for RouterOS tunnel ---

module "wireguard_kube_hub_ros" {
  count = var.routeros_enabled ? 1 : 0
  # renovate: datasource=gitlab-tags depName=garuda/wireguard
  source = "git::${var.sources_prefix}/wireguard.git//kube?ref=v4.0.2"
  # renovate: datasource=docker depName=charts/wireguard
  chart_version = "4.0.2"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace       = module.garuda_k8s_hub.namespace
  name            = "wg-hub-ros"
  self            = module.wireguard_tunnel_hub_ros[0].peers["core"]
  remote          = module.wireguard_tunnel_hub_ros[0].peers["edge"]
  wireguard_image = var.wireguard_image
  annotations     = module.garuda_guest_wireguard_kube_hub_ros[0].annotations
  labels          = module.garuda_guest_wireguard_kube_hub_ros[0].labels
  configmaps      = module.garuda_guest_wireguard_kube_hub_ros[0].configmaps
  mtu_policy      = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}

# --- cert-manager (hub) ---

module "cert_manager" {
  source = "./modules/cert_manager"

  providers = {
    helm = helm.hub
  }

  email                         = var.cert_manager_email
  acme_server                   = var.cert_manager_acme_server
  allow_reserved_contact_domain = var.cert_manager_allow_reserved_contact_domain
  solver                        = var.cert_manager_solver
  rfc2136                       = var.cert_manager_rfc2136
  acme_ca_bundle                = var.cert_manager_acme_ca_bundle
  extra_args                    = var.cert_manager_extra_args
  node_selector                 = local.cert_manager_node_selector

  depends_on = [module.garuda_k8s_hub]
}

# --- Gateway API platform (hub) ---

module "k8s_gateway_bootstrap" {
  source = "./modules/k8s_gateway_bootstrap"

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace           = "gateway-system"
  gateway_class_name  = "traefik"
  cluster_issuer_name = module.cert_manager.cluster_issuer_name
  # cert_secret_name is derived as "<name>-tls" to keep the secret
  # identity in lockstep with the listener identity, so a consumer can look
  # up the issued cert by name.
  hostnames = [for entry in [
    { name = "hub", hostname = local.firezone_fqdn },
  ] : merge(entry, { cert_secret_name = "${entry.name}-tls" })]

  depends_on = [module.cert_manager]
}

# --- garuda_guest intent for Firezone workload ---
# Firezone: ospf-router profile; redistributes connected+kernel routes.
# PBR transit consumer for Firezone client traffic (transit_interfaces=wg-firezone).
# wg-firezone is a kernel WireGuard interface (not a Multus NAD); it is NOT in
# workload_nads. Firezone needs backbone (OSPF mesh) + border (ISP egress).

module "garuda_guest_firezone_kube" {
  source = "./modules/garuda_guest"

  profile              = "ospf-router"
  garuda_chart_version = local.garuda_chart_version
  ospf_router_id       = var.ospf_router_ids.firezone
  networks             = ["backbone", "border"]
  mtu_policy           = local.mtu_policy # hash-only: rolls the pods when the border NAD MTU changes
  interfaces           = "backbone,wg-firezone"
  passive_interfaces   = "wg-firezone"
  redistribute         = "connected,kernel"
  transit_interfaces   = "wg-firezone"

  frr_extra_configmap = local.guest_frr["firezone"].frr_extra_configmap
  configmaps          = local.guest_frr["firezone"].configmaps

  # Pin to the hub node in one-cluster mode ("" = no pin).
  node = local.hub_node
}

# --- Firezone database (hub, CNPG) ---

module "cnpg_operator" {
  source = "./modules/cnpg_operator"
  # renovate: datasource=docker depName=ghcr.io/cloudnative-pg/charts/cloudnative-pg
  chart_version = "0.29.1"

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  depends_on = [module.garuda_k8s_hub]
}

module "firezone_db" {
  source = "./modules/cnpg_database"
  # renovate: datasource=docker depName=ghcr.io/cloudnative-pg/charts/cluster
  chart_version = "0.9.0"
  # renovate: datasource=docker depName=ghcr.io/cloudnative-pg/postgresql versioning=regex:^(?<major>\d+)\.(?<minor>\d+)-(?<patch>\d{12})-(?<compatibility>[^-]+-[^-]+)$
  image = "ghcr.io/cloudnative-pg/postgresql:17.11-202611020810-standard-trixie@sha256:4d0aac315c4d8c3202252bd06fea83b16951cc57234a7b610eeaa382ff4482d0"

  providers = {
    helm = helm.hub
  }

  namespace     = local.firezone_database.namespace
  name          = local.firezone_database.cluster_name
  database      = "firezone"
  owner         = "firezone"
  storage_class = local.firezone_database.storage_class
  # One cluster: keep the data volume on the hub node ({} = no pin).
  node_selector = local.firezone_db_node_selector
}

# --- Firezone (hub, k8s) ---

module "firezone_kube" {
  # renovate: datasource=gitlab-tags depName=garuda/firezone
  source = "git::${var.sources_prefix}/firezone.git//kube?ref=v5.0.3"
  # renovate: datasource=docker depName=charts/firezone
  chart_version = "5.0.3"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace      = module.garuda_k8s_hub.namespace
  firezone_image = var.fz_firezone_image
  server_fqdn    = local.firezone_fqdn
  admin_email    = local.firezone_facts.admin_email
  admin_password = local.firezone_facts.admin_password
  client_subnet  = local.firezone_facts.client_subnet
  mtu_policy     = local.mtu_policy
  gateway_ref = {
    name      = module.k8s_gateway_bootstrap.gateway_name
    namespace = module.k8s_gateway_bootstrap.gateway_namespace
  }
  annotations = module.garuda_guest_firezone_kube.annotations
  labels      = module.garuda_guest_firezone_kube.labels
  configmaps  = module.garuda_guest_firezone_kube.configmaps
  ospf        = null

  database_secret_name  = module.firezone_db.secret_name
  encryption_secrets    = var.firezone_encryption_secrets
  wireguard_private_key = var.firezone_wireguard_private_key

  oidc_providers = local.firezone_oidc_providers

  depends_on = [module.garuda_k8s_hub, module.cert_manager, module.k8s_gateway_bootstrap, module.firezone_db]
}

# --- garuda_guest intent for ipt_server workload ---
# ipt_server: transit-provider profile. transit_interfaces MUST be empty (XOR invariant).
# The MAP injects the frr-sidecar with PBR_TRANSIT_TAG=201 at pod admission.

module "garuda_guest_ipt_server_kube" {
  source = "./modules/garuda_guest"

  profile              = "transit-provider"
  garuda_chart_version = local.garuda_chart_version
  ospf_router_id       = var.ospf_router_ids.ipt_server
  networks             = ["backbone"]
  interfaces           = "backbone"
  # transit_interfaces intentionally absent: XOR with profile=transit-provider

  frr_extra_configmap = local.guest_frr["ipt-server"].frr_extra_configmap
  configmaps          = local.guest_frr["ipt-server"].configmaps

  # Pin to the hub node in one-cluster mode ("" = no pin).
  node = local.hub_node
}

# --- ipt_server (hub, k8s) ---

module "ipt_server_kube" {
  # renovate: datasource=gitlab-tags depName=garuda/router
  source = "git::${var.sources_prefix}/router.git//kube?ref=v2.0.3"
  # renovate: datasource=docker depName=charts/ipt-server
  chart_version = "2.0.3"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace        = module.garuda_k8s_hub.namespace
  ipt_server_image = var.ipt_server_image
  powerdns_image   = var.ipt_powerdns_image
  # Raw PowerDNS Recursor YAML drop-in (router >= v1.3.0); "" adds nothing.
  powerdns_extra_config = var.ipt_powerdns_extra_config
  routes                = local.ipt_routes
  nic_attach            = ["backbone"]
  pbr_interfaces        = ["backbone"]
  pinning_egress        = local.pinning_egress
  annotations           = module.garuda_guest_ipt_server_kube.annotations
  labels                = module.garuda_guest_ipt_server_kube.labels
  configmaps            = module.garuda_guest_ipt_server_kube.configmaps
  ospf                  = null
  mtu_policy            = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}

# --- garuda_guest intent for border_router workload ---
# Border: border profile. No interfaces/redistribute; egress-setup init container
# uses ospf.router_id passed directly to the border_router module (Decision #5 exception).

module "garuda_guest_border_router" {
  source = "./modules/garuda_guest"

  profile              = "border"
  garuda_chart_version = local.garuda_chart_version
  networks             = ["backbone", "border"]
  mtu_policy           = local.mtu_policy # hash-only: rolls the pods when the border NAD MTU changes
  # border runs OSPF on backbone; router-id flows to the net.garuda-tunnel/router-id
  # annotation -> MAP ROUTER_ID env -> frr-sidecar (border profile template ${ROUTER_ID}).
  # Same value also passed to the guest module's ospf{} for the egress-setup initContainer.
  ospf_router_id = var.border_router.router_id

  redistribute        = local.guest_frr["border-router"].redistribute
  frr_extra_configmap = local.guest_frr["border-router"].frr_extra_configmap
  configmaps          = local.guest_frr["border-router"].configmaps

  # Pin to the hub node in one-cluster mode ("" = no pin).
  node = local.hub_node
}

# --- Local border egress (hub) ---
# border_router is "a WireGuard pod without the tunnel": it owns the local
# border egress (dummy0 /32 advertised via OSPF, default via the discovered
# border gateway, masquerade) so ipt_server can route RU/local traffic to it via
# gw=<router_id> instead of the broken gateway-less dev=border nexthop.
module "border_router" {
  # renovate: datasource=gitlab-tags depName=garuda/border-router
  source = "git::${var.sources_prefix}/border-router.git?ref=v2.0.2"
  # renovate: datasource=docker depName=charts/border-router
  chart_version = "2.0.2"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace   = module.garuda_k8s_hub.namespace
  name        = "border-router"
  image       = var.border_router_image
  annotations = module.garuda_guest_border_router.annotations
  labels      = module.garuda_guest_border_router.labels
  configmaps  = module.garuda_guest_border_router.configmaps
  # border_router keeps ospf.router_id for the workload-native egress-setup
  # init container (BR_ADDRESS derivation). Decision #5 exception.
  ospf       = { router_id = var.border_router.router_id }
  mtu_policy = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}

# --- garuda_guest intent for the per-edge border-router workloads (one cluster) ---
# One cluster only (local.br_edges): the WireGuard pod that used to own an edge's
# border interface is gone, so a bare border-router on that edge's node takes
# over. Border profile, host-LAN Tier 2 snippet for its node, pinned to node <k>
# (the edge key is the node's k3s name). Router-id = ospf_router_id_peer: the
# per-node topology already advertises this /32 from the edge, so ipt_server
# keeps the same next-hop for that role.

module "garuda_guest_border_router_edge" {
  for_each = local.br_edges
  source   = "./modules/garuda_guest"

  profile              = "border"
  garuda_chart_version = local.garuda_chart_version
  networks             = ["backbone", "border"]
  mtu_policy           = local.mtu_policy # hash-only: rolls the pods when the border NAD MTU changes
  ospf_router_id       = each.value.ospf_router_id_peer

  redistribute        = local.guest_frr["border-router-${each.key}"].redistribute
  frr_extra_configmap = local.guest_frr["border-router-${each.key}"].frr_extra_configmap
  configmaps          = local.guest_frr["border-router-${each.key}"].configmaps

  node = each.key
}

# --- Per-edge border egress (one cluster; on the hub cluster, pinned to the edge node) ---
# Same contract as module.border_router, for an edge: owns the node's local
# border egress (dummy0 /32 advertised via OSPF, default via the discovered
# border gateway, masquerade) so ipt_server routes that edge's traffic to it
# via gw=<router_id>.
module "border_router_edge" {
  for_each = local.br_edges
  # renovate: datasource=gitlab-tags depName=garuda/border-router
  source = "git::${var.sources_prefix}/border-router.git?ref=v2.0.2"
  # renovate: datasource=docker depName=charts/border-router
  chart_version = "2.0.2"
  oci_prefix    = var.oci_prefix

  providers = {
    helm       = helm.hub
    kubernetes = kubernetes.hub
  }

  namespace   = module.garuda_k8s_hub.namespace
  name        = "border-router-${each.key}"
  image       = var.border_router_image
  annotations = module.garuda_guest_border_router_edge[each.key].annotations
  labels      = module.garuda_guest_border_router_edge[each.key].labels
  configmaps  = module.garuda_guest_border_router_edge[each.key].configmaps
  ospf        = { router_id = each.value.ospf_router_id_peer }
  mtu_policy  = local.mtu_policy

  depends_on = [module.garuda_k8s_hub]
}

# --- Address migration for the opt-out flag ---
# routeros_enabled gates pre-existing resources with `count`, which renames
# their addresses (x -> x[0]). These moved blocks keep existing state attached,
# so default (flags on) plans show no destroy/create.

moved {
  from = module.wireguard_tunnel_hub_ros
  to   = module.wireguard_tunnel_hub_ros[0]
}

moved {
  from = module.wireguard_routeros_hub_ros
  to   = module.wireguard_routeros_hub_ros[0]
}

moved {
  from = routeros_ip_route.hub_ros_bypass_default
  to   = routeros_ip_route.hub_ros_bypass_default[0]
}

moved {
  from = routeros_ip_firewall_nat.hub_ros_masquerade
  to   = routeros_ip_firewall_nat.hub_ros_masquerade[0]
}

moved {
  from = module.garuda_guest_wireguard_kube_hub_ros
  to   = module.garuda_guest_wireguard_kube_hub_ros[0]
}

moved {
  from = module.wireguard_kube_hub_ros
  to   = module.wireguard_kube_hub_ros[0]
}
