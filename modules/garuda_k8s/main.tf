locals {
  effective_mtu = var.mtu_policy.site_mtu != null ? var.mtu_policy.site_mtu : var.mtu_policy.effective_mtu

  # The chart's values.yaml is the single frr-sidecar pin (Renovate-annotated
  # there); the module re-reads it and swaps only the registry namespace.
  chart_defaults = yamldecode(file("${path.module}/charts/garuda/values.yaml"))

  # Public namespace of the pin above. Removing it keeps tag and digest alike.
  frr_sidecar_public_prefix = "ghcr.io/garuda-tunnel/"
}

# MAP-injected sidecars take their image from the profile ConfigMaps, so the
# value must carry the selected registry: without oci_prefix (plan fails on the
# required input) every workload would silently run the public sidecar.
check "frr_sidecar_image_default_uses_public_namespace" {
  assert {
    condition     = startswith(local.chart_defaults.frr_sidecar_image, local.frr_sidecar_public_prefix)
    error_message = "charts/garuda/values.yaml frr_sidecar_image must start with ${local.frr_sidecar_public_prefix}: main.tf replaces that namespace with var.oci_prefix."
  }
}

resource "kubernetes_namespace_v1" "garuda" {
  metadata {
    name = var.namespace
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
      "app.kubernetes.io/part-of"    = "garuda"
    }
  }

  # The Helm chart previously shipped a templates/namespace.yaml that
  # duplicated this; it was removed because the chart cannot reliably
  # create the namespace BEFORE helm_release writes its release Secret
  # to the same namespace (helm 2.17 provider against fresh k3s 1.31
  # observed `namespaces "<ns>" not found` even with
  # create_namespace=true). The explicit kubernetes_namespace_v1
  # creates the namespace through the Kubernetes API up-front; the
  # helm_release blocks below then have somewhere to store their
  # release records.
  lifecycle {
    ignore_changes = [metadata[0].labels]
  }
}

# garuda-cni installs the Multus DaemonSet. Helm `--wait`
# blocks until the Multus DaemonSet is Ready, which means the
# NetworkAttachmentDefinition CRD has been registered with the API
# server by the Multus init container by the time control returns.
# The main garuda chart (NADs + ConfigMap) then applies cleanly. This
# split exists because shipping NADs and the CRD-installing DS in the
# same release races: Helm submits all manifests in one pass and the
# API server rejects the NADs because their CRD does not exist yet.
resource "helm_release" "garuda_cni" {
  name             = "garuda-cni"
  namespace        = kubernetes_namespace_v1.garuda.metadata[0].name
  create_namespace = false
  chart            = "${path.module}/charts/garuda-cni"
  wait             = true
  timeout          = 600

  values = [
    yamlencode({
      namespace  = var.namespace
      installCni = var.install_cni
    })
  ]
}

resource "helm_release" "garuda" {
  name             = "garuda"
  namespace        = kubernetes_namespace_v1.garuda.metadata[0].name
  create_namespace = false
  chart            = "${path.module}/charts/garuda"

  values = [
    yamlencode(merge(
      {
        namespace         = var.namespace
        backboneSubnet    = var.backbone_subnet
        borderSubnet      = var.border_subnet
        borderGateway     = cidrhost(var.border_subnet, 1)
        borderRangeStart  = cidrhost(var.border_subnet, 2)
        borderMtu         = local.effective_mtu
        frr_sidecar_image = "${var.oci_prefix}/${trimprefix(local.chart_defaults.frr_sidecar_image, local.frr_sidecar_public_prefix)}"
      },
      # Helm deep-merges this over the chart's podReaper defaults.
      var.pod_reaper_max_unready == null ? {} : { podReaper = { maxUnready = var.pod_reaper_max_unready } },
    ))
  ]

  # Hard ordering: the NetworkAttachmentDefinition CRD is registered
  # by Multus inside garuda_cni; submitting the NADs before that release
  # is Ready produces `no matches for kind "NetworkAttachmentDefinition"`.
  depends_on = [helm_release.garuda_cni]
}

# Reloader rolls Deployments in this namespace when a Secret they opted into
# changes, so secret values never have to pass through Helm values. Consumers
# opt in per Deployment with the `secret.reloader.stakater.com/reload`
# annotation (see README). A separate release, not a garuda chart subchart,
# because a Reloader bump must not change the garuda chart version (which
# feeds the fleet-wide profile-rev rollout hash).
resource "helm_release" "reloader" {
  name             = "reloader"
  namespace        = kubernetes_namespace_v1.garuda.metadata[0].name
  create_namespace = false
  repository       = "oci://ghcr.io/stakater/charts"
  chart            = "reloader"
  # renovate: datasource=docker depName=ghcr.io/stakater/charts/reloader
  version = "2.2.21"

  # watchGlobally=false: Role/RoleBinding in this namespace only, never a
  # ClusterRole on Secrets. reloadStrategy=annotations: no env vars injected
  # into containers Helm owns. ignoreConfigMaps=true: only Secret rollouts.
  values = [
    yamlencode({
      reloader = {
        watchGlobally    = false
        reloadStrategy   = "annotations"
        ignoreConfigMaps = true
      }
    })
  ]
}

# time_sleep.map_propagation: absorbs MAP/MAPBinding propagation latency.
# Empirically observed: ~3-5 seconds from MAP object creation to API server enforcement
# (confirmed in smoke 1: docs/artifacts/2026-06-21-vpn-test2-map-smoke.md, observation #4).
# Value: 10s = 2x observed maximum (safety margin — spec §8.3).
# depends_on alone sequences apply order but does NOT wait for in-process API server caching.
# This sleep is the only available mechanism: MAP has no status.conditions for propagation.
#
# PHASE 5 NOTE: Stand-level workload modules must add:
#   depends_on = [module.garuda_k8s.map_propagation_id]
# That wiring is out of scope for Phase 3 and will be added during Phase 5 (stand cutover).
resource "time_sleep" "map_propagation" {
  create_duration = "10s"
  depends_on      = [helm_release.garuda]
}
