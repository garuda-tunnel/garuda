locals {
  # --- The one cluster over the host mesh. ---
  # Everything runs on the hub provider pair; a bare border-router per edge
  # (local.br_edges) owns that node's border egress; workloads are pinned to
  # nodes (hub garuda_k8s in Kube-OVN mode). An edge key is its node's k3s name.
  hub_node = var.one_cluster.hub_node
  br_edges = var.edges

  # --- Hub FQDN derived from hub_fqdn_prefix + base_domain. ---
  # Used here for one thing only: the default portal name below (infra/ owns
  # the hub record itself; the hub-ros endpoint host comes from infra's
  # cloudflare_hub output).
  hub_fqdn = "${var.hub_fqdn_prefix}.${var.base_domain}"
  # Firezone portal name: the hub FQDN unless firezone_fqdn moves it (infra/
  # then serves it as a CNAME to the hub record). This is also the host of
  # Firezone's EXTERNAL_URL, i.e. the WireGuard endpoint it hands to clients.
  firezone_fqdn = coalesce(var.firezone_fqdn, local.hub_fqdn)

  # --- Hub-ros tunnel facts (RouterOS <-> hub). subnet_cidr only. ---
  # Null when routeros_enabled=false (var.hub_ros may then be null); every
  # consumer is count-gated on routeros_enabled.
  hub_ros_facts = var.routeros_enabled ? {
    subnet_cidr = "${cidrhost(var.hub_ros.hub_cidr, 0)}/${split("/", var.hub_ros.hub_cidr)[1]}"
  } : null

  # --- Firezone workload facts. ---
  # Firezone's WireGuard hostPort on the hub. The infra unit refuses a host
  # mesh port block containing it (variables.tf::host_mesh) before any apply.
  firezone_listen_port = 51620

  firezone_facts = {
    admin_email    = var.firezone_admin_email
    admin_password = var.firezone_admin_password
    client_subnet  = var.firezone_client_subnet
  }

  # Tier 2 overrides the profile's 5/15 timers; 10/40 tolerates mesh rerouting.
  backbone_timers = {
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
  # One ConfigMap name per node: every owner pod shares the hub cluster and
  # namespace, so one name cannot carry different routes.
  host_lan_configmap = { for n in keys(var.host_lans) : n => "frr-host-lan-${n}" }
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
  # Resolve Tier 2 once per speaker: LAN owners share their route and timers in
  # one map; other speakers get a timer-only ConfigMap of their own.
  guest_frr = {
    for guest, lan_owner in local.backbone_guests : guest => lookup(
      local.host_lan_frr, lan_owner, {
        redistribute        = ""
        frr_extra_configmap = "frr-backbone-${guest}"
        configmaps          = { ("frr-backbone-${guest}") = local.backbone_timers }
      }
    )
  }

  # Edge egress next-hop: the router-id of the edge's border-router, which
  # advertises its dummy0 /32 into OSPF from the edge node (same
  # loopback-as-router-id contract as the hub border_router).
  edge_gw = { for k, e in var.edges : k => e.ospf_router_id_peer }

  # --- ipt_server pinning_egress: portal name -> role -> next-hop. ---
  # gw = edge next-hop (edge_gw); gw = border_router router-id for local egress.
  # var.pinning_egress names the entries (production shape: russia = border);
  # null derives one entry per edge key plus border.
  pinning_egress_names = var.pinning_egress == null ? merge(
    { for k in keys(var.edges) : k => k },
    { border = "border" },
  ) : var.pinning_egress

  # --- Route groups (roles): primary -> fallback. ---
  # A role is an edge key or "border". The default egress order follows
  # var.edges iteration (lexicographic by key): de -> pt -> border. The
  # last-resort fallback and the RU group both target border_router via
  # gw=<router_id> (was dev=border, which used a gateway-less nexthop and dropped
  # off-link RU destinations — see the spec Problem section).
  # egress/rules are typed as list(string) like var.ipt_route_groups, so the
  # conditional below unifies when the variable is null (tuples would not).
  default_route_groups = [
    {
      egress = tolist(concat(keys(var.edges), ["border"]))
      rules = tolist(concat(
        [
          ".*",
          "0.0.0.0/0",
        ],
        var.ipt_routes_germany_nets,
      ))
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

  # role -> next-hop: edge_gw (the edge border-router router-id; there is no
  # edge peer address any more: edges are k3s agents, not WireGuard peers),
  # or the border_router router-id.
  role_gw = merge(
    local.edge_gw,
    { border = var.border_router.router_id },
  )

  pinning_egress = { for name, role in local.pinning_egress_names : name => { gw = local.role_gw[role] } }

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

  # --- Tunnel state -> the hub's materialized kubeconfig path ---
  # tunstrap runs `kube_targets` with `daemon.materialize=true`
  # and writes one patched kubeconfig per node-target to
  # <session_dir>/tunnel-data/<node>-<target>. The path is reported in
  # connections[node].kube_targets.k3s.path. Consumer reads only the
  # path string; server/CA/cert/key/tls-server-name live inside the
  # materialized file. One cluster: every kubectl goes to the hub, so only
  # connections.hub is read.
  #
  # OutputSchema: https://github.com/AlexMKX/tunstrap/blob/v0.0.3/README.md
  #
  # Empty branches: var.tunnel_path == "" (tofu test) or the JSON has
  # no connections entry (mock-state, host == 0.0.0.0). Both produce
  # "" via try(), and providers.tf takes the explicit inert branch.
  tunnel = jsondecode(var.tunnel_path == "" ? "{\"connections\":{}}" : file(var.tunnel_path))

  hub_kubeconfig_path = try(local.tunnel.connections.hub.kube_targets.k3s.path, "")

  # --- Kube-OVN, the primary CNI of the cluster over the host mesh. ---
  # backbone/border subnets must lie outside the Kube-OVN pod/svc CIDRs
  # (garuda_k8s validates).
  hub_kube_ovn = {
    master_node    = var.one_cluster.hub_node
    master_node_ip = var.one_cluster.hub_node_ip
    iface          = var.one_cluster.mesh_interface
    mtu            = local.pod_mtu
  }

  # The database lives on the hub's local-path-retain volume: the hub is one
  # node among several, so the Cluster is pinned to it.
  firezone_db_node_selector = { "kubernetes.io/hostname" = local.hub_node }

  # cert-manager's ACME/DNS egress must come from the hub's predictable address.
  cert_manager_node_selector = { "kubernetes.io/hostname" = local.hub_node }

  # Deployment that owns each egress role (ipt_route_groups roles): the edge's
  # border-router on its node, the hub border-router for "border".
  egress_deployments = merge(
    { for k in keys(var.edges) : k => "border-router-${k}" },
    { border = "border-router" },
  )
}
