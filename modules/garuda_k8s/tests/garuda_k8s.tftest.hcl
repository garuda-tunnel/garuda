mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "time" {}

variables {
  namespace = "garuda"
  # Outside the k3s pod/service CIDRs (kube_ovn defaults 10.42.0.0/16 and
  # 10.43.0.0/16): in Kube-OVN mode the module rejects an overlap.
  backbone_subnet = "10.250.0.0/24"
  border_subnet   = "10.251.0.0/24"
  # The module is reusable, so oci_prefix has no default; the tests name the public surface.
  oci_prefix = "ghcr.io/garuda-tunnel"
}

# The frr-sidecar image reaches every MAP-injected sidecar through the profile
# ConfigMaps, so it must come from the selected registry and keep the chart's
# single pin (tag or digest) from values.yaml.
run "frr_sidecar_image_comes_from_selected_registry" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).frr_sidecar_image == "${var.oci_prefix}/${trimprefix(yamldecode(file("${path.module}/charts/garuda/values.yaml")).frr_sidecar_image, "ghcr.io/garuda-tunnel/")}"
    error_message = "helm_release.garuda.values must carry frr_sidecar_image = <oci_prefix>/<chart pin without its public namespace>."
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).frr_sidecar_image != yamldecode(file("${path.module}/charts/garuda/values.yaml")).frr_sidecar_image || var.oci_prefix == "ghcr.io/garuda-tunnel"
    error_message = "the chart's public frr_sidecar_image may be passed through unchanged only when oci_prefix is the public namespace."
  }
}

run "frr_sidecar_image_follows_a_private_registry" {
  command = plan

  variables {
    oci_prefix = "registry.example.net/garuda"
  }

  assert {
    condition     = startswith(yamldecode(helm_release.garuda.values[0]).frr_sidecar_image, "registry.example.net/garuda/garuda-frr-sidecar:")
    error_message = "a non-public oci_prefix must replace the chart pin's public namespace."
  }

  assert {
    condition     = !strcontains(yamldecode(helm_release.garuda.values[0]).frr_sidecar_image, "ghcr.io")
    error_message = "no public registry host may remain in frr_sidecar_image when a private oci_prefix is selected."
  }
}

run "oci_prefix_rejects_scheme_and_trailing_slash" {
  command = plan

  variables {
    oci_prefix = "https://ghcr.io/garuda-tunnel/"
  }

  expect_failures = [var.oci_prefix]
}

run "garuda_chart_path_resolves_to_bundled_chart" {
  command = plan

  assert {
    condition     = endswith(helm_release.garuda.chart, "/charts/garuda")
    error_message = "helm_release.garuda.chart must point at ${path.module}/charts/garuda"
  }
}

run "garuda_cni_chart_path_resolves_to_bundled_chart" {
  command = plan

  assert {
    condition     = endswith(helm_release.garuda_cni.chart, "/charts/garuda-cni")
    error_message = "helm_release.garuda_cni.chart must point at ${path.module}/charts/garuda-cni"
  }
}

run "garuda_cni_waits_for_ready" {
  command = plan

  # The split exists because the NAD CRD is registered at runtime by the
  # Multus DS. wait=true is what guarantees the CRD is observable by the
  # time the dependent helm_release.garuda runs. Regression-locked here.
  assert {
    condition     = helm_release.garuda_cni.wait == true
    error_message = "helm_release.garuda_cni.wait must be true so the Multus CRD exists before the main chart applies NADs."
  }
}

run "namespace_propagates_to_both_releases" {
  command = plan

  variables {
    namespace = "garuda-pt"
  }

  assert {
    condition     = helm_release.garuda.namespace == "garuda-pt"
    error_message = "helm_release.garuda.namespace must echo var.namespace"
  }

  assert {
    condition     = helm_release.garuda_cni.namespace == "garuda-pt"
    error_message = "helm_release.garuda_cni.namespace must echo var.namespace"
  }
}

