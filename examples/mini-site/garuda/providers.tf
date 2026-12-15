# When routeros_enabled=false every routeros_* resource is count-gated, but
# OpenTofu still configures the provider. A REST placeholder plus an explicit
# version constructs the client without dialing or reading RouterOS inputs.
provider "routeros" {
  hosturl          = var.routeros_enabled ? "api://${var.routeros.management_host}" : "https://127.0.0.1:0"
  routeros_version = var.routeros_enabled ? null : "7.0"
  username         = var.routeros_enabled ? var.routeros.user : "unused"
  password         = var.routeros_enabled ? var.routeros_password : "unused"
  insecure         = true
}

# --- Edge k3s providers: one instanced pair over the WireGuard edges. ---
#
# Each instance is fed by local.edges_kubeconfig_path[each.key] from the
# garuda-tunnel state file (variant C: garuda-tunnel materializes a fully
# patched kubeconfig per node, so a single config_path is sufficient).
#
# Inert branch: when the path is "" (mock-state, tofu test), config_path is
# null AND host is pinned to an unreachable loopback with empty cert material
# so the providers never fall back to $KUBECONFIG / ~/.kube/config.
#
# one_cluster: local.wg_edges is empty, so no edge provider is configured (the
# edge clusters are not touched; everything runs on the hub pair).

provider "helm" {
  alias    = "edge"
  for_each = local.wg_edges

  kubernetes {
    config_path            = local.edges_kubeconfig_path[each.key] != "" ? local.edges_kubeconfig_path[each.key] : null
    host                   = local.edges_kubeconfig_path[each.key] == "" ? "https://127.0.0.1:0" : null
    cluster_ca_certificate = local.edges_kubeconfig_path[each.key] == "" ? "" : null
    client_certificate     = local.edges_kubeconfig_path[each.key] == "" ? "" : null
    client_key             = local.edges_kubeconfig_path[each.key] == "" ? "" : null
  }
}

provider "kubernetes" {
  alias    = "edge"
  for_each = local.wg_edges

  config_path            = local.edges_kubeconfig_path[each.key] != "" ? local.edges_kubeconfig_path[each.key] : null
  host                   = local.edges_kubeconfig_path[each.key] == "" ? "https://127.0.0.1:0" : null
  cluster_ca_certificate = local.edges_kubeconfig_path[each.key] == "" ? "" : null
  client_certificate     = local.edges_kubeconfig_path[each.key] == "" ? "" : null
  client_key             = local.edges_kubeconfig_path[each.key] == "" ? "" : null
}

provider "helm" {
  alias = "hub"

  kubernetes {
    config_path            = local.hub_kubeconfig_path != "" ? local.hub_kubeconfig_path : null
    host                   = local.hub_kubeconfig_path == "" ? "https://127.0.0.1:0" : null
    cluster_ca_certificate = local.hub_kubeconfig_path == "" ? "" : null
    client_certificate     = local.hub_kubeconfig_path == "" ? "" : null
    client_key             = local.hub_kubeconfig_path == "" ? "" : null
  }
}

provider "kubernetes" {
  alias = "hub"

  config_path            = local.hub_kubeconfig_path != "" ? local.hub_kubeconfig_path : null
  host                   = local.hub_kubeconfig_path == "" ? "https://127.0.0.1:0" : null
  cluster_ca_certificate = local.hub_kubeconfig_path == "" ? "" : null
  client_certificate     = local.hub_kubeconfig_path == "" ? "" : null
  client_key             = local.hub_kubeconfig_path == "" ? "" : null
}
