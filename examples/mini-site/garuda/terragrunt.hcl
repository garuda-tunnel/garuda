# Entry point for this root: the root's own defaults are the public surface
# (https://github.com/garuda-tunnel, ghcr.io/garuda-tunnel). A private GitLab
# is selected with the same two environment variables for init, plan and apply;
# re-run `terragrunt init` after switching (the sources are evaluated at init).
terraform {
  source = "${get_repo_root()}/examples/mini-site/garuda"
}

inputs = {
  sources_prefix = get_env("SOURCES_PREFIX", "https://github.com/garuda-tunnel")
  oci_prefix     = get_env("OCI_PREFIX", "ghcr.io/garuda-tunnel")
}
