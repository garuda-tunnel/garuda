# Entry point for this root: the root's own default is the public surface
# (https://github.com/garuda-tunnel). A private GitLab is selected with the same
# environment variable as the garuda unit, for init, plan and apply; re-run
# `terragrunt init` after switching (the source is evaluated at init).
terraform {
  source = "${get_repo_root()}/examples/mini-site/infra"
}

inputs = {
  sources_prefix = get_env("SOURCES_PREFIX", "https://github.com/garuda-tunnel")
}
