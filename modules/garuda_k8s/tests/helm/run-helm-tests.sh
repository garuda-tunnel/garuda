#!/usr/bin/env bash
# Helm-level tests for modules/garuda_k8s.
# Runs `helm lint` and `helm template` for both bundled charts:
#   * garuda      — NetworkAttachmentDefinitions + network-meta ConfigMap.
#   * garuda-cni  — vendored Multus DaemonSet, gated by
#                   installCni for the operator-already-installed case.
#
# Scenarios diffed against tests/golden/*.yaml:
#   * garuda.yaml             — main chart, sole rendering (no toggles).
#   * garuda-cni-default.yaml — garuda-cni with installCni=true.
#   * garuda-cni-disabled.yaml — garuda-cni with installCni=false (empty render).
#   * garuda-cni-kube-ovn.yaml — garuda-cni with the Kube-OVN primary CNI
#                 (non-flannel CNI paths, namespace isolation; the values
#                 modules/garuda_k8s/main.tf passes when kube_ovn is set).
#   * garuda-kube-ovn.yaml    — main chart in Kube-OVN mode (backbone on an
#                 isolated Vpc/Subnet, port-security VAP, backbone-subnet
#                 owner VAP, node-pin MAP; the values modules/garuda_k8s/main.tf
#                 passes when kube_ovn is set).
#
# Update goldens: REGEN_GOLDEN=1 ./run-helm-tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="${SCRIPT_DIR}/../.."
GARUDA_CHART="${MODULE_DIR}/charts/garuda"
CNI_CHART="${MODULE_DIR}/charts/garuda-cni"
GOLDEN_DIR="${SCRIPT_DIR}/../golden"
KUBE_OVN_VALUES="${SCRIPT_DIR}/garuda-cni-kube-ovn.values.yaml"

helm lint "${GARUDA_CHART}" \
  --set backboneSubnet=10.42.0.0/24 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2

helm lint "${CNI_CHART}" \
  --set installCni=true

render_garuda() {
  helm template g "${GARUDA_CHART}" \
    --namespace garuda \
    --set backboneSubnet=10.42.0.0/24 \
    --set borderSubnet=10.43.0.0/24 \
    --set borderGateway=10.43.0.1 \
    --set borderRangeStart=10.43.0.2 \
    --set borderMtu=1330
}

render_garuda_layers_off() {
  helm template g "${GARUDA_CHART}" \
    --namespace garuda \
    --set backboneSubnet=10.42.0.0/24 \
    --set borderSubnet=10.43.0.0/24 \
    --set borderGateway=10.43.0.1 \
    --set borderRangeStart=10.43.0.2 \
    --set borderMtu=1330 \
    --set multusReadiness.enabled=false \
    --set podReaper.enabled=false
}

render_cni() {
  local install="$1"
  helm template g "${CNI_CHART}" \
    --namespace garuda \
    --set installCni="${install}"
}

# Kube-OVN primary CNI: the value set modules/garuda_k8s/main.tf passes when
# var.kube_ovn is set. persistentConf is JSON, which `--set-string` cannot
# carry (Helm's strvals parser eats the inner quotes and commas), so it goes
# through a values file exactly as the helm provider receives it from Terraform.
render_cni_kube_ovn() {
  helm template g "${CNI_CHART}" \
    --namespace garuda \
    --values "${KUBE_OVN_VALUES}"
}

# Main chart in Kube-OVN mode: the three keys modules/garuda_k8s/main.tf adds
# to the garuda chart values when var.kube_ovn is set. The backbone moves to
# TEST-NET-1 (192.0.2.0/26, gateway = its first host, as main.tf derives it):
# the k3s pod CIDR default is 10.42.0.0/16, so the bridge-mode 10.42.0.0/24
# backbone would sit inside the pod network and the gateway outside the subnet.
render_garuda_kube_ovn() {
  helm template g "${GARUDA_CHART}" \
    --namespace garuda \
    --set backboneSubnet=192.0.2.0/26 \
    --set borderSubnet=10.43.0.0/24 \
    --set borderGateway=10.43.0.1 \
    --set borderRangeStart=10.43.0.2 \
    --set borderMtu=1330 \
    --set backboneMode=kube-ovn \
    --set backboneGateway=192.0.2.1 \
    --set nodePinning.enabled=true
}

