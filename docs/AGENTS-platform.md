# Garuda platform — agent notes (AGENTS-platform.md)

Platform contracts and rules for agents working on garuda-tunnel. This document
is referenced by the repo root `AGENTS.md`.

> Status: sections for the injection engine (MAP/VAP at
> `admissionregistration.k8s.io/v1`), `net.garuda-tunnel/*` annotation model,
> profile-as-label / two-key annotation model, `garuda_guest` pure-data module,
> vanilla guest contract, bootstrap `time_sleep 10s`, Multus attach-race fix,
> frr-sidecar image contract, CEL guard invariants and anti-patterns are pending
> and tracked in the root `AGENTS.md` table of contents. The dependency-management
> contract below is authoritative.

## Dependency management & repin (Renovate)

Development happens on the Garuda GitLab instance (group `garuda`); the public
GitHub mirrors and GHCR stay where they are and are published by the GitLab
pipeline (`.gitlab-ci.yml`, ci-templates `publish-github`). Nothing in this
repository names the GitLab host: the host is a deployment-time selection
(`sources_prefix`/`oci_prefix`, below) and the Renovate host lives in the shared
preset.

### How it runs
- Renovate is self-hosted on the GitLab instance. This repository carries only
  `renovate.json` = `{"extends":["local>garuda/renovate"]}`: every rule comes
  from the shared preset in `garuda/renovate`; there is no per-repo packageRule.
- Public mirror repos are not Renovate-scoped: they are generated snapshots and
  the publish sync overwrites them.

### Component surfaces: `sources_prefix` and `oci_prefix`
Every garuda-owned dependency is selected through two plain strings, so the same
code runs against the public surface or a private registry without edits:
- `sources_prefix` — git host base URL, no trailing slash; sources are
  `git::${var.sources_prefix}/<component>.git//<sub>?ref=vX.Y.Z`.
- `oci_prefix` — registry namespace, no scheme or trailing slash; charts are
  `oci://<oci_prefix>/charts/<name>` and images `<oci_prefix>/garuda-<name>`.
- **Roots** (`examples/mini-site/{garuda,infra}`, `examples/local-stand/{garuda,infra}`)
  default to the public surface (`https://github.com/garuda-tunnel`,
  `ghcr.io/garuda-tunnel`). `terragrunt.hcl` of each mini-site root reads
  `SOURCES_PREFIX`/`OCI_PREFIX`; the local stand (bare tofu) exports them as
  `TF_VAR_*` from the same variables.
- **Reusable modules** (`modules/garuda_k8s`, the component `kube` modules) have
  NO default for `oci_prefix`: a caller that forgets it fails validation
  (`The argument "oci_prefix" is required`) instead of silently selecting a
  registry. A module that itself has git sources takes a required
  `sources_prefix` and passes it down.
- Interpolated sources are evaluated by OpenTofu at init (early evaluation needs
  OpenTofu >= 1.8; the roots keep their stronger >= 1.10 floor). Use the same
  value for init, validate, plan, test and apply, and re-run `tofu init` after
  switching: a checkout made against another host is refused, never reused.
  Private surfaces need a git credential for the host (GitLab auth) before init.
- Third-party providers/charts are not selectable: their sources, charts and
  images stay literal. Every garuda-owned module goes through `sources_prefix`.

### What gets repinned automatically
1. **Terraform module refs** — the annotation sits immediately above the source:
    ```hcl
    # renovate: datasource=gitlab-tags depName=garuda/<component>
    source = "git::${var.sources_prefix}/<component>.git//<sub>?ref=vX.Y.Z"
    ```
    The hostless `depName` is resolved by the preset against the GitLab host;
    the native terraform manager skips interpolated sources (unresolvable).
2. **OCI Helm chart pins** — `chart_version = "X.Y.Z"`, consumed as
    `oci://<oci_prefix>/charts/<name>`:
    ```hcl
    # renovate: datasource=docker depName=charts/<name>
    chart_version = "X.Y.Z"
    ```
3. **Container image pins** — e.g. `frr_sidecar_image: "ghcr.io/garuda-tunnel/garuda-frr-sidecar:X.Y.Z"`
    in a `values.yaml`, via `# renovate: datasource=docker depName=garuda-<name>`.
   The umbrella module re-reads that single pin from `charts/garuda/values.yaml`
   and replaces only the public namespace with `oci_prefix`, so the tag (or
   digest) is never duplicated in Terraform.

### What is NOT tracked (by design)
- The **garuda umbrella chart** is the deployment entry point and is consumed
  from the local shallow clone (`chart = "${path.module}/charts/garuda"`, no
  `version`/`repository`) — NOT from OCI, and never published. Its `version` in
  `Chart.yaml` carries the `# x-release-version` marker: the release job sets it
  to the repository's semantic version (the former independent chart release
  stream is retired); `appVersion` is unrelated and unmarked.
- `garuda_chart_version` is NOT a dependency pin — it is only an input to the
  `net.garuda-tunnel/profile-rev` rollout-trigger hash. Do not add a `# renovate:`
  annotation to it (there is no `charts/garuda` OCI package). It is derived from
  the umbrella `Chart.yaml`, so it cannot go stale.

### Releases
- `.gitlab-ci.yml` includes ci-templates `templates/release.yml` (semantic-release
  on conventional commits; `fix` patch, `feat` minor, `!`/`BREAKING CHANGE` major)
  and `templates/publish-github.yml` (mirrors the released tag to the public repo
  using `.publish/manifest.yaml`). No release-please, no committed CHANGELOG.
- The repin cascade: a component release → Renovate bumps its `?ref=` and
  `chart_version` together here (prefix-aware versions must exist on **both**
  surfaces first) → merge → this repository's own release.

### Third-party `helm_release`
- A third-party chart installed from an upstream HTTP Helm repository needs no
  annotation: Renovate's built-in `terraform` manager lists a `helm_release`
  whose `repository` (the classic `https://.../` URL), `chart` and `version`
  are literals, on its own (e.g. `kube-ovn` in `modules/garuda_k8s/main.tf`).
  Do NOT add a `# renovate:` line to it: the preset's regex manager would then
  match the pin too, with a datasource it cannot resolve. It also extracts a
  literal `oci://` repository, but not an interpolated one: garuda-owned
  charts behind `oci_prefix` use the annotation forms above.

### Adding a new pin to Renovate tracking
Use the annotation forms above; the preset's exact-name list for garuda-owned
OCI artifacts (`charts/<name>`, `garuda-<name>`) must contain the new name.
Terraform `?ref=` pins of third-party registry modules need no annotation.
