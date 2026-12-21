# Tests for examples/mini-site/infra that need a REAL provider binary: the
# yandex provider is configured here without a mock, so provider configure
# itself is under test (the other providers stay mocked). Everything that
# needs mocked yandex values lives in tests/infra.tftest.hcl and
# tests/mesh.tftest.hcl.
#
# No real credentials: a GCP-only plan never configures anything that dials.

mock_provider "proxmox" {}
mock_provider "google" {}
mock_provider "cloudflare" {}
mock_provider "routeros" {}
mock_provider "tls" {}
mock_provider "local" {}
mock_provider "random" {}
mock_provider "wireguard" {}

variables {
  env_slug = "mini-site"

  proxmox = {
    endpoint      = "https://pve.example.net:8006/"
    node_name     = "pve-node-example"
    pool_id       = "pool-example"
    datastore_id  = "storage-example"
    bridge        = "vmbr-example"
    image_file_id = "local:import/ubuntu-example.qcow2"
    gateway       = "203.0.113.1"
    dns_servers   = ["192.0.2.53", "198.51.100.53"]
    hub = {
      address   = "203.0.113.184"
      cores     = 2
      memory_mb = 4096
      disk_gb   = 40
    }
    client = {
      address   = "203.0.113.185"
      cores     = 1
      memory_mb = 2048
      disk_gb   = 20
    }
  }

  ssh_public_key_file  = "tests/ssh_public_key.pub"
  ssh_private_key_file = "tests/ssh_private_key"
  known_hosts_file     = "/tmp/mini-site-tests-known_hosts"

  k3s_version       = "v1.33.0+k3s1"
  cluster_cidrs     = ["10.42.0.0/16", "10.43.0.0/16"]
  api_trusted_cidrs = ["192.0.2.0/24", "198.51.100.0/24"]

  host_mesh = {
    hub_mesh_address = "10.200.0.10"
    subnet           = "10.200.0.0/24"
    key_dir          = "/tmp/mini-site-tests-mesh"
    underlay_mtu     = 1460
  }

  gcp = {
    project_id = "my-gcp-project"
  }
  gcp_credentials_json = "{}"

  # A GCP-only site: no YC inputs at all.
  yc                          = null
  yc_service_account_key_json = null

  edges = {
    pt = {
      machine_type = "e2-small"
      boot_disk_gb = 20
      region       = "us-central1"
      zone         = "us-central1-a"
      fqdn_prefix  = "pt"
      mesh_address = "10.200.0.11"
    }
    de = {
      machine_type = "e2-small"
      boot_disk_gb = 20
      region       = "europe-west3"
      zone         = "europe-west3-a"
      fqdn_prefix  = "de"
      mesh_address = "10.200.0.12"
    }
  }

  cloudflare = {
    zone_name = "example.net"
  }
  cloudflare_api_token = "fixture"

  hub_fqdn_prefix = "hub"
  base_domain     = "example.net"

  routeros_enabled  = false
  routeros          = null
  routeros_password = null

  operator_ssh_keys = ["operator:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample operator@example"]
}

# Validates: a site with only GCP edges plans with no YC inputs and no YC
#   credentials while the REAL yandex provider is configured — the
#   placeholder in providers.tf must satisfy provider configure without
#   dialing (a mock provider never runs configure, so this is the only place
#   the placeholder is exercised).
# Code: providers.tf::provider "yandex"; gcp.tf::module.gcp_edges, yc.tf::yandex_vpc_address.edge, module.yc_edges.
# Assertion: the plan succeeds (a provider configure error fails the run) and
#   plans no yandex_vpc_address and no module.yc_edges; the two GCP edges are
#   planned on google.
# Method: Plan with yc = null, yc_service_account_key_json = null and the
#   real yandex provider; assert the resource maps are empty.
run "gcp_only_has_no_yc" {
  command = plan

  assert {
    condition     = length(yandex_vpc_address.edge) == 0 && length(module.yc_edges) == 0
    error_message = "a GCP-only site must plan no yandex_* resources (no YC credentials needed)"
  }

  assert {
    condition     = length(google_compute_address.edge) == 2 && length(module.gcp_edges) == 2
    error_message = "both edges must stay GCP edges"
  }

  assert {
    condition     = toset(keys(output.connection_data_edges)) == toset(["de", "pt"])
    error_message = "connection_data_edges must carry exactly the two GCP edges"
  }
}