# Reloader is the secret-rollout mechanism for consumer Deployments: it must be
# pinned to this module namespace (Role/RoleBinding RBAC, never a ClusterRole
# on Secrets) and watch only Secrets via the reload annotation. The version is
# written literally in main.tf under the Renovate annotation so repin works.
run "reloader_is_namespace_scoped" {
  command = plan

  assert {
    condition     = helm_release.reloader.repository == "oci://ghcr.io/stakater/charts"
    error_message = "helm_release.reloader.repository must be the Stakater OCI chart repo."
  }

  assert {
    condition     = helm_release.reloader.chart == "reloader"
    error_message = "helm_release.reloader.chart must be reloader."
  }

  assert {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", helm_release.reloader.version))
    error_message = "helm_release.reloader.version must be an exact X.Y.Z pin (Renovate repins it in main.tf)"
  }

  assert {
    condition     = helm_release.reloader.namespace == var.namespace
    error_message = "helm_release.reloader.namespace must echo var.namespace so its RBAC scope matches the consumer workloads."
  }

  assert {
    condition = yamldecode(helm_release.reloader.values[0]).reloader == {
      watchGlobally    = false
      reloadStrategy   = "annotations"
      ignoreConfigMaps = true
    }
    error_message = "reloader values must be exactly watchGlobally=false (namespace Role, no ClusterRole), reloadStrategy=annotations, ignoreConfigMaps=true."
  }
}

run "reloader_follows_namespace" {
  command = plan

  variables {
    namespace = "garuda-pt"
  }

  assert {
    condition     = helm_release.reloader.namespace == "garuda-pt"
    error_message = "helm_release.reloader.namespace must echo a non-default var.namespace; consumers rely on it being scoped to their namespace."
  }
}

run "garuda_values_include_subnets" {
  command = plan

  variables {
    namespace       = "garuda-pt"
    backbone_subnet = "10.142.0.0/24"
    border_subnet   = "10.143.0.0/24"
    install_cni     = false
  }

  assert {
    condition     = strcontains(helm_release.garuda.values[0], "\"namespace\": \"garuda-pt\"")
    error_message = "rendered garuda values must contain namespace from var.namespace"
  }

  assert {
    condition     = strcontains(helm_release.garuda.values[0], "\"backboneSubnet\": \"10.142.0.0/24\"")
    error_message = "rendered garuda values must contain backboneSubnet from var.backbone_subnet"
  }

  assert {
    condition     = strcontains(helm_release.garuda.values[0], "\"borderSubnet\": \"10.143.0.0/24\"")
    error_message = "rendered garuda values must contain borderSubnet from var.border_subnet"
  }

  # The garuda chart no longer ships CNI manifests; installCni belongs to
  # garuda_cni only.
  assert {
    condition     = !strcontains(helm_release.garuda.values[0], "installCni")
    error_message = "garuda chart values must not contain installCni; it belongs to the garuda-cni chart."
  }
}

run "garuda_cni_values_carry_install_cni_flag" {
  command = plan

  variables {
    namespace   = "garuda-pt"
    install_cni = false
  }

  assert {
    condition     = strcontains(helm_release.garuda_cni.values[0], "\"namespace\": \"garuda-pt\"")
    error_message = "rendered garuda-cni values must contain namespace from var.namespace"
  }

  assert {
    condition     = strcontains(helm_release.garuda_cni.values[0], "\"installCni\": false")
    error_message = "rendered garuda-cni values must contain installCni from var.install_cni"
  }
}

run "outputs_with_default_namespace" {
  command = plan

  assert {
    condition     = output.namespace == "garuda"
    error_message = "output.namespace must echo var.namespace"
  }

  assert {
    condition     = output.backbone_nad_name == "backbone"
    error_message = "output.backbone_nad_name must be the static value 'backbone'"
  }

  assert {
    condition     = output.border_nad_name == "border"
    error_message = "output.border_nad_name must be the static value 'border'"
  }
}

run "output_namespace_echoes_custom_value" {
  command = plan

  variables {
    namespace = "garuda-pt"
  }

  assert {
    condition     = output.namespace == "garuda-pt"
    error_message = "output.namespace must echo a non-default var.namespace; this is the contract wireguard/kube consumes."
  }
}

run "invalid_namespace_rejected" {
  command = plan

  variables {
    namespace = "Garuda_Bad"
  }

  expect_failures = [var.namespace]
}

run "invalid_backbone_subnet_rejected" {
  command = plan

  variables {
    backbone_subnet = "not-a-cidr"
  }

  expect_failures = [var.backbone_subnet]
}

