locals {
  effective_mtu = var.mtu_policy.site_mtu != null ? var.mtu_policy.site_mtu : var.mtu_policy.effective_mtu

  # The chart's values.yaml is the single frr-sidecar pin (Renovate-annotated
  # there); the module re-reads it and swaps only the registry namespace.
  chart_defaults = yamldecode(file("${path.module}/charts/garuda/values.yaml"))

  # Public namespace of the pin above. Removing it keeps tag and digest alike.
  frr_sidecar_public_prefix = "ghcr.io/garuda-tunnel/"

  # The label kube-ovn-chart v1.17.3 schedules ovn-central on (its values.yaml
  # default MASTER_NODES_LABEL "kube-ovn/role=master", split on "="). The hub
  # node gets it, the controller pin selects on it, and the chart is told it
  # explicitly so a chart bump that changes the default cannot split the three.
  kube_ovn_master_label = {
    key   = "kube-ovn/role"
    value = "master"
  }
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

  # Destroy order: the namespace must finish deleting while the primary CNI
  # (Kube-OVN) still runs. Without it metrics-server loses its endpoints, the
  # metrics.k8s.io APIService goes unavailable and the namespace controller
  # leaves the namespace Terminating.
  depends_on = [helm_release.kube_ovn]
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

  # Kube-OVN installs into the standard CNI paths (not k3s'), and the backbone
  # is a namespaced Kube-OVN Subnet, so Multus needs namespace isolation and
  # a persistent shim conf delegating to the kube-ovn conflist. Helm
  # deep-merges this over the chart's flannel defaults; daemon-config binDir
  # stays the k3s one; the chart adds shimHostDir to the daemon's CNI_PATH.
  # A 0/1-element list, not `cond ? {} : {...}`: a nested object cannot unify
  # with {} and a typed {} would render null keys into the values.
  values = [
    yamlencode(merge(
      {
        namespace  = var.namespace
        installCni = var.install_cni
      },
      var.kube_ovn == null ? [] : [{
        cniPaths = {
          confHostDir = "/etc/cni/net.d"
          shimHostDir = "/opt/cni/bin"
        }
        namespaceIsolation = true
        persistentConf     = "{\"binDir\":\"/var/lib/rancher/k3s/data/cni\",\"capabilities\":{\"portMappings\":true},\"cniVersion\":\"0.3.1\",\"logLevel\":\"verbose\",\"name\":\"multus-cni-network\",\"clusterNetwork\":\"/host/etc/cni/net.d/01-kube-ovn.conflist\",\"namespaceIsolation\":true,\"type\":\"multus-shim\"}"
      }]...
    ))
  ]

  # Kube-OVN is the primary CNI in one-cluster mode: Multus must come after it.
  depends_on = [helm_release.kube_ovn]
}

# Kube-OVN mode (spec 5.3). The chart's ovn-central already carries a required
# node affinity on MASTER_NODES_LABEL, so labelling the hub is what keeps the
# OVN DB there. kube-ovn-controller is a different story: chart v1.17.3
# controller-deploy.yaml has only a preferredDuringScheduling affinity and a
# fixed nodeSelector (kubernetes.io/os), and no value to change either, so the
# spike saw it land on an edge node and edge recovery depend on it. The MAP
# below adds the hub nodeSelector at admission instead. See README.
resource "kubernetes_labels" "kube_ovn_master" {
  count = var.kube_ovn == null ? 0 : 1

  api_version = "v1"
  kind        = "Node"
  metadata {
    name = var.kube_ovn.master_node
  }
  labels = {
    (local.kube_ovn_master_label.key) = local.kube_ovn_master_label.value
  }

  # Own field manager: Kube-OVN writes its own node labels, a re-apply must not
  # adopt them.
  field_manager = "garuda-k8s-kube-ovn"
}