# release-please (helm release-type) bumps the garuda Chart.yaml on every
# release; the render embeds the version (configmap-network-meta chart_version),
# so a raw diff would go red on every release with no functional change.
# Normalizing both sides keeps the goldens release-independent; presence of the
# line is still asserted by the golden itself.
normalize() {
  sed -E 's/^(  chart_version: ").*(")$/\1NORMALIZED\2/'
}

declare -A renders
renders["garuda"]="$(render_garuda | normalize)"
renders["garuda-cni-default"]="$(render_cni true)"
renders["garuda-cni-disabled"]="$(render_cni false)"
renders["garuda-cni-kube-ovn"]="$(render_cni_kube_ovn)"
renders["garuda-kube-ovn"]="$(render_garuda_kube_ovn | normalize)"
renders["garuda-layers-off"]="$(render_garuda_layers_off | normalize)"

# Default (flannel) mode must carry none of the Kube-OVN-only settings: a
# namespace-isolated Multus on flannel would hide every NAD from the pods
# that need it.
if [[ "${renders["garuda-cni-default"]}" == *"namespaceIsolation"* ]]; then
  echo "garuda-cni-default must not render namespaceIsolation (flannel mode)" >&2
  exit 1
fi

cni_kube_ovn_render="${renders["garuda-cni-kube-ovn"]}"
# Thick Multus uses the daemon's environment, not the shim request's CNI_PATH.
# Without the standard bin directory no new pod can execute the primary CNI.
kube_ovn_cni_path="$(printf '%s\n' "${cni_kube_ovn_render}" | sed '/^#/d' | yq 'select(.kind == "DaemonSet") | .spec.template.spec.containers[] | select(.name == "kube-multus") | .env[] | select(.name == "CNI_PATH") | .value' -)"
if [[ ":${kube_ovn_cni_path}:" != *":/opt/cni/bin:"* ]]; then
  echo "garuda-cni-kube-ovn: daemon CNI_PATH must resolve the primary plugin in /opt/cni/bin, got: ${kube_ovn_cni_path}" >&2
  exit 1
fi
# Host plugin storage is configurable; the container always mounts it at /opt/cni/bin.
custom_cni_path="$(helm template g "${CNI_CHART}" --set cniPaths.shimHostDir=/srv/cni/bin |
  yq 'select(.kind == "DaemonSet") | .spec.template.spec.containers[] | select(.name == "kube-multus") | .env[] | select(.name == "CNI_PATH") | .value' -)"
if [[ "${custom_cni_path}" != "/opt/cni/bin" ]]; then
  echo "custom shimHostDir: daemon CNI_PATH must be the container mount /opt/cni/bin, got: ${custom_cni_path}" >&2
  exit 1
fi
for expected in \
  'path: /etc/cni/net.d' \
  '"namespaceIsolation": true' \
  '01-kube-ovn.conflist' \
  '- "/host/opt/cni/bin"'; do
  if [[ "${cni_kube_ovn_render}" != *"${expected}"* ]]; then
    echo "garuda-cni-kube-ovn missing expected Kube-OVN setting: ${expected}" >&2
    exit 1
  fi
done

# The same daemon resources as the default mode (no CPU limit, issue #179).
kube_multus_limits_kube_ovn="$(printf '%s\n' "${cni_kube_ovn_render}" | awk '/^            limits:/ {f=1; next} f && /^              / {print; next} f {exit}')"
if [[ "${kube_multus_limits_kube_ovn}" != '              memory: "256Mi"' ]]; then
  echo "garuda-cni-kube-ovn: kube-multus limits must be exactly memory 256Mi, got: ${kube_multus_limits_kube_ovn}" >&2
  exit 1
fi

cni_render="${renders["garuda-cni-default"]}"
# Negative assertion: persistentConf lands verbatim in the node's CNI dir, so
# a non-JSON string must fail the render, not every sandbox at node boot.
if helm template g "${CNI_CHART}" --set 'persistentConf=not-json' >/dev/null 2>&1; then
  echo "garuda-cni must reject a persistentConf that is not JSON" >&2
  exit 1