# Phase 3 (Task 8): assert that output.map_propagation_id is exposed for consumer modules.
# time_sleep.map_propagation is mocked by mock_provider "time".
run "map_propagation_output_present" {
  command = plan

  assert {
    condition     = output.map_propagation_id != null
    error_message = "map_propagation_id output must be exposed so stand-level workload modules can depend on it (Phase 5 wiring)"
  }
}

# Phase 3 (Task 8): assert that time_sleep.map_propagation uses the correct duration.
run "map_propagation_duration_10s" {
  command = plan

  assert {
    condition     = time_sleep.map_propagation.create_duration == "10s"
    error_message = "time_sleep.map_propagation.create_duration must be 10s (2x observed ~3-5s propagation latency — spec §8.3)"
  }
}

# Phase 3 (Task 8): belt-and-suspenders — verify map_propagation_id is non-empty
# (proves the resource is created and wired into the plan).
run "map_propagation_id_non_empty_string" {
  command = plan

  assert {
    condition     = output.map_propagation_id != ""
    error_message = "map_propagation_id must not be an empty string; time_sleep.map_propagation must be in the plan"
  }
}

run "pod_reaper_default_leaves_chart_values_alone" {
  command = plan

  assert {
    condition     = !strcontains(helm_release.garuda.values[0], "podReaper")
    error_message = "without pod_reaper_max_unready the rendered values must not mention podReaper (chart default 120s applies)"
  }
}

run "pod_reaper_max_unready_overrides_only_that_key" {
  command = plan

  variables {
    pod_reaper_max_unready = "600s"
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).podReaper == { maxUnready = "600s" }
    error_message = "pod_reaper_max_unready must render exactly podReaper.maxUnready"
  }
}

run "pod_reaper_max_unready_rejects_bad_duration" {
  command = plan

  variables {
    pod_reaper_max_unready = "soon"
  }

  expect_failures = [var.pod_reaper_max_unready]
}

# mtu_policy feeds the garuda chart's borderMtu (the border NAD's bridge mtu):
# the site_mtu form must yield site_mtu, the explicit form effective_mtu.
run "mtu_policy_default_feeds_border_nad_mtu" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).borderMtu == 1330
    error_message = "mtu_policy default { site_mtu = 1330 } must render the border NAD mtu as 1330."
  }
}

run "mtu_policy_effective_mtu_feeds_border_nad_mtu" {
  command = plan

  variables {
    mtu_policy = {
      effective_mtu = 1400
      fixed_mss     = 1360
    }
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).borderMtu == 1400
    error_message = "explicit mtu_policy form must render effective_mtu (not fixed_mss) as the border NAD mtu."
  }
}

run "mtu_policy_rejects_invalid_combo" {
  command = plan

  variables {
    mtu_policy = {
      site_mtu      = 1330
      effective_mtu = 1400
      fixed_mss     = 1360
    }
  }

  expect_failures = [var.mtu_policy]
}

# Kube-OVN mode is opt-in: with kube_ovn unset nothing of it may be planned,
# so every default render and the existing dependency graph stay unchanged.
run "kube_ovn_off_by_default" {
  command = plan

  assert {
    condition     = length(helm_release.kube_ovn) == 0
    error_message = "helm_release.kube_ovn must not be planned without var.kube_ovn."
  }

  assert {
    condition     = length(kubernetes_labels.kube_ovn_master) == 0
    error_message = "kubernetes_labels.kube_ovn_master must not be planned without var.kube_ovn."
  }

  assert {
    condition     = length(time_sleep.kube_ovn_pin_propagation) == 0
    error_message = "time_sleep.kube_ovn_pin_propagation must not be planned without var.kube_ovn (no 10 s penalty on the default apply)."
  }
}

