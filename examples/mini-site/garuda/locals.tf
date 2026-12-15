locals {
  # --- Topology selection (var.one_cluster). ---
  # Default (null): per-node clusters, a WireGuard tunnel per edge. One cluster:
  # everything runs on the hub provider pair; a bare border-router per edge
  # replaces the tunnel; workloads are pinned to nodes (hub garuda_k8s in
  # Kube-OVN mode). The edge key of a border-router is its node's k3s name.
  hub_node = var.one_cluster == null ? "" : var.one_cluster.hub_node
  wg_edges = var.one_cluster == null ? var.edges : {}
  br_edges = var.one_cluster == null ? {} : var.edges

  # --- Hub FQDN derived from hub_fqdn_prefix + base_domain. ---
  # Shared by Firezone (server_url) and the platform gateway listener.
  hub_fqdn      = "${var.hub_fqdn_prefix}.${var.base_domain}"
  firezone_fqdn = local.hub_fqdn

  # --- Tunnel facts: one subnet_cidr per edge (fed to wireguard_tunnel.subnet). ---
  tunnel_facts = {
    for k, e in var.edges : k => {
      subnet_cidr = "${cidrhost(e.hub_cidr, 0)}/${split("/", e.hub_cidr)[1]}"
    }
  }

  # --- Hub-ros tunnel facts (RouterOS <-> hub). subnet_cidr only. ---
  # Null when routeros_enabled=false (var.hub_ros may then be null); every
  # consumer is count-gated on routeros_enabled.
  hub_ros_facts = var.routeros_enabled ? {
    subnet_cidr = "${cidrhost(var.hub_ros.hub_cidr, 0)}/${split("/", var.hub_ros.hub_cidr)[1]}"
  } : null

  # --- Firezone workload facts. ---
  firezone_facts = {
    admin_email    = var.firezone_admin_email
    admin_password = var.firezone_admin_password
    client_subnet  = var.firezone_client_subnet
  }

  # Tier 2 follows the profile's 5/15 timers; 10/40 tolerates mesh rerouting.
  backbone_timers = var.one_cluster == null ? {} : {
    "backbone-timers.conf" = templatefile("${path.module}/templates/backbone-timers.conf.tftpl", {})
  }
  # Backbone speakers -> host-LAN owner key (empty when not a LAN owner).
  backbone_guests = merge(
    { ipt-server = "", firezone = "", border-router = "hub" },
    var.routeros_enabled ? { wg-hub-ros = "" } : {},
    { for k in keys(local.br_edges) : "border-router-${k}" => k },
  )

  # --- Host LANs (var.host_lans). ---
  # FRR Tier 2 snippet per owner pod: static route to the LAN via the border gateway (the node) and
  # var.host_lan_alias on border, so the node can route the Firezone client subnet back to a stable
  # address. The alias is outside border_subnet: host-local IPAM never allocates it.
  #
  # One ConfigMap name per node in one-cluster mode: every owner pod then shares
  # the hub cluster and namespace, so one name cannot carry different routes.
  # Per-node clusters keep the single shared name.
  host_lan_configmap = { for n in keys(var.host_lans) : n => (var.one_cluster == null ? "frr-host-lan" : "frr-host-lan-${n}") }
  host_lan_alias     = "${var.host_lan_alias}/32"
  host_lan_frr = {
    for k, lan in var.host_lans : k => {
      redistribute        = "static"
      frr_extra_configmap = local.host_lan_configmap[k]
      configmaps = {
        (local.host_lan_configmap[k]) = merge({
          "host-lan.conf" = templatefile("${path.module}/templates/host-lan.conf.tftpl", {
            lan   = lan
            gw    = cidrhost(var.border_subnet, 1)
            alias = local.host_lan_alias
          })
        }, local.backbone_timers)
      }
    }
  }
  host_lan_frr_none = { redistribute = "", frr_extra_configmap = "", configmaps = {} }
  # Resolve Tier 2 once per speaker: LAN owners share their route and timers in
  # one map; other speakers get timers only in one-cluster mode.
  guest_frr = {
    for guest, lan_owner in local.backbone_guests : guest => lookup(
      local.host_lan_frr, lan_owner, var.one_cluster == null ? local.host_lan_frr_none : {
        redistribute        = ""
        frr_extra_configmap = "frr-backbone-${guest}"
        configmaps          = { ("frr-backbone-${guest}") = local.backbone_timers }
      }
    )
  }

  # Edge egress next-hop: the WireGuard peer address (per-node clusters, the
  # tunnel is the edge's border interface) or, in one cluster, the router-id of
  # the edge's border-router, which advertises its dummy0 /32 into OSPF from the
  # edge node (same loopback-as-router-id contract as the hub border_router).
  edge_gw = { for k, e in var.edges : k => (var.one_cluster == null ? split("/", e.peer_cidr)[0] : e.ospf_router_id_peer) }

  # --- ipt_server pinning_egress: one entry per edge + the local border. ---
  # gw = edge next-hop (edge_gw); gw = border_router router-id for local egress.
  pinning_egress = merge(
    { for k, e in var.edges : k => { gw = local.edge_gw[k] } },
    { border = { gw = var.border_router.router_id } },
  )

  # --- Route groups (roles): primary -> fallback. ---
  # A role is an edge key or "border". The default egress order follows
  # var.edges iteration (lexicographic by key): de -> pt -> border. The
  # last-resort fallback and the RU group both target border_router via
  # gw=<router_id> (was dev=border, which used a gateway-less nexthop and dropped
  # off-link RU destinations — see the spec Problem section).
  default_route_groups = [
    {
      egress = concat(keys(var.edges), ["border"])
      rules = concat(
        [
          ".*",
          "0.0.0.0/0",
        ],
        var.ipt_routes_germany_nets,
      )
    },
    {
      egress = ["border"]
      rules = [
        "RU",
        ".*\\.ru",
      ]
    },
  ]

  ipt_route_groups_effective = var.ipt_route_groups != null ? var.ipt_route_groups : local.default_route_groups

  # role -> next-hop: edge_gw (peer address or edge border-router router-id),
  # or the border_router router-id.
  role_gw = merge(
    local.edge_gw,
    { border = var.border_router.router_id },
  )

  # --- ipt_routes: role groups resolved to gateways for ipt_server. ---
  ipt_routes = [
    for g in local.ipt_route_groups_effective : {
      route = [for r in g.egress : { gw = local.role_gw[r] }]
      rules = g.rules
    }
  ]

  # --- Firezone OIDC providers: empty map disables OIDC entirely. ---
  # One-element-list for-expression: the client id/secret (null when OIDC is
  # off) are only touched when enabled, and no conditional type unification.
  firezone_oidc_providers = {
    for k in(var.firezone_oidc_enabled ? ["google"] : []) : k => {
      client_id     = var.firezone_oidc_google_client_id
      client_secret = var.firezone_oidc_google_client_secret
      label         = "Google"
    }
  }

  # --- Tunnel state -> per-node materialized kubeconfig paths ---
  # garuda-tunnel runs `kube_targets` with `daemon.materialize=true`
  # and writes one patched kubeconfig per node-target to
  # <session_dir>/tunnel-data/<node>-<target>. The path is reported in
  # connections[node].kube_targets.k3s.path. Consumer reads only the
  # path string; server/CA/cert/key/tls-server-name live inside the
  # materialized file.
  #
  # Output shape: see https://github.com/garuda-tunnel/garuda-tunnel README
  # "Output reference" + design spec docs/superpowers/specs/
  # 2026-05-30-garuda-tunnel-kube-targets-migration-design.md.
  #
  # Empty branches: var.tunnel_path == "" (tofu test) or the JSON has
  # no connections entry (mock-state, host == 0.0.0.0). Both produce
  # "" via try(), and providers.tf takes the explicit inert branch.
  tunnel = jsondecode(var.tunnel_path == "" ? "{\"connections\":{}}" : file(var.tunnel_path))

  edges_kubeconfig_path = {
    for k in keys(var.edges) :
    k => try(local.tunnel.connections[k].kube_targets.k3s.path, "")
  }

  hub_kubeconfig_path = try(local.tunnel.connections.hub.kube_targets.k3s.path, "")

  # --- One-cluster hub settings (inert in the default topology). ---
  # Kube-OVN primary CNI for the hub cluster; null keeps flannel + the bridge
  # backbone. backbone/border subnets must lie outside the Kube-OVN pod/svc
  # CIDRs (garuda_k8s validates).
  hub_kube_ovn = var.one_cluster == null ? null : {
    master_node    = var.one_cluster.hub_node
    master_node_ip = var.one_cluster.hub_node_ip
    iface          = var.one_cluster.mesh_interface
  }

  # The database lives on the hub's local-path-retain volume: in one cluster
  # the hub is one node among several, so the Cluster is pinned to it.
  firezone_db_node_selector = var.one_cluster == null ? {} : { "kubernetes.io/hostname" = local.hub_node }

  # cert-manager's ACME/DNS egress must come from the hub's predictable address.
  cert_manager_node_selector = var.one_cluster == null ? {} : { "kubernetes.io/hostname" = local.hub_node }

  # Deployment that owns each egress role (ipt_route_groups roles): the
  # per-edge WireGuard pod, or in one cluster the edge's border-router.
  egress_deployments = merge(
    { for k in keys(var.edges) : k => (var.one_cluster == null ? "wg-${k}" : "border-router-${k}") },
    { border = "border-router" },
  )
}
