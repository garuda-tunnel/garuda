# Module Execution Model

> **Rewrite note.** This document previously described the removed
> `linux_apply` → Ansible → Docker Compose execution model. That model was
> eliminated in the k3s migration. This page now describes the current
> Terraform → Helm/Kubernetes execution model.

## Chain

```
compute module (yc_compute_host / gcp_compute_host / proxmox)
  -> outputs connection_data (including instance_token, SSH host)
  -> infra.k3s.host + infra.easytier.mesh (ansible-role runner: the host mesh)
  -> infra.k3s.k3s (hub = initial server, edges = agents: one cluster)
  -> outputs connection_data_* and mesh
  -> garuda-tunnel (SSH tunnel + kubeconfig fetch + server: rewrite)
  -> patched kubeconfig at local path
  -> garuda/ providers.tf (helm.hub + kubernetes.hub)
  -> workload module (firezone/kube, ipt_server/kube, border_router, ...)
  -> helm_release resource -> Helm chart apply -> Kubernetes Deployment/Service/...
  -> FRR sidecar container (same pod network namespace as workload)
```

## Layers

**Compute modules** (`yc_compute_host`, `gcp_compute_host`) provision VMs and
output `connection_data`. They are responsible for:

- Creating the host VM.
- Seeding the stand SSH public key (`ssh_public_key`) for the bootstrap user.
- Populating `connection_data.instance_token` from the cloud instance ID.

**infra.k3s / infra.easytier** (`examples/mini-site/infra/k3s.tf`,
`mesh.tf`) prepare each node, bring up the host mesh and install k3s — the hub
as the `initial` server, then every edge as an `agent` joining the hub's mesh
address. mini-site no longer installs k3s through cloud-init
(`modules/k3s_cloud_init` remains available for that): its compute modules get
no `user_data_parts` at all, k3s comes from the collection.

**`garuda-tunnel`** (external tool, run before `tofu apply`) opens an SSH
tunnel to the hub, fetches `/etc/rancher/k3s/k3s.yaml`, rewrites `server:` to
the local forwarded port, and materializes the patched kubeconfig at a local
path. It writes a JSON state file (`OutputSchema`) that the `garuda/` unit
reads via `var.tunnel_path`.

**`garuda/` provider configuration** (`providers.tf`) reads the hub kubeconfig
path from `local.hub_kubeconfig_path` (derived from the tunnel state JSON).
The site is one cluster, so there is one pair of aliased `helm.hub` and
`kubernetes.hub` providers and every workload module is passed that pair. When
`var.tunnel_path` is empty (unit tests, `tofu init`), the providers fall back
to an inert loopback configuration.

**`modules/garuda_k8s`** bootstraps the cluster's `garuda` namespace: installs
Kube-OVN (when `kube_ovn` is set — the primary CNI over the host mesh), the
Multus DaemonSet, and creates `NetworkAttachmentDefinition` resources for the
`backbone` and `border` secondary networks — `border` always a host bridge with
`host-local` IPAM, `backbone` a Kube-OVN attachment in Kube-OVN mode (a Subnet
in its own Vpc) and the same kind of host bridge otherwise. This is a
prerequisite for all workload modules on that cluster.

**Workload modules** (`firezone/kube`, `ipt_server/kube`, `border_router`,
`wireguard/kube`, ...) accept workload-specific configuration and create a
`helm_release` resource. The Helm chart bundles the workload Deployment,
Services, ConfigMaps, and Secrets. If the workload needs OSPF, the chart
declares `frr-sidecar` from `oci://ghcr.io/garuda-tunnel/charts` as a Helm
dependency and renders the FRR sidecar container into the same pod. Workloads
that must run on a particular node are pinned through `garuda_guest.node`
(`nodeSelector kubernetes.io/hostname=<node>`): the hub workloads and the
Firezone database to the hub, each edge's border-router to the edge node.

## Dependency rule

Workload modules must declare exactly one explicit `depends_on`, and that
dependency must be the **same-cluster `garuda_k8s` module only**:

```hcl
module "ipt_server_kube" {
  # ... inputs ...
  depends_on = [module.garuda_k8s_hub]
}
```

**Why.** The `garuda_k8s` module installs Multus and creates the NADs that
workload pods require. Without this `depends_on`, Terraform may schedule the
workload `helm_release` before the NADs exist, causing pod scheduling failures.

**No cross-cluster `depends_on`.** A module graph that spans clusters forces
Terraform to track the full output graph of the dependency and causes
re-apply whenever any output of that module changes. With one cluster per
terraform root this does not arise inside a unit; two clusters are two roots,
coordinated through outputs, OSPF or application-level retry.

**Provider aliases.** A root that reads more than one kubeconfig still needs
explicit aliased `helm.<alias>` and `kubernetes.<alias>` providers in
`providers.tf` and explicit module blocks in `main.tf` (Terraform does not
support `for_each` on provider aliases at the module level). `examples/mini-site`
needs one: adding an edge is an `infra/` `edges` entry and a `garuda/` `edges`
entry — the edge's border-router is a `for_each` over that map on the hub
provider pair.

## Image build and publish pipeline

Workload container images are built and published by their respective component
repositories:

| Component         | Repository                          | Image                                     |
|-------------------|-------------------------------------|-------------------------------------------|
| WireGuard         | `garuda-tunnel/wireguard`          | `ghcr.io/garuda-tunnel/garuda-wireguard`        |
| Firezone          | `garuda-tunnel/firezone`           | `ghcr.io/garuda-tunnel/garuda-firezone`         |
| Router (ipt_server) | `garuda-tunnel/router`           | `ghcr.io/garuda-tunnel/garuda-ipt-server`       |
| Border Router     | `garuda-tunnel/border-router`      | `ghcr.io/garuda-tunnel/garuda-border-router`    |
| conntrack-log     | `garuda-tunnel/audit`              | `ghcr.io/garuda-tunnel/garuda-conntrack-log`    |
| FRR sidecar       | `garuda-tunnel/frr-sidecar`        | `oci://ghcr.io/garuda-tunnel/charts/frr-sidecar` |

The umbrella publishes no workload images. Image references are defaulted in each
component module's `variables.tf`.

## Related

- [connection_data contract](connection-data.md)
- [Architecture — planes and node roles](../concepts/architecture.md)
- [Prerequisites — garuda-tunnel](../getting-started/prerequisites.md#garuda-tunnel-and-kubeconfigs)
