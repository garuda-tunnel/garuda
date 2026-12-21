# First Deploy

This guide walks through deploying the `examples/mini-site` reference topology
for the first time.

## Before you start

Complete all items in [prerequisites](prerequisites.md):

- OpenTofu, Terragrunt, SOPS, `uv`, `ssh-keyscan`
  and `flock` on the controller (the infra unit runs Ansible).
- Cloud provider credentials configured (Proxmox VE for the hub; GCP or Yandex
  Cloud per edge, see [`infra/README.md`](../../examples/mini-site/infra/README.md) → "Edge clouds").
- Stand SSH key pair generated, both files outside VCS under umask 077.
- Container images available from `ghcr.io/garuda-tunnel/garuda-*` (default; override
  image variables if using a custom registry).

## Step 1: Prepare inputs

Each unit has its own variable template. Copy and fill in both:

```bash
cp examples/mini-site/infra/terraform.tfvars.example examples/mini-site/infra/terraform.tfvars
cp examples/mini-site/garuda/terraform.tfvars.example examples/mini-site/garuda/terraform.tfvars
```

Replace every placeholder value. In `infra/`:

- `proxmox` — endpoint, node, pool, datastore, bridge, image, gateway, DNS, and
  the `hub` sizing; `client` (the optional test-client VM) only for a site
  that wants one — a production site leaves it out.
- `ssh_public_key_file`, `ssh_private_key_file`, `known_hosts_file` — absolute
  paths; `known_hosts_file` is appended by the infra unit's `ssh-keyscan`.
