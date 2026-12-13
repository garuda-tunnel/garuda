# Negative fixture: a root module that calls garuda_k8s WITHOUT oci_prefix. There
# is no default, so validating this configuration must fail with
# "The argument \"oci_prefix\" is required" instead of selecting a public
# registry. It is a separate root module because the mocking test file cannot
# assert a missing module argument (it is not a checkable object).
terraform {
  required_version = ">= 1.10.0"

  required_providers {
    helm       = { source = "hashicorp/helm", version = ">= 2.13" }
    kubernetes = { source = "hashicorp/kubernetes", version = ">= 2.30" }
    null       = { source = "hashicorp/null", version = ">= 3.0" }
    time       = { source = "hashicorp/time", version = ">= 0.9" }
  }
}

module "garuda_k8s" {
  source = "../.."

  namespace       = "garuda"
  backbone_subnet = "10.42.0.0/24"
  border_subnet   = "10.43.0.0/24"
}