fi
for expected in \
  'mountPath: /opt/cni/bin' \
  'path: /var/lib/rancher/k3s/data' \
  '"binDir": "/var/lib/rancher/k3s/data/cni"' \
  'image: "rancher/hardened-multus-thick:v4.2.4-build20260310"'; do
  if [[ "${cni_render}" != *"${expected}"* ]]; then
    echo "garuda-cni-default missing expected CNI setting: ${expected}" >&2
    exit 1
  fi
done

# The persistent shim conf: the daemon deletes its generated 00-multus.conf on
# SIGTERM (every reboot and rollout), so the persist-multus-conf init container
# must write a copy the daemon does not own, delegating to the k3s flannel
# conflist exactly like the generated conf; otherwise boot-time sandboxes are
# built with flannel only (ADR 0002 amendment, 2026-11-12).
for expected in \
  '00-multus-persistent.conf' \
  '"clusterNetwork":"/host/etc/cni/net.d/10-flannel.conflist"'; do
  if [[ "${cni_render}" != *"${expected}"* ]]; then
    echo "garuda-cni-default missing persistent multus conf setting: ${expected}" >&2
    exit 1
  fi
done

garuda_render="${renders["garuda"]}"
for expected in \
  '"type": "host-local"' \
  '"dataDir": "/var/run/cni/backbone"' \
  '"subnet": "10.42.0.0/24"' \
  '"dataDir": "/var/run/cni/border"' \
  '"subnet": "10.43.0.0/24"' \
  '"rangeStart": "10.43.0.2"' \
  '"gateway": "10.43.0.1"' \
  '"mtu": 1330'; do
  if [[ "${garuda_render}" != *"${expected}"* ]]; then
    echo "garuda missing expected host-local setting: ${expected}" >&2
    exit 1
  fi
done

# The fabric MAP matches CREATE and UPDATE, so it also sees pods it already
# mutated (kube-ovn-controller merge-patches the main pods resource). Every
# append to the atomic volumes list must be guarded by exists(): a second
# garuda-intent volume makes the API server reject the update and, under
# Kube-OVN, the pod never gets its IP annotations. Checked in every garuda
# render that carries the MAP (bridge and kube-ovn alike).
for scenario in garuda garuda-layers-off garuda-kube-ovn; do
  fabric_json_patch="$(printf '%s\n' "${renders["${scenario}"]}" | sed '/^#/d' | yq 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-inject-fabric") | .spec.mutations[] | select(.patchType == "JSONPatch") | .jsonPatch.expression' - | tr -s '\n ' ' ')"
  if [[ "${fabric_json_patch}" != *'object.spec.volumes.exists(v, v.name == "garuda-intent")) ? [] : [JSONPatch{op: "add", path: "/spec/volumes/-"'* ]]; then
    echo "${scenario}: MAP garuda-inject-fabric must append volume garuda-intent only when absent (has(object.spec.volumes) && object.spec.volumes.exists(v, v.name == \"garuda-intent\") ? [] : [...]); an unguarded append duplicates the volume on every pod UPDATE" >&2
    exit 1
  fi
done

# Negative assertion: without borderMtu the border NAD must not pin an MTU;
# the bridge plugin default (1500) applies until a value is set from the site.
if helm template g "${GARUDA_CHART}" \
  --namespace garuda \
  --set backboneSubnet=10.42.0.0/24 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2 | grep -q '"mtu"'; then
  echo "border NAD must carry an mtu only when borderMtu is set" >&2
  exit 1
fi

# Pod reaper only reaps pods whose containers started and failed (never pods
# that have no sandbox yet), and Helm hook pods must stay outside its
# part-of=garuda scope. See issue #179.
for expected in \
  'name: CONTAINER_STATUSES' \
  'value: "CrashLoopBackOff,Error,StartError,CreateContainerError"'; do
  if [[ "${garuda_render}" != *"${expected}"* ]]; then
    echo "garuda missing expected pod-reaper setting: ${expected}" >&2
    exit 1
  fi
done
# The hook pod template's labels block: anchored at `kind: Job` → `template:`
# → `labels:` so a label placed above `name: multus-readiness` is caught too.
hook_pod_labels="$(printf '%s\n' "${garuda_render}" | awk '
  /kind: Job$/ {job=1}
  job && /^  template:$/ {in_tpl=1}
  in_tpl && /^      labels:$/ {in_lbl=1; next}
  in_lbl && /^        / {print; next}
  in_lbl {exit}')"
