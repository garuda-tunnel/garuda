# Deploy / Update / Destroy

## First-time deploy

1. Complete [prerequisites](../getting-started/prerequisites.md).
2. Prepare inputs (copy `inputs.tfvars.yaml.example`, fill in values).
3. Start `tunstrap` so kubeconfig paths are available for provider configuration.
4. Apply `infra/` first, then `garuda/`.

```bash
tofu -chdir=examples/mini-site/infra init
tofu -chdir=examples/mini-site/infra plan
tofu -chdir=examples/mini-site/infra apply

# Supply an InputSchema JSON config with daemon.materialize enabled.
uvx --from git+https://github.com/AlexMKX/tunstrap.git@v0.0.3 tunstrap start < tunnel-config.json > tunnel-state.json

# Set tunnel_path to the absolute path of tunnel-state.json in garuda inputs.
tofu -chdir=examples/mini-site/garuda init
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

## Update

### Terraform module change

Edit module inputs, Helm chart values, or image references, then apply:

```bash
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

Terraform detects changes and upgrades only affected Helm releases. Kubernetes
resources are patched in place; pods are rolled by Helm when relevant values change.

### Container image update

Update the image variable (e.g. `var.wireguard_image`) to point at a new tag and
apply. The `helm_release` detects the values change and triggers a rolling update
of the affected Deployment.

### RouterOS change

Edit the relevant `wireguard/routeros` module inputs and apply:

```bash
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

### RouterOS DHCP drift reconcile

RouterOS's DHCP client can occasionally rewrite `default-route-tables` in a way
that breaks the WireGuard endpoint bypass route. Re-apply the `garuda/` unit so
the RouterOS module refreshes the bypass resources:

```bash
tofu -chdir=examples/mini-site/garuda plan
tofu -chdir=examples/mini-site/garuda apply
```

## Destroy

### GCP edge addresses

The infra unit creates one `google_compute_address.edge[<key>]` per edge with
`prevent_destroy`, so it survives VM replacement but blocks destroying the unit
and removing an edge key. Pick one:

- Keep the IP of one edge: `tofu state rm 'google_compute_address.edge["<key>"]'`,
  then remove the edge key.
- Keep all IPs when destroying the unit: `tofu state rm 'google_compute_address.edge'`,
  then destroy. The addresses stay in GCP; import them to reuse them.
- Release an IP: deliberately remove `prevent_destroy`, then destroy it.

An address removed from state but still in the configuration is created again
under the same name by the next apply, which fails because the name exists.
Import it back instead.

### YC edge addresses

A Yandex Cloud edge (`edges[<key>].cloud = "yc"`) has one
`yandex_vpc_address.edge[<key>]` named `garuda-<env_slug>-<key>-ext`, protected
twice: `prevent_destroy` in tofu and `deletion_protection = true` on the YC side
(the console and the `yc` CLI refuse to delete it too). It survives instance
replacement; the module attaches it as one-to-one NAT.

- Keep the IP when destroying the unit or removing an edge key:
  `tofu state rm 'yandex_vpc_address.edge["<key>"]'` (all of them:
  `tofu state rm 'yandex_vpc_address.edge'`). The address stays in YC; import
  it to reuse it.
- Release an IP: remove it from state as above (an attached address cannot be
  deleted, so first destroy or detach the edge), then turn deletion protection
  off and delete it in YC — in the console, or with the CLI:

  ```bash
  yc vpc address update --deletion-protection=false garuda-<env_slug>-<key>-ext
  yc vpc address delete garuda-<env_slug>-<key>-ext
  ```

  Do not drop `deletion_protection = false` from `yc.tf` instead: the next
  apply would re-create the address under the same name, which fails because
  the name exists.

Destroy in reverse unit order:

```bash
tofu -chdir=examples/mini-site/garuda destroy
tofu -chdir=examples/mini-site/infra destroy
```

Helm releases are uninstalled first; Kubernetes resources are cleaned up by the
Helm provider. The `garuda_k8s` namespace bootstrap (Multus DaemonSet, NADs,
admission policies) is removed last: `garuda/` deploys it once, into the site's
one cluster.

## Post-apply health check

Once `tunstrap` is active and the apply succeeded, a second plan must be empty:

```bash
tofu -chdir=examples/mini-site/garuda plan -detailed-exitcode
```

Exit code 0 means no drift; 2 means the apply is not idempotent. The end-to-end
tests run only in the local stand:
[`examples/local-stand/e2e/README.md`](../../examples/local-stand/e2e/README.md).

## Further reading

- [Troubleshooting](troubleshooting.md)
- [First deploy guide](../getting-started/first-deploy.md)