# The chart values follow the spike (docs/artifacts/2026-12-08-kube-ovn-spike.md
# Q1): hub node IP as MASTER_NODES, mesh interface as tunnel, k3s CIDRs. The
# hub node is labelled so the chart's own ovn-central affinity lands there.
# MASTER_NODES_LABEL is passed explicitly (the chart's default is the same
# kube-ovn/role=master): the Node label, the controller pin and the chart's
# scheduling label are one value in main.tf (local.kube_ovn_master_label), so a
# chart bump that moves the default cannot leave the hub unlabelled for it.
run "kube_ovn_values_follow_the_spike" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+$", helm_release.kube_ovn[0].version))
    error_message = "helm_release.kube_ovn.version must pin an exact upstream release tag (vMAJOR.MINOR.PATCH)."
  }

  assert {
    condition     = helm_release.kube_ovn[0].repository == "https://kubeovn.github.io/kube-ovn/"
    error_message = "helm_release.kube_ovn.repository must be the literal upstream Kube-OVN repo (third-party: not selected by oci_prefix)."
  }

  assert {
    condition     = helm_release.kube_ovn[0].chart == "kube-ovn"
    error_message = "helm_release.kube_ovn.chart must be kube-ovn."
  }

  assert {
    condition     = helm_release.kube_ovn[0].namespace == "kube-system"
    error_message = "helm_release.kube_ovn must be installed into kube-system, the chart's own namespace."
  }

  assert {
    condition     = helm_release.kube_ovn[0].wait == true && helm_release.kube_ovn[0].timeout == 900
    error_message = "helm_release.kube_ovn must wait (900s) so garuda-cni and the garuda chart apply only on a ready primary CNI."
  }

  assert {
    condition = yamldecode(helm_release.kube_ovn[0].values[0]) == {
      MASTER_NODES       = "10.200.0.10"
      MASTER_NODES_LABEL = "kube-ovn/role=master"
      networking = {
        IFACE = "mesh0"
      }
      ipv4 = {
        POD_CIDR    = "10.42.0.0/16"
        POD_GATEWAY = "10.42.0.1"
        SVC_CIDR    = "10.43.0.0/16"
      }
    }
    error_message = "kube-ovn values must be exactly MASTER_NODES, MASTER_NODES_LABEL (kube-ovn/role=master, the chart default), networking.IFACE and the three k3s CIDRs of the spike."
  }

  # The Node label, the chart's MASTER_NODES_LABEL and the controller pin must
  # be the same key/value: the chart's ovn-central affinity and the pin's
  # nodeSelector would otherwise select different nodes.
  assert {
    condition     = kubernetes_labels.kube_ovn_master[0].metadata[0].name == "hub"
    error_message = "kubernetes_labels.kube_ovn_master must label the node named by kube_ovn.master_node."
  }

  assert {
    condition     = length(keys(kubernetes_labels.kube_ovn_master[0].labels)) == 1 && yamldecode(helm_release.kube_ovn[0].values[0]).MASTER_NODES_LABEL == "${keys(kubernetes_labels.kube_ovn_master[0].labels)[0]}=${values(kubernetes_labels.kube_ovn_master[0].labels)[0]}"
    error_message = "MASTER_NODES_LABEL must be <key>=<value> of the single label kubernetes_labels.kube_ovn_master puts on the hub node."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].jsonPatch.expression == "has(object.spec.nodeSelector) ? [JSONPatch{op: \"add\", path: \"/spec/nodeSelector/${replace(keys(kubernetes_labels.kube_ovn_master[0].labels)[0], "/", "~1")}\", value: \"${values(kubernetes_labels.kube_ovn_master[0].labels)[0]}\"}] : [JSONPatch{op: \"add\", path: \"/spec/nodeSelector\", value: {\"${keys(kubernetes_labels.kube_ovn_master[0].labels)[0]}\": \"${values(kubernetes_labels.kube_ovn_master[0].labels)[0]}\"}}]"
    error_message = "the controller pin must add the hub's label key=value under /spec/nodeSelector (escaped ~1), keeping existing selectors, and create the map when absent."
  }

  # Only kube-ovn/role: a re-apply must not fight labels Kube-OVN writes itself.
  assert {
    condition     = length(keys(kubernetes_labels.kube_ovn_master[0].labels)) == 1 && keys(kubernetes_labels.kube_ovn_master[0].labels)[0] == "kube-ovn/role"
    error_message = "kubernetes_labels.kube_ovn_master must manage the single key kube-ovn/role."
  }

  assert {
    condition     = kubernetes_labels.kube_ovn_master[0].field_manager == "garuda-k8s-kube-ovn"
    error_message = "kubernetes_labels.kube_ovn_master must use its own field manager so it never owns Kube-OVN's node labels."
  }
}