if [[ "${hook_pod_labels}" != *"name: multus-readiness"* || "${hook_pod_labels}" == *"app.kubernetes.io/part-of"* ]]; then
  echo "multus-ready hook pod must not carry app.kubernetes.io/part-of (pod reaper scope)" >&2
  exit 1
fi

# Negative assertion: an empty podReaper.containerStatuses would silently
# disable the reaper; the values schema must reject it.
if helm template g "${GARUDA_CHART}" \
  --namespace garuda \
  --set backboneSubnet=10.42.0.0/24 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2 \
  --set podReaper.containerStatuses= >/dev/null 2>&1; then
  echo "garuda schema must reject an empty podReaper.containerStatuses" >&2
  exit 1
fi

# Multus: memory limit 256Mi and no CPU limit (upstream 100m/50Mi starves it).
kube_multus_limits="$(printf '%s\n' "${cni_render}" | awk '/^            limits:/ {f=1; next} f && /^              / {print; next} f {exit}')"
if [[ "${kube_multus_limits}" != '              memory: "256Mi"' ]]; then
  echo "garuda-cni-default: kube-multus limits must be exactly memory 256Mi, got: ${kube_multus_limits}" >&2
  exit 1
fi

# Negative assertion: whereabouts must be fully gone from the garuda render.
if [[ "${garuda_render}" == *"whereabouts"* ]]; then
  echo "garuda render still references whereabouts" >&2
  exit 1
fi

# Verify layers-off render has no pod-reaper or multus-ready resources.
layers_off_render="${renders["garuda-layers-off"]}"
for forbidden in 'pod-reaper' 'multus-ready'; do
  if echo "${layers_off_render}" | grep -q "${forbidden}"; then
    echo "garuda-layers-off unexpectedly contains '${forbidden}'" >&2
    exit 1
  fi
done

# Bridge mode (the default) must carry none of the Kube-OVN-only objects.
for scenario in garuda garuda-layers-off; do
  for forbidden in 'kind: Subnet' 'kind: Vpc' 'garuda-pin-node' 'garuda-backbone-port-security' 'garuda-backbone-subnet-owner' 'kube-ovn'; do
    if [[ "${renders["${scenario}"]}" == *"${forbidden}"* ]]; then
      echo "${scenario} must not render '${forbidden}' (bridge mode)" >&2
      exit 1
    fi
  done
done

# Kube-OVN mode. Checks follow the plan's Step 1: one backbone NAD of type
# kube-ovn on the namespaced provider, the Subnet in its own Vpc without
# `private` (it would drop transit and OSPF hellos), the node-pin MAP on CREATE
# only, the port-security VAP and the backbone-subnet owner VAP (plan 3 Task 8
# Step 2). The render is multi-document: yq selects a
# document by kind; Helm's `# Source:` and template comment lines are dropped
# first so every selected value compares as a plain scalar.
kube_ovn_render="${renders["garuda-kube-ovn"]}"
kube_ovn_docs="$(printf '%s\n' "${kube_ovn_render}" | sed '/^#/d')"
yq_doc() { printf '%s\n' "${kube_ovn_docs}" | yq "$1" -; }

if [[ "$(yq_doc 'select(.kind == "NetworkAttachmentDefinition" and .metadata.name == "backbone") | .metadata.name' | grep -c .)" != "1" ]]; then
  echo "garuda-kube-ovn must render exactly one NAD named backbone" >&2
  exit 1
fi
backbone_cni="$(yq_doc 'select(.kind == "NetworkAttachmentDefinition" and .metadata.name == "backbone") | .spec.config')"
if [[ "$(printf '%s' "${backbone_cni}" | yq -p json '.type' -)" != "kube-ovn" ]] ||
   [[ "$(printf '%s' "${backbone_cni}" | yq -p json '.provider' -)" != "backbone.garuda.ovn" ]]; then
  echo "garuda-kube-ovn: NAD backbone must be type kube-ovn on provider backbone.garuda.ovn, got: ${backbone_cni}" >&2
  exit 1
fi

