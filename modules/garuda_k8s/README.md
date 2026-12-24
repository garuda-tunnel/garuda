# garuda_k8s

Bootstraps one Kubernetes namespace with the shared transport plumbing
required by every Garuda edge workload: namespace, two
`NetworkAttachmentDefinition` resources (`backbone`, `border`), a network
metadata `ConfigMap`, optionally the Multus CNI DaemonSet, and a
namespace-scoped Stakater Reloader for secret-triggered pod rollouts.

The module is a thin wrapper over `helm_release` rendering the bundled
chart at `${path.module}/charts/garuda`.

## Inputs

| Variable          | Default     | Description |
|-------------------|-------------|-------------|
| `namespace`       | `"garuda"`  | DNS-1123 label for the Kubernetes namespace. |
| `backbone_subnet` | (required)  | CIDR for the `backbone` NAD's host-local IPAM, e.g. `10.250.0.0/24`. Must not overlap the `kube_ovn` pod/service CIDRs (defaults `10.42.0.0/16`, `10.43.0.0/16`), so avoid `10.42.x`/`10.43.x`. |
| `border_subnet`   | (required)  | CIDR for the `border` NAD's host-local IPAM, e.g. `10.251.0.0/24`. Same no-overlap rule as `backbone_subnet`. |
| `mtu_policy`      | `{ site_mtu = 1330 }` | Site MTU/MSS policy object, same type/validation as the component modules; `effective_mtu` becomes the `border` NAD's bridge `mtu`. A NAD MTU reaches only new sandboxes: pass the same `mtu_policy` to the `garuda_guest` of every `border`-attached workload (hash-only input), so a change rolls those pods; the host bridge MTU then follows its smallest port by itself. |
| `install_cni`     | `true`      | When `true`, install Multus from vendored manifests. Set `false` when CNI is pre-installed. |
| `kube_ovn`        | `null`      | Opt-in Kube-OVN primary CNI for the one-cluster (host mesh) topology, see [Kube-OVN mode](#kube-ovn-mode). `{ master_node, master_node_ip, iface, mtu, pod_cidr = "10.42.0.0/16", pod_gateway = "10.42.0.1", svc_cidr = "10.43.0.0/16", ssl = false }` (`master_node_ip` and `pod_gateway` IPv4; `pod_gateway` inside `pod_cidr`; `pod_cidr` and `svc_cidr` disjoint; `backbone_subnet` and `border_subnet` each outside both; `mtu` a whole number ≥ 1280; `ssl` enables TLS on the OVN databases, see [TLS on the OVN databases](#tls-on-the-ovn-databases)). Requires `install_cni = true`. |

## Outputs

| Output              | Description |
|---------------------|-------------|
| `namespace`         | Echo of `var.namespace`, returned only once the CNI/NAD bootstrap, MAP propagation and Reloader install are done. Pass to `modules/wireguard/kube`. |
| `backbone_nad_name` | Static value `"backbone"`. |
| `border_nad_name`   | Static value `"border"`. |

## Providers

The module declares only `required_providers`. The caller must pass aliased
`helm` and `kubernetes` providers via the `providers` block:

```hcl
module "garuda_k8s_pt" {
  source = "../../../modules/garuda_k8s"
  providers = {
    helm       = helm.pt
    kubernetes = kubernetes.pt
  }
  backbone_subnet = "10.250.0.0/24"
  border_subnet   = "10.251.0.0/24"
}
```

The subnets above sit outside the k3s pod and service CIDRs (`10.42.0.0/16`,
`10.43.0.0/16`), which `kube_ovn` requires (and which keeps the example valid
for both modes; in bridge mode the overlap would not be rejected, but an
address that is also a pod or service CIDR is never what a site wants).

## Kube-OVN mode

With `kube_ovn` set, the module installs [Kube-OVN](https://github.com/kubeovn/kube-ovn)
as the primary CNI before garuda-cni, so all nodes of a site form one
k3s cluster over the host mesh instead of one cluster per node. `master_node`
is the k3s node name of the hub, `master_node_ip` its mesh address (Kube-OVN
`MASTER_NODES`), `iface` the mesh interface the Geneve tunnels run on
(`networking.IFACE`), `mtu` the pod MTU (the mesh interface MTU minus Geneve's
58 bytes over IPv4), injected as `--mtu` into kube-ovn-cni through a helm
postrender: it sets the pods, `ovn0` and the join subnet to one number (the
v1 chart has no MTU value; otherwise kube-ovn-cni takes the `iface` MTU − 100).
The three CIDR fields default to the k3s service CIDRs and rarely change.

What it adds:

- `kubernetes_labels.kube_ovn_master`: the hub node gets `kube-ovn/role=master`.
  The chart's own `ovn-central` already has a *required* node affinity on that
  label, so the OVN database stays on the hub. The resource owns only this one
  key through its own field manager (`garuda-k8s-kube-ovn`), so a re-apply
  never adopts or fights the node labels Kube-OVN writes itself.
- `MutatingAdmissionPolicy` `garuda-pin-kube-ovn-controller` (+ binding): adds
  `nodeSelector: {kube-ovn/role: master}` to every `kube-ovn-controller` pod
  in `kube-system` at admission. Why a policy and not a chart value: the
  v1.17.3 `controller-deploy.yaml` gives the controller only a
  `preferredDuringScheduling` affinity and a fixed `nodeSelector`
  (`kubernetes.io/os: linux`), with no value to change either, so the spike
  saw it land on an edge node and edge recovery become dependent on it.
  `failurePolicy: Fail` and `reinvocationPolicy: Never`, like every other
  admission policy of this module. The mutation is a `JSONPatch` (`add` of
  the key `kube-ovn/role` under `/spec/nodeSelector`), not an apply
  configuration: `nodeSelector` is an atomic map, which apply configurations
  may not modify, and the leaf-key `add` keeps the chart's own
  `kubernetes.io/os` selector.
- `time_sleep.kube_ovn_pin_propagation` (10 s): a binding is enforced only a
  few seconds after it is created, and `depends_on` orders creation without
  waiting for that. The sleep sits between the binding and the release so the
  first controller pod is admitted under the pin. The same latency applies to
  the two MAPs and their bindings of the garuda chart; `time_sleep.
  map_propagation` (10 s, downstream of `helm_release.garuda`) absorbs it for
  everything that is applied after the module. A MAP has no status to wait
  for, so a sleep is the only mechanism; both are 2x the observed 3-5 s.
- `helm_release.kube_ovn` (`kube-system`, `wait = true`, `timeout = 900`),
  dependent on the label and on that sleep so the pin is in force before the
  release creates the controller pod. garuda-cni then depends on it.
  `MASTER_NODES_LABEL` is passed explicitly as `kube-ovn/role=master` (the
  chart default): the Node label, the controller pin and the chart's own
  `ovn-central` affinity are one value in `main.tf`
  (`local.kube_ovn_master_label`), so a chart bump that changes the default
  cannot leave the hub unlabelled for it. A helm postrender adds
  `--mtu=<kube_ovn.mtu>` right after the chart's `--iface=` argument of
  kube-ovn-cni (the chart has no value for it).
  The chart is third-party: its `repository`, `chart` and `version` are
  literals in `main.tf`, not selected by `oci_prefix`, and carry no
  `# renovate:` annotation (Renovate's built-in `terraform` manager tracks
  the pin).
- garuda-cni gets the Kube-OVN CNI paths (`cniPaths`: conf dir
  `/etc/cni/net.d`, shim bin dir `/opt/cni/bin`), Multus
  `namespaceIsolation: true` (the backbone Subnet is namespaced) and the
  matching `persistentConf` (the shim conf, whose `clusterNetwork` is
  `/host/etc/cni/net.d/01-kube-ovn.conflist`). The Multus daemon's own `binDir`
  stays the k3s one. Thick Multus ignores the shim request's `CNI_PATH`, so
  the chart sets the daemon's own `CNI_PATH` to `/opt/cni/bin`; this value
  must equal the `cnibin` volume's container mount path. Multus searches
  `binDir` and `CNI_PATH`, so the k3s-shipped `bridge`/`host-local` of the
  border NAD and Kube-OVN's binaries each resolve from their own directory.
  Without it the garuda pre-install hook fails with `failed to find plugin
  "kube-ovn" in path [/var/lib/rancher/k3s/data/cni]` (the gate run, k3s
  `binDir` only).
  `persistentConf` is **byte-exact**, not JSON-equal: the
  `persist-multus-conf` init container writes this string, the daemon
  generates its own `00-multus.conf`, and the e2e suite (`test_10_health.py`)
  and the gate compare the two with `cmp`. The daemon's key order is
  `binDir, capabilities, cniVersion, logLevel, name, clusterNetwork,
  namespaceIsolation, type`; the same keys in another order (the first
  version had the last two swapped) fails `cmp` on every node. The Helm
  golden `tests/golden/garuda-cni-kube-ovn.yaml` pins the string; copy a
  change from the generated file on a node, do not sort it.
  Flannel mode (`kube_ovn = null`) passes none of these keys and renders
  exactly as before.
- the garuda chart gets `backboneMode: kube-ovn`, `backboneGateway`
  (= first host of `backbone_subnet`) and `nodePinning.enabled: true`. In that
  mode the chart renders, in addition to everything it renders in bridge mode:
  - `Vpc` `<namespace>-backbone-vpc` and `Subnet` `<namespace>-backbone`
    (Kube-OVN CRDs): the backbone lives in its own Vpc, so nothing in another
    namespace can route to it. Subnet
    `private: true` is deliberately not used: its ACL drops foreign-source
    transit and OSPF hellos. `natOutgoing: false`, no acls.
    The Vpc name must differ from the Subnet name: Kube-OVN refuses a Subnet
    whose `spec.vpc` has the same name (`ValidateLogicalSwitchFailed`, "subnet
    ... and vpc ... cannot have the same name"; the Subnet then stays
    `Ready=False` and no pod gets a backbone address). That is why the Vpc
    carries the `-vpc` suffix; the Subnet keeps the plain name the e2e suite
    and operators read, and the NAD provider stays `backbone.<namespace>.ovn`.
  - the `backbone` NAD switches to `type: kube-ovn` on provider
    `backbone.<namespace>.ovn`; the NAD keeps its name, so `garuda_guest` and
    the fabric MAP need no change. The `border` NAD is untouched.
  - `ValidatingAdmissionPolicy` `garuda-backbone-port-security` (+ binding,
    namespace-scoped, `Deny`): rejects any pod annotation
    `<anything>.ovn.kubernetes.io/port_security: "true"`. Port security makes
    OVN drop packets whose source address is not the pod's own, which silently
    breaks OSPF and transit over the backbone. Kube-OVN's own `*.ovn.
    kubernetes.io/*` writes are admitted (only the value `"true"` of that
    one key is denied).
  - `ValidatingAdmissionPolicy` `garuda-backbone-subnet-owner` (+ binding,
    every namespace EXCEPT `<namespace>` and `kube-system`, `Deny`; the platform
    never gates itself): Kube-OVN honours a pod's or
    a namespace's `ovn.kubernetes.io/logical_switch` annotation without
    checking the Subnet's or Vpc's `namespaces`, so any foreign pod naming
    `<namespace>-backbone` got a backbone address (found on the stand). The
    VAP denies Pods and Namespaces whose `*ovn[.<iface>].kubernetes.io/
    logical_switch` value lists `<namespace>-backbone` (spec D12). It also denies
    explicit `<namespace>/backbone` references in `k8s.v1.cni.cncf.io/networks`
    and `v1.multus-cni.io/default-network` (comma lists or JSON selectors):
    Kube-OVN reserves an IP/LSP before Multus namespaceIsolation rejects the
    sandbox. Unqualified NAD names resolve in the pod's own namespace.
    Foreign JSON selectors must not contain backslashes (including JSON
    escapes), since CEL cannot decode JSON safely. This is the only restriction
    applied to all foreign JSON selectors; nested options such as `cni-args`,
    `bandwidth` and `portMappings` remain allowed unless both literal
    `"<namespace>"` and `"backbone"` tokens occur. In that case nested objects
    or braces inside strings fail closed against hiding the backbone reference.
    Not
    covered: an `IPPool` CR whose `spec.subnet` is the backbone, named
    through `ovn.kubernetes.io/ip_pool`. That needs cluster-scoped
    `kubeovn.io/ippools` rights, which is RBAC, not namespace isolation;
    literal `ip_address`/`ip_pool` values stay inside the Subnet Kube-OVN
    already selected (`ErrOutOfRange`).
  - `MutatingAdmissionPolicy` `garuda-pin-node` (+ binding, namespace-scoped):
    a pod annotated `net.garuda-tunnel/node: <k3s node name>` (set by
    `garuda_guest`'s `node` input) gets `nodeSelector kubernetes.io/hostname:
    <node>` at admission. CREATE only, `JSONPatch` (nodeSelector is an atomic
    map), `failurePolicy: Fail`, `reinvocationPolicy: Never`. The pin only
    works in Kube-OVN mode: on flannel every node is its own cluster.

One cluster, one readiness gate: the garuda chart's `multus-readiness`
pre-install/pre-upgrade hook waits for `kubectl wait node --all` Ready
(`nodeReadyTimeout`), so in Kube-OVN mode a single NotReady edge node blocks
every upgrade of the garuda chart on the hub until it is Ready again or the
hook times out (the Job fails and Helm fails the upgrade). In bridge mode each
node is its own cluster and only that node is affected. The gate can be
skipped for one release with `multusReadiness.enabled=false`
(`docs/operations/operator-runbook-sub-project-d-rollout.md`).

Trap: an installed node cannot be switched between flannel and Kube-OVN in
place — the OVN database remembers node IPs. Changing `kube_ovn` from or to
`null` requires rebuilding the cluster (spec N1). `install_cni = false`
together with `kube_ovn` is rejected: the operator's Multus would keep the
k3s CNI paths and pods would never get a primary NIC.

Trap: never replace the garuda release to deploy a chart change. `tofu apply
-replace=...helm_release.garuda` (or a destroy/create of the release) deletes
the admission policies, their bindings and the profile ConfigMaps and
recreates them under the same names; the API server then serves the bindings
with stale parameters and denies every fabric pod with `no params found for
policy binding ... parameterNotFoundAction`, for as long as those objects
exist (observed for over 15 minutes on the stand with all objects present).
It is not a defect of the policies: only a restart of the API server (k3s on
the hub) cleared it. Deploy chart changes as an upgrade (the chart is local,
so Helm sees a change only through `Chart.yaml` `version`; the stand
procedure is in `examples/local-stand/README.md`).

### TLS on the OVN databases

`kube_ovn.ssl = true` sets the chart value `networking.ENABLE_SSL`. With the
chart default (`false`) `ovn-central` runs `hostNetwork` on the hub and the
OVN NB/SB databases listen in plaintext on the hub's node IP (TCP 6641/6642 —
standalone NB/SB with a single master; 6643/6644 exist only with Raft): anyone
who can reach that address can rewrite the pod network.

Everything below is per upstream source, chart v1.17.4; no live apply was run.

- The chart renders the Secret `kube-ovn-tls` (`cacert`, `cert`, `key`: one
  CA and one leaf certificate with the CN `ovn`, both valid 10 years). On
  install the material is generated once; on every upgrade the template
  looks the Secret up and reuses exactly what is there
  (`templates/ovn-tls-secret.yaml`). The workloads already mount the Secret
  as `optional: true` in the default render, so enabling it is a plain
  values change.
- Mounted by every component that connects to NB/SB over the network:
  `ovn-central`, `kube-ovn-controller`, `ovs-ovn` (ovn-controller),
  `kube-ovn-monitor` and `kube-ovn-pinger`. `kube-ovn-cni` does not mount it
  and does not need to: its daemon talks to the local OVS socket
  (`start-cniserver.sh`), not to the databases.
- The databases then require a client certificate signed by that CA
  (client-certificate authentication), not just encryption: `start-db.sh`
  starts `ovsdb-server` with `--ca-cert=<cacert>`, and OVS's SSL context
  then verifies the peer and fails the handshake when no certificate is
  presented (`lib/stream-ssl.c`,
  `SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT`; only `--ca-cert=none`
  would turn that off, which nothing here passes). A plaintext client on
  6641/6642 is therefore refused.
- Limit: `ovn-controller` checks the database's certificate against the CA
  (`ovn-northd` uses the local unix socket in this standalone setup), but
  Kube-OVN's Go OVSDB clients do not
  (`pkg/ovsdb/client/client.go`, `InsecureSkipVerify: true`), and one shared
  key is mounted on every node (`ovs-ovn`, `kube-ovn-pinger`). It keeps out
  hosts and pods that do not have the key; it does not protect against a
  compromised node, or against anyone who can read the `kube-ovn-tls` Secret.

Enabling it on a running cluster restarts all six `ENABLE_SSL` consumers —
`ovn-central`, `kube-ovn-controller`, `kube-ovn-monitor`, `kube-ovn-pinger`,
and on every node the `ovs-ovn` and `kube-ovn-cni` DaemonSets — in the same
Helm upgrade, concurrently. `ovn-central`'s `maxUnavailable: 1` takes the
databases down once. `ovs-ovn` (ovn-controller) keeps its installed flows
until it reconnects to SB; `kube-ovn-cni` has no SB session and simply
restarts. Expect a brief control-plane pause while the existing data plane
keeps forwarding. Plan it like a CNI upgrade, not a free toggle.

Renewal: `kube-ovn-controller` runs a TLS manager that renews the shared
CA + certificate in the Secret at half-life (it checks every 8760h and at
~5 years generates a new CA and leaf, `pkg/controller/kube_ovn_tls.go`).
The new files are picked up without a rollout: `ovs-ovn` and `ovn-central`
run `kube-ovn-tls-reload.sh`, which reloads ovsdb-server (`set-ssl` +
reconnect) and restarts ovn-controller/northd on a hash change (standalone,
`ovn-ctl restart_northd` also briefly restarts the NB/SB ovsdb-server), and the Go
clients (controller, monitor, pinger) load the pair from the mount on every
connection (`pkg/ovsdb/client/client.go`, `GetClientCertificate`).
Terraform state is unaffected: the helm provider does not track the
Secret's data, and on the next upgrade the chart's `lookup` finds the
renewed material and keeps it.

Re-apply safety: `lookup` returns the live Secret only while the cluster is
reachable. An apply always renders against it (the helm provider upgrades
with a live client, `DryRun = false`), so the existing material is found and
reused, and nothing about the Secret reaches Terraform state — with the
provider's `manifest` experiment off (the default, and this repo does not
enable it) `tofu plan` never renders the chart at all, so there is no
perpetual diff from the regenerated material. Do not turn that experiment on
together with `ssl = true`: a plan's dry-run has no `lookup`, so it renders
fresh key material every time and the diff never clears. `helm template`
offline has no cluster either: it renders freshly generated material. Never
"preview" the Secret by rendering the chart offline and applying the output:
that material is a different CA and would lock every component out.

## Reloader (secret-triggered rollouts)

The module installs [Stakater Reloader](https://github.com/stakater/Reloader)
(chart `oci://ghcr.io/stakater/charts/reloader`, Renovate-tracked via the
annotation in `main.tf`) in the module namespace, so a Secret change can roll
consuming pods without the secret value ever entering Helm values. It is
namespace-scoped by three settings:

- `reloader.watchGlobally=false` — its RBAC is a Role + RoleBinding in the
  module namespace, never a ClusterRole on Secrets.
- `reloader.reloadStrategy=annotations` — it rolls via a Deployment annotation
  instead of injecting env vars into containers Helm owns.
- `reloader.ignoreConfigMaps=true` — only Secret rollouts are in scope.

The Role that `watchGlobally=false` buys can read every Secret in the
module namespace: Reloader must watch them all to detect updates. It can
only read (get/list/watch) and never write, but anything stored in the
module namespace is observable by it — keep that in mind before placing
unrelated Secrets there.

Consumers opt in per Deployment with the annotation (value = Secret name):

```yaml
metadata:
  annotations:
    secret.reloader.stakater.com/reload: <name>-credentials
```

## Multus sizing and pod-reaper scope

- The Multus daemon (`kube-multus`) runs with a 256Mi memory limit and no CPU
  limit (request `100m` / `96Mi`). Upstream's `100m` / `50Mi` is too small for
  a node with several Multus-attached pods: after a reboot the daemon thrashes
  its page cache, is CPU-throttled, misses its API deadlines, and no pod gets a
  sandbox (issue #179). Measured on a hub: steady 67–68Mi (about 11Mi anon),
  peak 75Mi, so 256Mi is ≈3.4× peak.
- The pod reaper only reaps pods that are unready longer than
  `podReaper.maxUnready` **and** have a container (init containers included) in
  one of `podReaper.containerStatuses` (`CrashLoopBackOff`, `Error`,
  `StartError`, `CreateContainerError`). Pods still in `ContainerCreating` /
  `PodInitializing` (no sandbox yet) are not reaped: replacing them only adds
  CNI load. Pods that start without their Multus interfaces and crash-loop are
  still replaced (ADR 0002). A pod that is `Running` but never Ready is no
  longer reaped.
- The reaper is scoped to pods labelled `app.kubernetes.io/part-of=garuda`. The
  `garuda-multus-ready` Helm hook pod deliberately does not carry that label;
  keep any new hook pod unlabelled the same way.
- The `persist-multus-conf` init container writes `00-multus-persistent.conf`
  into the CNI conf dir so a rebooting node never boots flannel-only (ADR 0002
  amendment, 2026-11-12). Removing garuda-cni from a node requires deleting
  that file by hand, otherwise new pods' CNI ADD waits forever for a daemon
  that is no longer there.

## What this module does NOT do

- No workload pods. See `modules/wireguard/kube` for the WireGuard endpoint.
- No CNI binaries beyond the Multus shim. On a node the host CNI binaries come from the primary CNI, never from this module: in Kube-OVN mode the kube-ovn chart's `install-cni` container (DaemonSet `kube-ovn-cni`) writes `kube-ovn` and its bundled plugins (loopback, portmap, macvlan, ipvlan) to `/opt/cni/bin`; in bridge mode k3s ships `bridge`, `host-local`, `portmap` and flannel in `/var/lib/rancher/k3s/data/cni`. The `border` NAD (and `backbone` in bridge mode) uses only that k3s-shipped `bridge`/`host-local` pair. What this module does install on the node is the Multus thick shim: the garuda-cni chart's `install-multus-binary` init container copies it into `cniPaths.shimHostDir` (the k3s dir, `/opt/cni/bin` in Kube-OVN mode), and the in-cluster Multus DaemonSet runs it. `modules/k3s_cloud_init` installs k3s only (plus the cni-reload unit), no CNI binaries.
- No `hostNetwork` for Garuda workload pods. The Multus CNI DaemonSet installed when `install_cni = true` does use `hostNetwork` because that is how the CNI plugin binary is delivered to the kubelet; that exception is scoped to `kube-system` CNI installation, not application workloads.
- No kubeconfig fetch. Consumers can use [tunstrap](https://github.com/AlexMKX/tunstrap/tree/v0.0.3) to fetch `/etc/rancher/k3s/k3s.yaml` over SSH and rewrite the apiserver `server:` URL to a local SSH forward.
- No cluster-init / multi-node clustering. The module joins nodes to nothing: in Kube-OVN mode the cluster over the host mesh already exists (mini-site: `examples/mini-site/infra` builds it through the infra.k3s collection), in bridge mode each node is its own single-node k3s server.
