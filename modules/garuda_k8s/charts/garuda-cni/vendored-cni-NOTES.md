# Vendored CNI installation manifests

| Component    | Upstream tag/build | Source URL |
|--------------|--------------------|------------|
| multus-cni   | v4.2.4             | https://github.com/k8snetworkplumbingwg/multus-cni |
| rke2-multus  | v4.2.413           | https://rke2-charts.rancher.io |

Re-vendoring procedure: download new upstream YAML, replace the file in this
directory (`templates/multus-daemonset.yaml`),
re-wrap each document in `{{- if .Values.installCni }}` … `{{- end }}`,
bump the tag table above, and re-apply everything the upstream file hardcodes
but this chart templates (each is a Helm expression in the current file; diff
against the old copy, not against upstream):
- `{{ .Values.versions.multus_image }}` for both images;
- `{{ .Values.cniPaths.confHostDir }}` (volume `cni` hostPath) and
  `{{ .Values.cniPaths.shimHostDir }}` (volume `cnibin` hostPath and the
  `install-multus-binary -d` target);
- `{{ if .Values.namespaceIsolation }}, "namespaceIsolation": true{{ end }}`
  in `daemon-config.json`, with `binDir` kept at the k3s path;
- the daemon's `CNI_PATH={{ .Values.cniPaths.shimHostDir }}` when `shimHostDir`
  differs from the k3s `binDir`: thick Multus ignores the shim request's
  `CNI_PATH`. This value must equal the `cnibin` container mount path
  (`/opt/cni/bin` in Kube-OVN mode);
- the `persist-multus-conf` init container writing `.Values.persistentConf`
  (apostrophes doubled, see the template).
Then preserve the k3s-native CNI paths documented in
`https://docs.k3s.io/networking/multus-ipams` and the `kube-multus` resources
(memory limit 256Mi, no CPU limit; upstream's 100m/50Mi starves the daemon after
a reboot, issue #179), re-check the `persist-multus-conf` init container's
`00-multus-persistent.conf` content against the freshly generated
`00-multus.conf` (they must stay equal), run `helm lint`, regenerate
the golden files in `modules/garuda_k8s/tests/golden/`.

This chart is installed BEFORE the main `garuda` chart by
`modules/garuda_k8s/main.tf::helm_release.garuda_cni` with `wait = true`.
The wait blocks Terraform until the Multus DaemonSet becomes Ready, which is
when the `NetworkAttachmentDefinition` CRD (registered at runtime by
the Multus thick-plugin init container) is observable on the API server.
The main `garuda` chart's NAD resources then apply without race.

IPAM for the `backbone`/`border` NADs is the built-in `host-local` plugin
(no DaemonSet, no CRD); see `modules/garuda_k8s/charts/garuda/templates/`.