# The pin is a MAP because chart v1.17.3 gives kube-ovn-controller only a
# preferred node affinity and a fixed nodeSelector; the MAP must be in force
# before the release creates the controller pod.
run "kube_ovn_controller_pin_is_a_map_bound_before_the_release" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.kind == "MutatingAdmissionPolicy"
    error_message = "kubernetes_manifest.kube_ovn_controller_pin must be a MutatingAdmissionPolicy."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.apiVersion == "admissionregistration.k8s.io/v1"
    error_message = "the MAP must use admissionregistration.k8s.io/v1."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.metadata.name == "garuda-pin-kube-ovn-controller"
    error_message = "the MAP must be named garuda-pin-kube-ovn-controller."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.failurePolicy == "Fail"
    error_message = "the controller pin must fail closed: an unpinned controller on an edge would make edge recovery depend on it."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.reinvocationPolicy == "Never"
    error_message = "the controller pin must use reinvocationPolicy Never (CEL invariants of the platform)."
  }

  assert {
    condition = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.matchConstraints.resourceRules == [
      {
        apiGroups   = [""]
        apiVersions = ["v1"]
        operations  = ["CREATE"]
        resources   = ["pods"]
      }
    ]
    error_message = "the controller pin must match CREATE on core pods only."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.matchConditions[0].expression == "object.metadata.?labels['app'].orValue(\"\") == \"kube-ovn-controller\""
    error_message = "the controller pin must select pods by label app=kube-ovn-controller with a guarded CEL expression."
  }

  assert {
    condition     = contains(keys(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.matchConditions[0]), "name") && length(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.matchConditions) == 1
    error_message = "the controller pin needs exactly one named matchCondition."
  }

  # JSONPatch, not ApplyConfiguration: nodeSelector is +mapType=atomic. The
  # leaf-key `add` keeps the chart's own kubernetes.io/os selector and the
  # slash in the key is JSON-pointer-escaped (~1).
  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].patchType == "JSONPatch"
    error_message = "the controller pin must use a JSONPatch: ApplyConfiguration cannot modify the atomic nodeSelector map."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].jsonPatch.expression == "has(object.spec.nodeSelector) ? [JSONPatch{op: \"add\", path: \"/spec/nodeSelector/kube-ovn~1role\", value: \"master\"}] : [JSONPatch{op: \"add\", path: \"/spec/nodeSelector\", value: {\"kube-ovn/role\": \"master\"}}]"
    error_message = "the controller pin must add kube-ovn/role=master under /spec/nodeSelector (escaped ~1), keeping existing selectors, and create the map when absent."
  }

  assert {
    condition     = !strcontains(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].jsonPatch.expression, "#") && !strcontains(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].jsonPatch.expression, "\n")
    error_message = "CEL has no comment syntax: the mutation expression must carry no # and stay on one line."
  }

  assert {
    condition     = try(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.mutations[0].applyConfiguration, null) == null
    error_message = "the controller pin must not carry an applyConfiguration block alongside the JSONPatch."
  }

  assert {
    condition     = length(try(kubernetes_manifest.kube_ovn_controller_pin[0].manifest.spec.variables, [])) == 0
    error_message = "the controller pin needs no CEL variables."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin_binding[0].manifest.kind == "MutatingAdmissionPolicyBinding"
    error_message = "kubernetes_manifest.kube_ovn_controller_pin_binding must be a MutatingAdmissionPolicyBinding."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin_binding[0].manifest.spec.policyName == "garuda-pin-kube-ovn-controller"
    error_message = "the binding must reference the MAP garuda-pin-kube-ovn-controller."
  }

  assert {
    condition     = kubernetes_manifest.kube_ovn_controller_pin_binding[0].manifest.spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "kube-system"
    error_message = "the binding must be scoped to namespace kube-system."
  }
}

# Review Focus 1: with install_cni=false the operator's Multus keeps the k3s
# CNI paths (flannel) and pods would never get a primary NIC under Kube-OVN.
run "kube_ovn_rejects_external_multus" {
  command = plan

  variables {
    install_cni = false
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_bad_ip" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

# Below 1280 Kube-OVN pods lose IPv6.
run "kube_ovn_rejects_small_mtu" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1279
    }
  }

  expect_failures = [var.kube_ovn]
}

# Linux interface names: at most 15 chars, no leading digit or dash.
run "kube_ovn_rejects_bad_iface" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "Mesh-0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_bad_node_name" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "Hub_Node"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

