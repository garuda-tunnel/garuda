# Prerequisites

## Required CLI tools

| Tool                            | Purpose                                                           |
|---------------------------------|-------------------------------------------------------------------|
| OpenTofu (>= 1.10)              | Provision infrastructure and drive Helm/Kubernetes modules        |
| Terragrunt                      | Orchestrate multi-unit OpenTofu stacks                            |
| Helm                            | Used internally by OpenTofu's Helm provider; `helm` CLI optional  |
| SOPS + age                      | Decrypt secrets in SOPS-encrypted `inputs.tfvars.yaml`            |
| `uv`                            | Run the Ansible playbooks of the infra.k3s / infra.easytier collections controller-side |
| `ssh-keyscan`, `flock`          | Trust-on-first-use host keys of every node (`openssh-client`, `util-linux`) |
| [tunstrap](https://github.com/AlexMKX/tunstrap/tree/v0.0.3) (via `uvx`) | Materialize the hub kubeconfig over an SSH tunnel |

`kubectl` is useful for ad-hoc cluster inspection but is not required by the
Terraform workflow.

## Cloud credentials

You need credentials for the cloud providers that host your compute. The
mini-site example provisions the hub on Proxmox VE (`bpg/proxmox`); its edges
run on Google Cloud (`gcp_compute_host`) or Yandex Cloud (`yc_compute_host`),
chosen per edge by `edges[*].cloud`. Credentials are consumed by the
respective Terraform providers.

## SSH key delivery

The stand SSH public key (`infra/` `ssh_public_key_file`) is seeded on every
VM by the compute modules and by the infra.k3s host step; the private key is
passed by path only (`ssh_private_key_file`) and never read by Terraform. The
key is used by `tunstrap` to open the SSH tunnel and fetch the kubeconfig.

## tunstrap and kubeconfigs

The hub generates `/etc/rancher/k3s/k3s.yaml` when k3s is installed. Before
applying the `garuda/` unit you must run `tunstrap` to:

1. Open an SSH port-forward tunnel to the hub's k3s API server.
2. Fetch and patch the kubeconfig (rewriting `server:` to the local forwarded port).
3. Write the patched kubeconfig to a local path.

The site is one cluster (the hub, with the edges as agents), so this is the
only kubeconfig there is. The `garuda/` unit reads the path from a tunnel state
JSON file via `var.tunnel_path` and configures the `helm` and `kubernetes`
Terraform providers accordingly.

```bash
# Supply an InputSchema JSON config with daemon.materialize enabled.
uvx --from git+https://github.com/AlexMKX/tunstrap.git@v0.0.3 tunstrap start < tunnel-config.json > tunnel-state.json
```

See [first deploy](first-deploy.md#step-3-start-tunstrap-and-copy-the-outputs)
for the input and output details. Leave `var.tunnel_path` empty during `tofu init` and `tofu test` runs that do not
require a live cluster; the provider blocks evaluate inertly in that mode.

## Container images

Garuda workload images are pre-built and published to `ghcr.io/garuda-tunnel/garuda-*`
by the `.publish/public-workflows/publish-images.yml` GitHub Actions workflow on
every push to the default branch. Image references are defaulted in each module's
`variables.tf` and can be overridden at the call site.

Published images:

| Image                          | Published as                          |
|--------------------------------|---------------------------------------|
| `garuda-wireguard`             | `ghcr.io/garuda-tunnel/garuda-wireguard`    |
| `garuda-ipt-server`            | `ghcr.io/garuda-tunnel/garuda-ipt-server`   |
| `garuda-powerdns`              | `ghcr.io/garuda-tunnel/garuda-powerdns`     |
| `garuda-frr-sidecar`           | `ghcr.io/garuda-tunnel/garuda-frr-sidecar`  |
| `garuda-firezone`              | `ghcr.io/garuda-tunnel/garuda-firezone`     |
| `garuda-conntrack-log`         | `ghcr.io/garuda-tunnel/garuda-conntrack-log`|
| `garuda-border-router`         | `ghcr.io/garuda-tunnel/garuda-border-router`|

## Further reading

- [Reference topology](reference-topology.md) — in-repo mini-site walkthrough.
- [connection_data contract](../reference/connection-data.md)
