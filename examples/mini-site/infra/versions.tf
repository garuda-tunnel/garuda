terraform {
  # The compute-host module requires removed.lifecycle support (OpenTofu 1.10).
  required_version = ">= 1.10.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.126"
    }
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0"
    }
    # Same source and constraint as modules/yc_compute_host (the only yandex
    # consumer): the provider is published on registry.terraform.io only.
    yandex = {
      source  = "registry.terraform.io/yandex-cloud/yandex"
      version = ">= 0.130.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = ">= 4.40.0, < 5.0.0"
    }
    routeros = {
      source  = "terraform-routeros/routeros"
      version = ">= 1.86.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = ">= 4.0.0"
    }
    local = {
      source  = "hashicorp/local"
      version = ">= 2.5.3"
    }
    wireguard = {
      source  = "OJFord/wireguard"
      version = ">= 0.4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6.0"
    }
  }
}