# Kube-OVN's node tunnel and MASTER_NODES are IPv4: cidrhost() would accept
# "fd00::1/32", so an IPv6 address must still be rejected.
run "kube_ovn_rejects_ipv6_master_node_ip" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "fd00::1"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_gateway_outside_pod_cidr" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
      pod_gateway    = "10.99.0.1"
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_pod_and_svc_cidr_overlap" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
      pod_cidr       = "10.42.0.0/16"
      pod_gateway    = "10.42.0.1"
      svc_cidr       = "10.42.128.0/17"
    }
  }

  expect_failures = [var.kube_ovn]
}

# Both directions: a backbone wider than the pod CIDR must be rejected too,
# not only one nested inside it (cidrcontains is not symmetric for prefixes).
run "kube_ovn_rejects_backbone_inside_pod_cidr" {
  command = plan

  variables {
    backbone_subnet = "10.42.128.0/17"
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_pod_cidr_inside_border_subnet" {
  command = plan

  variables {
    border_subnet = "10.0.0.0/8"
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

run "kube_ovn_rejects_backbone_overlapping_svc_cidr" {
  command = plan

  variables {
    backbone_subnet = "10.43.5.0/24"
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

# Node names are DNS-1123 subdomains, not labels: dots are legal (k3s node
# names are hostnames), and the 253-char limit is the subdomain one.
run "kube_ovn_accepts_dotted_node_name" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub.example.net"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = kubernetes_labels.kube_ovn_master[0].metadata[0].name == "hub.example.net"
    error_message = "a DNS-1123 subdomain must be accepted as kube_ovn.master_node and reach the Node label."
  }
}

run "kube_ovn_rejects_node_name_with_bad_dot" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub..example"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  expect_failures = [var.kube_ovn]
}

# Admission policy enforcement lags binding creation by a few seconds, and
# depends_on alone does not wait for it: the release must sit behind a sleep,
# otherwise its first kube-ovn-controller pod can be admitted unpinned.
run "kube_ovn_release_waits_for_pin_propagation" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = length(time_sleep.kube_ovn_pin_propagation) == 1
    error_message = "time_sleep.kube_ovn_pin_propagation must exist in Kube-OVN mode."
  }

  assert {
    condition     = time_sleep.kube_ovn_pin_propagation[0].create_duration == "10s"
    error_message = "the pin propagation sleep must be 10s (2x the observed ~3-5 s MAP propagation latency, same as map_propagation)."
  }
}

# Defaults of the optional CIDR fields must follow the k3s values the spike used.
run "kube_ovn_cidr_overrides_reach_the_chart" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
      pod_cidr       = "10.142.0.0/16"
      pod_gateway    = "10.142.0.1"
      svc_cidr       = "10.143.0.0/16"
    }
  }

  assert {
    condition     = yamldecode(helm_release.kube_ovn[0].values[0]).ipv4 == { POD_CIDR = "10.142.0.0/16", POD_GATEWAY = "10.142.0.1", SVC_CIDR = "10.143.0.0/16" }
    error_message = "explicit kube_ovn CIDRs must replace the k3s defaults in the chart values."
  }
}

# garuda-cni must render exactly the chart defaults (flannel): no Kube-OVN
# keys may leak into the values, so the default render and its golden stay
# byte-identical.
run "garuda_cni_default_values_carry_no_kube_ovn_keys" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.garuda_cni.values[0]) == { namespace = "garuda", installCni = true }
    error_message = "without kube_ovn the garuda-cni values must be exactly namespace and installCni (chart defaults apply)."
  }
}

# Kube-OVN mode: Multus gets the non-flannel CNI paths, namespace isolation
# and the matching persistent shim conf. The whole set is compared against
# tests/helm/garuda-cni-kube-ovn.values.yaml, the input of the helm golden, so
# the Terraform values and the golden cannot drift apart.
run "kube_ovn_mode_reaches_the_cni_chart" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = yamldecode(helm_release.garuda_cni.values[0]) == yamldecode(file("${path.module}/tests/helm/garuda-cni-kube-ovn.values.yaml"))
    error_message = "garuda-cni values in Kube-OVN mode must equal tests/helm/garuda-cni-kube-ovn.values.yaml (CNI paths, namespaceIsolation, persistentConf)."
  }

  assert {
    condition     = yamldecode(helm_release.garuda_cni.values[0]).cniPaths == { confHostDir = "/etc/cni/net.d", shimHostDir = "/opt/cni/bin" }
    error_message = "Kube-OVN mode must pass the Kube-OVN CNI paths (conf dir and shim bin dir; the cluster network lives in persistentConf)."
  }

  assert {
    condition     = yamldecode(helm_release.garuda_cni.values[0]).namespaceIsolation == true
    error_message = "Kube-OVN mode must enable Multus namespace isolation."
  }

  assert {
    condition     = jsondecode(yamldecode(helm_release.garuda_cni.values[0]).persistentConf).clusterNetwork == "/host/etc/cni/net.d/01-kube-ovn.conflist" && jsondecode(yamldecode(helm_release.garuda_cni.values[0]).persistentConf).namespaceIsolation == true
    error_message = "persistentConf must be JSON delegating to the kube-ovn cluster network with namespaceIsolation true."
  }
}