subnet="$(yq_doc 'select(.kind == "Subnet") | .metadata.name + " " + .spec.vpc + " " + .spec.provider + " " + .spec.cidrBlock + " " + .spec.gateway')"
if [[ "${subnet}" != "garuda-backbone garuda-backbone-vpc backbone.garuda.ovn 192.0.2.0/26 192.0.2.1" ]]; then
  echo "garuda-kube-ovn: Subnet must be garuda-backbone in distinct Vpc garuda-backbone-vpc on backbone.garuda.ovn, cidrBlock 192.0.2.0/26, gateway 192.0.2.1, got: ${subnet}" >&2
  exit 1
fi
for forbidden_key in private acls; do
  if [[ "$(yq_doc "select(.kind == \"Subnet\") | .spec | has(\"${forbidden_key}\")")" != "false" ]]; then
    echo "garuda-kube-ovn: Subnet garuda-backbone must not carry '${forbidden_key}' (drops foreign-source transit and OSPF hellos)" >&2
    exit 1
  fi
done
if [[ "$(yq_doc 'select(.kind == "Subnet") | .spec.natOutgoing')" != "false" ]] ||
   [[ "$(yq_doc 'select(.kind == "Subnet") | .spec.protocol')" != "IPv4" ]]; then
  echo "garuda-kube-ovn: Subnet garuda-backbone must be protocol IPv4 with natOutgoing false" >&2
  exit 1
fi

if [[ "$(yq_doc 'select(.kind == "Vpc") | .metadata.name')" != "garuda-backbone-vpc" ]] ||
   [[ "$(yq_doc 'select(.kind == "Vpc") | .spec.namespaces | to_json(0)')" != '["garuda"]' ]]; then
  echo "garuda-kube-ovn: Vpc must be garuda-backbone-vpc listing namespace garuda only" >&2
  exit 1
fi

pin_map="$(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.matchConstraints.resourceRules[0].operations | to_json(0)') $(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.mutations[0].patchType') $(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.reinvocationPolicy') $(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.failurePolicy')"
if [[ "${pin_map}" != '["CREATE"] JSONPatch Never Fail' ]]; then
  echo "garuda-kube-ovn: MAP garuda-pin-node must be operations [CREATE], JSONPatch, reinvocationPolicy Never, failurePolicy Fail, got: ${pin_map}" >&2
  exit 1
fi
# JSONPatch, not ApplyConfiguration: nodeSelector is +mapType=atomic. The
# leaf-key add keeps an existing nodeSelector (~1 escapes the slash), the other
# branch creates the map. Same expression as the kube-ovn-controller pin.
if [[ "$(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.matchConditions[0].expression')" != "has(object.metadata.annotations) && 'net.garuda-tunnel/node' in object.metadata.annotations" ]] ||
   [[ "$(yq_doc 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "garuda-pin-node") | .spec.mutations[0].jsonPatch.expression')" != 'has(object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector/kubernetes.io~1hostname", value: object.metadata.annotations['"'"'net.garuda-tunnel/node'"'"']}] : [JSONPatch{op: "add", path: "/spec/nodeSelector", value: {"kubernetes.io/hostname": object.metadata.annotations['"'"'net.garuda-tunnel/node'"'"']}}]' ]]; then
  echo "garuda-kube-ovn: MAP garuda-pin-node must match net.garuda-tunnel/node and patch nodeSelector kubernetes.io/hostname (both nodeSelector branches, JSONPatch)" >&2
  exit 1
fi
if [[ "$(yq_doc 'select(.kind == "MutatingAdmissionPolicyBinding" and .metadata.name == "garuda-pin-node-binding") | .spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]')" != "garuda" ]] ||
   [[ "$(yq_doc 'select(.kind == "MutatingAdmissionPolicyBinding" and .metadata.name == "garuda-pin-node-binding") | .spec.policyName')" != "garuda-pin-node" ]]; then
  echo "garuda-kube-ovn: MAP binding garuda-pin-node-binding must bind garuda-pin-node to namespace garuda" >&2
  exit 1
fi

# The validation expression is compared with its line breaks and indentation
# removed (the template folds it), so it is checked literally: only the value
# 'true' of a key ending .ovn.kubernetes.io/port_security is denied, plus the
# interface-qualified key shape (<provider>.<iface>.kubernetes.io/port_security,
# kube-ovn pod.go when one NAD is attached twice), which endsWith() alone missed.
# The expected string is assembled from the same pieces so it stays readable.
port_vap_expr="$(yq_doc 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "garuda-backbone-port-security") | .spec.validations[0].expression' | tr -s '\n ' ' ' | sed 's/^ *//;s/ *$//')"
port_vap_ops="$(yq_doc 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "garuda-backbone-port-security") | .spec.matchConstraints.resourceRules[0].operations | to_json(0)')"
port_vap_cond="$(yq_doc 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "garuda-backbone-port-security") | .spec.matchConditions[0].expression')"
port_vap_regex="^[^/]+[.]ovn([.][^./]+)?[.]kubernetes[.]io/port_security$"
port_vap_expected="!object.metadata.annotations.exists(k, k.endsWith('.ovn.kubernetes.io/port_security') && object.metadata.annotations[k] == 'true') && !object.metadata.annotations.exists(k, k.matches('${port_vap_regex}') && object.metadata.annotations[k] == 'true')"
if [[ "${port_vap_ops} ${port_vap_cond} ${port_vap_expr}" != '["CREATE","UPDATE"] has(object.metadata.annotations) '"${port_vap_expected}" ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-port-security must run on CREATE+UPDATE, guard has(object.metadata.annotations), and deny only 'true' of keys ending .ovn.kubernetes.io/port_security or matching the interface-qualified form, got: ${port_vap_ops} ${port_vap_cond} ${port_vap_expr}" >&2
  exit 1
fi
# Regression: replay that regex against the key shapes it must separate. The
# plain ovn.kubernetes.io/port_security key is the PRIMARY NIC (provider "ovn")
# and must stay allowed; attachment-level keys, with or without the interface
# segment, must be denied. grep -E is the only extra tool: the pattern is
# POSIX ERE (CEL and RE2 accept the same characters here).
for key in 'backbone.garuda.ovn.kubernetes.io/port_security' \
           'backbone.garuda.ovn.net1.kubernetes.io/port_security'; do
  if ! printf '%s\n' "${key}" | grep -Eq "${port_vap_regex}"; then
    echo "garuda-kube-ovn: VAP garuda-backbone-port-security regex must deny the attachment-level key ${key}, got: ${port_vap_regex}" >&2
    exit 1
  fi
done
for key in 'ovn.kubernetes.io/port_security' \
           'backbone.garuda.ovn.kubernetes.io/ip_address'; do
  if printf '%s\n' "${key}" | grep -Eq "${port_vap_regex}"; then
    echo "garuda-kube-ovn: VAP garuda-backbone-port-security regex must allow the key ${key} (primary NIC plain key / Kube-OVN's own writes), got: ${port_vap_regex}" >&2
    exit 1
  fi
done
if [[ "${kube_ovn_docs}" != *"port_security on a garuda attachment drops transit with foreign addresses (spec A4)"* ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-port-security must carry the spec A4 message" >&2
  exit 1
fi
if [[ "$(yq_doc 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "garuda-backbone-port-security-binding") | .spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]') $(yq_doc 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "garuda-backbone-port-security-binding") | .spec.validationActions | to_json(0)')" != 'garuda ["Deny"]' ]] ||
   [[ "$(yq_doc 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "garuda-backbone-port-security-binding") | .spec.policyName')" != "garuda-backbone-port-security" ]]; then
  echo "garuda-kube-ovn: VAP binding garuda-backbone-port-security-binding must bind garuda-backbone-port-security to namespace garuda with validationActions [Deny]" >&2
  exit 1
fi

# The backbone Subnet owner rule (spec D12): Kube-OVN honours a pod's or a
# namespace's ovn.kubernetes.io/logical_switch annotation without checking the
# Subnet's or Vpc's namespaces (kube-ovn v1.17.3 pod.go getPodDefaultSubnet,
# namespace.go), so a foreign pod that names <ns>-backbone gets a backbone
# address (plan 3 Task 8 Step 2, found live on the stand). The VAP denies that
# on Pods and Namespaces; the binding excludes garuda and kube-system (the platform
# never gates itself). For Namespace objects the
# namespaceSelector is evaluated against the object's own labels
# (apiserver webhook/predicates/namespace.GetNamespaceLabels), so the same
# NotIn rule scopes the Namespace rule to foreign namespaces.
owner_vap='select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "garuda-backbone-subnet-owner")'
owner_binding='select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "garuda-backbone-subnet-owner-binding")'
owner_regex="^[^/]*ovn([.][^./]+)?[.]kubernetes[.]io/logical_switch$"
owner_rules="$(yq_doc "${owner_vap} | .spec.matchConstraints.resourceRules | map([.apiGroups[0], .apiVersions[0], .resources[0], .operations[0], .operations[1]] | join(\" \")) | join(\",\")")"
if [[ "${owner_rules}" != ' v1 pods CREATE UPDATE, v1 namespaces CREATE UPDATE' ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner must run on core v1 pods and namespaces, CREATE+UPDATE only, got: ${owner_rules}" >&2
  exit 1
fi
if [[ "$(yq_doc "${owner_vap} | .spec.matchConditions[0].expression")" != "has(object.metadata.annotations)" ]] ||
   [[ "$(yq_doc "${owner_vap} | .spec.failurePolicy")" != "Fail" ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner must guard has(object.metadata.annotations) and fail closed" >&2
  exit 1
fi
owner_expr="$(yq_doc "${owner_vap} | .spec.validations[0].expression" | tr -s '\n ' ' ' | sed 's/^ *//;s/ *$//')"
owner_expected="!object.metadata.annotations.exists(k, k.matches('${owner_regex}') && 'garuda-backbone' in object.metadata.annotations[k].split(',').map(s, s.trim()))"
if [[ "${owner_expr}" != "${owner_expected}" ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner must deny any *ovn.kubernetes.io/logical_switch annotation whose comma-separated value names garuda-backbone, got: ${owner_expr}" >&2
  exit 1
fi
owner_network_expr="$(yq_doc "${owner_vap} | .spec.validations[1].expression" | tr -s '\n ' ' ' | sed 's/^ *//;s/ *$//')"
owner_network_expected="$(cat <<'CEL' | tr -s '\n ' ' ' | sed 's/^ *//;s/ *$//'
!object.metadata.annotations.exists(k,
  k in ['k8s.v1.cni.cncf.io/networks', 'v1.multus-cni.io/default-network'] &&
  (object.metadata.annotations[k].trim().startsWith('[') ||
   object.metadata.annotations[k].trim().startsWith('{') ?
    object.metadata.annotations[k].contains('\\') ||
    (object.metadata.annotations[k].contains('"garuda"') &&
     object.metadata.annotations[k].contains('"backbone"') &&
      (object.metadata.annotations[k].matches(r'\{[^{}]*\{') ||
       object.metadata.annotations[k].findAll(r'"[^"]*"').exists(s,
         s.contains('{') || s.contains('}')) ||
       object.metadata.annotations[k].findAll(r'\{[^{}]*\}').exists(n,
         n.matches(r'"(?i:namespace)"\s*:\s*"garuda"') &&
         n.matches(r'"(?i:name)"\s*:\s*"backbone"'))))
  :
    object.metadata.annotations[k].split(',').exists(n,
      n.matches(r'^[\x09-\x0d\x85\p{Z}]*garuda[\x09-\x0d\x85\p{Z}]*/[\x09-\x0d\x85\p{Z}]*backbone[\x09-\x0d\x85\p{Z}]*(@[\x09-\x0d\x85\p{Z}]*[^,@/]*)?[\x09-\x0d\x85\p{Z}]*$'))))
CEL
)"
if [[ "$(yq_doc "${owner_vap} | .spec.validations | length")" != "2" ]] ||
   [[ "${owner_network_expr}" != "${owner_network_expected}" ]]; then
  echo "garuda-kube-ovn: subnet owner must also reject explicit backbone NAD selectors in both network annotations (short and JSON forms), got: ${owner_network_expr}" >&2
  exit 1
fi
# Replay the regex against the three key shapes of kube-ovn v1.17.3
# (const.go LogicalSwitchAnnotation[Template]): the primary NIC key, the
# attachment key (<provider> = <nad>.<ns>.ovn) and the interface-qualified
# form (<provider>.<iface>, pod.go when one NAD is attached twice). A key
# with a '/' (a different annotation family) and kube-ovn's own writes must
# stay out. grep -E: the pattern is POSIX ERE (CEL and RE2 agree on it).
for key in 'ovn.kubernetes.io/logical_switch' \
           'backbone.garuda.ovn.kubernetes.io/logical_switch' \
           'backbone.garuda.ovn.net1.kubernetes.io/logical_switch'; do
  if ! printf '%s\n' "${key}" | grep -Eq "${owner_regex}"; then
    echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner regex must match the key ${key}, got: ${owner_regex}" >&2
    exit 1
  fi
done
for key in 'kubeovn.io/logical_switch' \
           'foo/ovn.kubernetes.io/logical_switch' \
           'ovn.kubernetes.io/ip_pool'; do
  if printf '%s\n' "${key}" | grep -Eq "${owner_regex}"; then
    echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner regex must not match the key ${key}, got: ${owner_regex}" >&2
    exit 1
  fi
done
if [[ "${kube_ovn_docs}" != *"only namespace garuda may use the backbone subnet (spec D12)"* ]]; then
  echo "garuda-kube-ovn: VAP garuda-backbone-subnet-owner must carry the spec D12 message" >&2
  exit 1
fi
if [[ "$(yq_doc "${owner_binding} | .spec.matchResources | to_json(0)")" != '{"namespaceSelector":{"matchExpressions":[{"key":"kubernetes.io/metadata.name","operator":"NotIn","values":["garuda","kube-system"]}]}}' ]] ||
   [[ "$(yq_doc "${owner_binding} | .spec.validationActions | to_json(0)")" != '["Deny"]' ]] ||
   [[ "$(yq_doc "${owner_binding} | .spec.policyName")" != "garuda-backbone-subnet-owner" ]]; then
  echo "garuda-kube-ovn: binding garuda-backbone-subnet-owner-binding must exclude garuda and kube-system (NotIn), validationActions [Deny], no other scope, got: $(yq_doc "${owner_binding} | .spec | to_json(0)")" >&2
  exit 1
fi

# The border NAD and the pod reaper are untouched by the mode.
for expected in '"type": "bridge"' 'name: CONTAINER_STATUSES'; do
  if [[ "${kube_ovn_render}" != *"${expected}"* ]]; then
    echo "garuda-kube-ovn missing expected setting kept from bridge mode: ${expected}" >&2
    exit 1
  fi
done

# Negative assertion: kube-ovn mode without nodePinning renders no pin MAP
# (garuda_k8s always enables it, but the chart keys are independent).
if helm template g "${GARUDA_CHART}" \
  --namespace garuda \
  --set backboneSubnet=192.0.2.0/26 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2 \
  --set backboneMode=kube-ovn \
  --set backboneGateway=192.0.2.1 \
  --set nodePinning.enabled=false | grep -q 'garuda-pin-node'; then
  echo "garuda-kube-ovn with nodePinning.enabled=false must not render the garuda-pin-node MAP" >&2
  exit 1
fi

# Negative assertion: kube-ovn mode without backboneGateway must fail the
# render (the Subnet needs a gateway), not apply a Subnet with an empty one.
if helm template g "${GARUDA_CHART}" \
  --namespace garuda \
  --set backboneSubnet=192.0.2.0/26 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2 \
  --set backboneMode=kube-ovn >/dev/null 2>&1; then
  echo "garuda must reject backboneMode=kube-ovn without backboneGateway" >&2
  exit 1
fi

# Negative assertion: the schema must reject an unknown backboneMode.
if helm template g "${GARUDA_CHART}" \
  --namespace garuda \
  --set backboneSubnet=10.42.0.0/24 \
  --set borderSubnet=10.43.0.0/24 \
  --set borderGateway=10.43.0.1 \
  --set borderRangeStart=10.43.0.2 \
  --set backboneMode=macvlan >/dev/null 2>&1; then
  echo "garuda schema must reject a backboneMode outside [bridge, kube-ovn]" >&2
  exit 1
fi

for scenario in "${!renders[@]}"; do
  out="${renders[${scenario}]}"
  golden="${GOLDEN_DIR}/${scenario}.yaml"

  if [[ "${REGEN_GOLDEN:-0}" == "1" ]]; then
    printf '%s\n' "${out}" > "${golden}"
    echo "regenerated ${golden}"
    continue
  fi

  if ! diff -u "${golden}" <(printf '%s\n' "${out}"); then
    echo "golden mismatch for ${scenario}" >&2
    exit 1
  fi

  echo "ok: ${scenario}"
done