- `host_mesh` — `hub_mesh_address`, `subnet` and `key_dir` (a stable absolute
  controller directory the mesh keys are written to from state; the keys live
  in the state, so encrypt it). The site's one MTU input,
  `underlay_mtu` (default 1500, what the internet path between the nodes
  carries), must not exceed any edge cloud's NIC MTU: set 1460 with a GCP edge
  (the plan fails otherwise), and every other MTU (mesh, pods, clients' tunnel) is derived from it.
- `edges` — one entry per edge with `mesh_address` (inside `host_mesh.subnet`,
  unique) and its cloud's sizing: `machine_type`/`region`/`zone` for GCP, or
  `cloud = "yc"` with a `yc = { zone, subnet_id, cores, memory_gb }` object.
- `base_domain`, `env_slug`, `routeros.*`, `operator_ssh_keys`,
  `cloudflare_api_token`, `gcp_credentials_json` (and `yc`,
  `yc_service_account_key_json` for a YC edge).

In `garuda/`:

- `one_cluster` — `hub_node`, `hub_node_ip` (the hub's mesh address),
  `mesh_interface`.
- `edges` — one entry per edge keyed by its **k3s node name** (the infra `edges`
  key), carrying only `ospf_router_id_peer`.
- `backbone_subnet`, `border_subnet`, `firezone_client_subnet`,
  `ospf_router_ids`, `border_router.router_id`, `hub_ros` and
  `routeros_lan_gateway` (when `routeros_enabled`), `cert_manager_email`,
  `ipt_routes_germany_nets`, `firezone_admin_password`,
  `firezone_wireguard_private_key`.

The rest of `garuda/`'s inputs (`cloudflare_hub`, `infra_mesh`, `routeros`)
are copies of `infra/` outputs — Step 3. (`connection_data_hub` is optional
and not read by `garuda/`.)

Do not commit `terraform.tfvars` to version control if it contains real values.
Use SOPS encryption for production inputs.

## Step 2: Apply infra

The `infra/` unit provisions compute VMs, the WireGuard + OSPF host mesh, DNS
records, and one k3s cluster (hub = server, edges = agents) through the
infra.k3s and infra.wgmesh collections:

```bash
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=$(pwd)/known_hosts"  # absolute path
tofu -chdir=examples/mini-site/infra init
tofu -chdir=examples/mini-site/infra plan
tofu -chdir=examples/mini-site/infra apply
```

`ANSIBLE_SSH_ARGS` must name the same file as `known_hosts_file`: the
`ssh-keyscan` step writes there and ansible-role verifies host keys against it.
Expected: hub VM (Proxmox VE) and edge VMs (GCP or YC) are running, every node
has its `mesh0` address, the hub is a k3s server and each edge a joined agent.
DNS records are created.

## Step 3: Start tunstrap and copy the outputs

Before applying `garuda/`, start [tunstrap](https://github.com/AlexMKX/tunstrap/tree/v0.0.3) to open an SSH tunnel to the
hub and materialize its kubeconfig — the site is one cluster, so the hub's
kubeconfig is the only one this unit reads:

```bash
uvx --from git+https://github.com/AlexMKX/tunstrap.git@v0.0.3 tunstrap start < tunnel-config.json > tunnel-state.json
```

Provide an InputSchema JSON configuration with `daemon.materialize` set to
`true`; see the [tunstrap README](https://github.com/AlexMKX/tunstrap/blob/v0.0.3/README.md)
and `examples/local-stand/stand` for the input shape. Protect the input and
output files because they can contain sensitive data. The JSON state is written
to stdout. Set `var.tunnel_path` to the absolute output path in your tfvars or
Terragrunt inputs. When it is empty the providers use an
inert branch (no live API calls).

Then copy the `infra/` outputs the `garuda/` unit consumes into its tfvars:
`cloudflare_hub`, `routeros`, and `mesh` (as `infra_mesh`, as-is):

```bash
tofu -chdir=examples/mini-site/infra output -json cloudflare_hub
tofu -chdir=examples/mini-site/infra output -json routeros
tofu -chdir=examples/mini-site/infra output -json mesh
```

`one_cluster` must agree with `infra_mesh`: `hub_node_ip` is `mesh.hub_ip`,
`mesh_interface` is `mesh.interface`, every
`edges` key is a key of `mesh.nodes`, and `hub_node` is the mesh node whose
`address` is `hub_node_ip` (`mesh.nodes[hub_node].address`). No MTU is passed
here: the pod MTU and `mtu_policy.site_mtu` are derived from `mesh.mtu`
(`infra_mesh.mtu` must be at least 1400). With RouterOS
enabled, `hub_ros.listen_port` must be outside `mesh.wg_port_block`. A mismatch fails
the `garuda/` plan.

## Step 4: Apply garuda

```bash
tofu -chdir=examples/mini-site/garuda init
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

This deploys in dependency order:

1. `garuda_k8s_hub`: namespace bootstrap (Kube-OVN as the primary CNI over the
   host mesh, Multus, the `backbone`/`border` NADs) — in this topology the
   `backbone` NAD is a Kube-OVN attachment on its own Subnet
   (`backbone_subnet`, addresses allocated by the Kube-OVN controller), the
   `border` NAD a host bridge with `host-local` IPAM from `border_subnet`.
2. `border_router_edge` per `edges` key, each pinned to its own node; the hub
   `border_router`, `cert_manager`, `k8s_gateway_bootstrap`, the CNPG operator
   and the Firezone database, pinned to `hub_node`.
3. `firezone/kube` and `ipt_server/kube` on the hub.
4. When `routeros_enabled`: `wireguard/tunnel`, `wireguard/routeros` and the
   `wg-hub-ros` `wireguard/kube` deployment (the hub↔RouterOS tunnel).

**Note on Firezone OIDC.** OIDC providers are reconciled automatically on every
apply and pod recreation — no second apply is needed (see the
[firezone repo](https://github.com/garuda-tunnel/firezone)).

Expected: all workloads are running. OSPF adjacencies are up. The RouterOS
tunnel is active when enabled. Firezone is reachable at the configured FQDN
with a valid TLS cert.

## Step 5: Check for drift

```bash
tofu -chdir=examples/mini-site/garuda plan -detailed-exitcode
```

Expected: exit code 0 (no changes). The end-to-end tests run only in the local
stand: [`examples/local-stand/e2e/README.md`](../../examples/local-stand/e2e/README.md).

## Update

To update workloads after a code change:

```bash
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

Terraform detects changes and re-applies only affected modules. Helm releases are
upgraded in place; Kubernetes resources are patched.

## Destroy

Edge addresses (GCP and Yandex Cloud) have `prevent_destroy`; see
[GCP edge addresses](../operations/deploy-update-destroy.md#gcp-edge-addresses) before destroying.

Destroy in reverse order:

```bash
tofu -chdir=examples/mini-site/garuda destroy
tofu -chdir=examples/mini-site/infra destroy
```

## Further reading

- [Deploy / update / destroy runbook](../operations/deploy-update-destroy.md)
- [Troubleshooting](../operations/troubleshooting.md)
- [Reference topology](reference-topology.md)