# Kube-OVN mode: the garuda chart renders the backbone as a kube-ovn NAD on an
# isolated Vpc/Subnet and enables the node-pin MAP; the Subnet's gateway is
# the first host of backbone_subnet. Only these three keys are added.
run "kube_ovn_mode_reaches_the_garuda_chart" {
  command = plan

  variables {
    backbone_subnet = "10.142.0.0/24"
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
    }
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).backboneMode == "kube-ovn"
    error_message = "Kube-OVN mode must pass backboneMode=kube-ovn to the garuda chart (kube-ovn backbone NAD, Vpc, Subnet, VAP and MAP)."
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).nodePinning.enabled == true
    error_message = "Kube-OVN mode must enable nodePinning so the garuda-pin-node MAP is rendered."
  }

  assert {
    condition     = yamldecode(helm_release.garuda.values[0]).backboneGateway == cidrhost(var.backbone_subnet, 1)
    error_message = "Kube-OVN mode must pass backboneGateway = cidrhost(backbone_subnet, 1) (the Kube-OVN Subnet gateway)."
  }
}

# Without kube_ovn none of the three keys may reach the garuda chart: the
# default values string and the bridge-mode goldens must stay unchanged.
run "garuda_default_values_carry_no_kube_ovn_keys" {
  command = plan

  assert {
    condition     = !strcontains(helm_release.garuda.values[0], "backboneMode") && !strcontains(helm_release.garuda.values[0], "nodePinning") && !strcontains(helm_release.garuda.values[0], "backboneGateway")
    error_message = "without kube_ovn the garuda chart values must not mention backboneMode, nodePinning or backboneGateway (chart defaults: bridge mode, no pinning)."
  }
}

# Kube-OVN's chart default leaves the OVN NB/SB databases in plaintext on the
# hub's node IP (TCP 6641/6642): anyone who can reach it can rewrite the pod
# network. kube_ovn.ssl opts into networking.ENABLE_SSL (TLS, and the client
# certificate check on the database). False and unset add no key, so the
# default values stay byte-identical to the pre-ssl render.
run "kube_ovn_ssl_enables_chart_tls" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
      ssl            = true
    }
  }

  # Object equality is type-strict: a string "true" fails this too.
  assert {
    condition     = yamldecode(helm_release.kube_ovn[0].values[0]).networking == { IFACE = "mesh0", ENABLE_SSL = true }
    error_message = "kube_ovn.ssl = true must set the boolean networking.ENABLE_SSL=true next to networking.IFACE."
  }
}

run "kube_ovn_ssl_default_leaves_chart_values_unchanged" {
  command = plan

  variables {
    kube_ovn = {
      master_node    = "hub"
      master_node_ip = "10.200.0.10"
      iface          = "mesh0"
      mtu            = 1340
      ssl            = false
    }
  }

  # The exact pre-ssl values string carries no ENABLE_SSL key at all.
  assert {
    condition = helm_release.kube_ovn[0].values[0] == yamlencode({
      MASTER_NODES       = "10.200.0.10"
      MASTER_NODES_LABEL = "kube-ovn/role=master"
      networking = {
        IFACE = "mesh0"
      }
      ipv4 = {
        POD_CIDR    = "10.42.0.0/16"
        POD_GATEWAY = "10.42.0.1"
        SVC_CIDR    = "10.43.0.0/16"
      }
    })
    error_message = "kube_ovn.ssl = false must not pass networking.ENABLE_SSL and must render the same values string as before the ssl field existed."
  }
}
