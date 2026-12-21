# Tests for the optional Proxmox test client of examples/mini-site/infra
# (proxmox.client, optional): a production site has no test client, so
# `client = null` must plan no client VM, no client keyscan and a null
# connection_data_client — while the hub and the edges keep their keyscan and
# the host step. With the client set everything is as before the input became
# optional: one client VM at the address proxmox.client, one keyscan entry
# "client", the bundle with the un-bootstrapped ubuntu user.
# Uses mock providers and plan-only runs (the keyscan local-exec never runs).

mock_provider "proxmox" {}
mock_provider "google" {
  override_resource {
    target = google_compute_address.edge["pt"]
    values = { address = "203.0.113.11" }
  }
}
mock_provider "yandex" {}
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

  # Fake ids only: the yandex provider is mocked and never dials.
  yc                          = { folder_id = "b1gfixturefolder" }
  yc_service_account_key_json = "{}"

  edges = {
    pt = {
      machine_type = "e2-small"
      boot_disk_gb = 20
      region       = "us-central1"
      zone         = "us-central1-a"
      fqdn_prefix  = "pt"
      mesh_address = "10.200.0.11"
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
}

# Validates: a site without the test client (proxmox.client = null) plans no
#   client VM, no client keyscan and a null connection_data_client; the hub
#   and the edges lose nothing — they keep their keyscan entries, their host
#   step and their connection bundles. A production site is exactly this
#   configuration.
# Code: variables.tf::var.proxmox.client (optional, default null); proxmox.tf::proxmox_virtual_environment_vm.client (count); k3s.tf::local.keyscan_targets; outputs.tf::output.connection_data_client.
# Assertion: no client VM instance; known_hosts keyed exactly hub + the edge
#   slugs; the host step still hub + edges; connection_data_client is null;
#   connection_data_hub and the edge bundles are unchanged.
# Method: Plan with client = null and mock providers.
run "no_client" {
  command = plan

  variables {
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
      client = null
    }
  }

  assert {
    condition     = length(proxmox_virtual_environment_vm.client) == 0
    error_message = "proxmox.client = null must plan no client VM"
  }

  assert {
    condition     = toset(keys(terraform_data.known_hosts)) == toset(["hub", "pt"])
    error_message = "without a client the keyscan must cover the hub and the edges only"
  }

  assert {
    condition     = toset(keys(output.test_k3s_bootstrap_nodes)) == toset(["hub", "pt"])
    error_message = "without a client the host step must still reach the hub and every edge"
  }

  assert {
    condition     = output.connection_data_client == null
    error_message = "connection_data_client must be null without a client VM"
  }

  assert {
    condition     = output.connection_data_hub.host == var.proxmox.hub.address && output.connection_data_edges.pt.host == module.gcp_edges.pt.public_ipv4
    error_message = "without a client the hub and edge connection bundles must be unchanged"
  }
}

# Validates: with the client set the plan is the one the unit had before
#   proxmox.client became optional — one client VM with its address, sizing
#   and pool, one keyscan entry "client" bound to that VM's id, the bundle
#   with the un-bootstrapped ubuntu user — so existing sites (test-config,
#   the fixtures) see no change in what is provisioned.
# Code: proxmox.tf::proxmox_virtual_environment_vm.client; k3s.tf::local.keyscan_targets (client entry); outputs.tf::output.connection_data_client.
# Assertion: one client VM at proxmox.client.address in var.proxmox.pool_id
#   with the client's cores/memory/disk; known_hosts has "client" bound to
#   the client VM id; connection_data_client.host/user/instance_token as
#   before.
# Method: Plan with the shared fixture (client set).
run "client_present_unchanged" {
  command = plan

  assert {
    condition     = length(proxmox_virtual_environment_vm.client) == 1
    error_message = "a set proxmox.client must plan exactly one client VM"
  }

  assert {
    condition = alltrue([
      for vm in proxmox_virtual_environment_vm.client : (
        vm.name == "${var.env_slug}-client" &&
        vm.pool_id == var.proxmox.pool_id &&
        vm.cpu[0].cores == var.proxmox.client.cores &&
        vm.memory[0].dedicated == var.proxmox.client.memory_mb &&
        vm.disk[0].size == var.proxmox.client.disk_gb &&
        vm.initialization[0].ip_config[0].ipv4[0].address == "${var.proxmox.client.address}/24"
      )
    ])
    error_message = "the client VM must keep its name, pool, sizing and static address"
  }

  assert {
    condition     = toset(keys(terraform_data.known_hosts)) == toset(["client", "hub", "pt"])
    error_message = "a set client must be keyscanned beside the hub and the edges"
  }

  assert {
    condition     = terraform_data.known_hosts["client"].triggers_replace == [var.proxmox.client.address, proxmox_virtual_environment_vm.client[0].id]
    error_message = "the client keyscan must be keyed by the client address and its VM id (a replaced client is re-scanned)"
  }

  assert {
    condition     = !contains(keys(output.test_k3s_bootstrap_nodes), "client")
    error_message = "the client must still not be bootstrapped with k3s"
  }

  assert {
    condition     = output.connection_data_client.host == var.proxmox.client.address && output.connection_data_client.user == "ubuntu" && output.connection_data_client.instance_token == proxmox_virtual_environment_vm.client[0].id
    error_message = "connection_data_client must carry the client address, the ubuntu user and the client VM id"
  }

  assert {
    condition     = output.connection_data_client.ssh_private_key == null && output.connection_data_client.ssh_private_key_file == var.ssh_private_key_file
    error_message = "connection_data_client must stay key-path-only"
  }
}

# Validates: with proxmox.client omitted entirely (the key left out of the
#   inputs) the plan is the no-client plan — the input is optional, not
#   required-and-nullable only, so a production inputs file needs no
#   `client: null` line.
# Code: variables.tf::var.proxmox.client (optional(object), default null); proxmox.tf; k3s.tf::local.keyscan_targets; outputs.tf.
# Assertion: same as no_client: no VM, keyscan hub + edges, null output.
# Method: Plan with the proxmox object lacking the client key. The omission
#   is observed through the plan (the configuration evaluates the omitted
#   attribute to null): an assertion reading var.proxmox.client itself gets
#   "Unsupported attribute" for an omitted optional attribute.
run "defaults_unchanged" {
  command = plan

  variables {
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
    }
  }

  assert {
    condition     = length(proxmox_virtual_environment_vm.client) == 0 && toset(keys(terraform_data.known_hosts)) == toset(["hub", "pt"]) && output.connection_data_client == null
    error_message = "an omitted proxmox.client must plan no client VM, no client keyscan and a null connection_data_client"
  }

  assert {
    condition     = toset(keys(output.test_k3s_bootstrap_nodes)) == toset(["hub", "pt"])
    error_message = "an omitted client must not change the host step"
  }
}

# Validates: a set client address is still checked as an IPv4 address (the
#   validation that used to dereference var.proxmox.client.address
#   unconditionally must skip the check when the client is null rather than
#   fail the no-client plan).
# Code: variables.tf::var.proxmox validation (addresses).
# Assertion: a non-address client address fails the plan on var.proxmox; the
#   no-client plans above pass it.
# Method: Plan with client.address = "not-an-ip" and expect_failures.
run "client_address_must_be_ipv4" {
  command = plan

  variables {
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
        address   = "not-an-ip"
        cores     = 1
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  expect_failures = [
    var.proxmox,
  ]
}