resource "kubernetes_manifest" "kube_ovn_controller_pin" {
  count = var.kube_ovn == null ? 0 : 1

  manifest = {
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "MutatingAdmissionPolicy"
    metadata = {
      name = "garuda-pin-kube-ovn-controller"
    }
    spec = {
      failurePolicy      = "Fail"
      reinvocationPolicy = "Never"
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
        }]
      }
      matchConditions = [{
        name       = "is-kube-ovn-controller"
        expression = "object.metadata.?labels['app'].orValue(\"\") == \"kube-ovn-controller\""
      }]
      mutations = [{
        # JSONPatch, not ApplyConfiguration: PodSpec.nodeSelector is
        # +mapType=atomic and "apply configurations may not modify atomic
        # structs, maps or arrays" (k8s MAP docs). An `add` on the leaf key
        # keeps the chart's own kubernetes.io/os selector; the branch for a
        # pod without nodeSelector creates the map. The key has a slash, so
        # the JSON pointer escapes it as ~1.
        patchType = "JSONPatch"
        jsonPatch = {
          expression = join(" ", [
            "has(object.spec.nodeSelector)",
            "? [JSONPatch{op: \"add\", path: \"/spec/nodeSelector/${replace(local.kube_ovn_master_label.key, "/", "~1")}\", value: \"${local.kube_ovn_master_label.value}\"}]",
            ": [JSONPatch{op: \"add\", path: \"/spec/nodeSelector\", value: {\"${local.kube_ovn_master_label.key}\": \"${local.kube_ovn_master_label.value}\"}}]",
          ])
        }
      }]
    }
  }
}

resource "kubernetes_manifest" "kube_ovn_controller_pin_binding" {
  count = var.kube_ovn == null ? 0 : 1

  manifest = {
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "MutatingAdmissionPolicyBinding"
    metadata = {
      name = "garuda-pin-kube-ovn-controller"
    }
    spec = {
      policyName = "garuda-pin-kube-ovn-controller"
      matchResources = {
        namespaceSelector = {
          matchLabels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
      }
    }
  }

  depends_on = [kubernetes_manifest.kube_ovn_controller_pin]
}

# Same propagation latency as time_sleep.map_propagation below (~3-5 s from
# binding creation to enforcement), but it must sit BEFORE the release that
# creates the first kube-ovn-controller pod, and map_propagation is downstream
# of helm_release.garuda — reusing it would be a cycle.
resource "time_sleep" "kube_ovn_pin_propagation" {
  count = var.kube_ovn == null ? 0 : 1

  create_duration = "10s"
  depends_on      = [kubernetes_manifest.kube_ovn_controller_pin_binding]
}

# Third-party chart from its upstream repo: repository, chart and version are
# literals and intentionally carry NO Renovate annotation. Renovate's built-in
# terraform manager lists a helm_release with a literal repository/chart/
# version on its own (docs/AGENTS-platform.md, "Dependency management &
# repin", third-party helm_release).
resource "helm_release" "kube_ovn" {
  count = var.kube_ovn == null ? 0 : 1

  name             = "kube-ovn"
  namespace        = "kube-system"
  create_namespace = false
  repository       = "https://kubeovn.github.io/kube-ovn/"
  chart            = "kube-ovn"
  version          = "v1.17.4"
  wait             = true
  timeout          = 900

  values = [
    yamlencode({
      MASTER_NODES       = var.kube_ovn.master_node_ip
      MASTER_NODES_LABEL = "${local.kube_ovn_master_label.key}=${local.kube_ovn_master_label.value}"
      ipv4 = {
        POD_CIDR    = var.kube_ovn.pod_cidr
        POD_GATEWAY = var.kube_ovn.pod_gateway
        SVC_CIDR    = var.kube_ovn.svc_cidr
      }
      # False or unset adds no key: the default render stays byte-identical.
      networking = merge(
        { IFACE = var.kube_ovn.iface },
        var.kube_ovn.ssl ? { ENABLE_SSL = true } : {},
      )
    })
  ]

  # The v1 chart has no MTU value and kube-ovn-cni otherwise takes the IFACE
  # MTU - 100; --mtu sets the pods, ovn0 and the join subnet to one number.
  postrender = {
    binary_path = "sed"
    args        = ["/^ *- --iface=/{p;s/--iface=.*/--mtu=${var.kube_ovn.mtu}/;}"]
  }

  # The label is what the chart's own ovn-central affinity selects on; the
  # sleep lets the pin be enforced before the release creates the controller pod.
  depends_on = [
    kubernetes_labels.kube_ovn_master,
    time_sleep.kube_ovn_pin_propagation,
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
      # Kube-OVN mode: the backbone becomes a kube-ovn attachment on an isolated
      # Vpc/Subnet (Subnet gateway = first host of backbone_subnet) and the
      # node-pin MAP behind net.garuda-tunnel/node is rendered (only meaningful
      # when one cluster spans all nodes). Same 0/1-element list as garuda_cni
      # so the default values string stays byte-identical.
      var.kube_ovn == null ? [] : [{
        backboneMode    = "kube-ovn"
        backboneGateway = cidrhost(var.backbone_subnet, 1)
        nodePinning     = { enabled = true }
      }]...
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
