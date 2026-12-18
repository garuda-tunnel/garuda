# Tests for examples/mini-site/infra/ unit (GCP or Yandex Cloud edges, Proxmox
# hub and client). Validates GCP address migration destinations, the YC edge
# wiring, hub/client VMs, the host step of the one-cluster path (k3s-bootstrap
# wiring), key-path-only connection bundles and Cloudflare DNS record scope.
# The mesh and the k3s cluster composition are tested in
# tests/mesh.tftest.hcl; the GCP-only plan against the real yandex provider
# in tests/provider.tftest.hcl.
# Uses mock providers and plan-only runs — no real cloud credentials or
# host changes. The ansible-role chain has no outputs to override.

mock_provider "proxmox" {}
mock_provider "google" {}
mock_provider "yandex" {}
mock_provider "cloudflare" {}
mock_provider "routeros" {}
mock_provider "tls" {}
mock_provider "local" {}

# Validates: The example's migrated address destinations retain the old names.
# Code: gcp.tf::google_compute_address.edge (target of the README `tofu state mv`).
# Assertion: Each example edge plans the same name, project, and region as before.
# Method: Plan with mock providers; this does not seed or verify legacy state moves.
run "edge_address_migration_destinations" {
  command = plan

  assert {
    condition = alltrue([
      for key, edge in var.edges :
      google_compute_address.edge[key].name == "${module.gcp_edges[key].hostname}-ext" &&
      google_compute_address.edge[key].region == edge.region &&
      google_compute_address.edge[key].project == var.gcp.project_id &&
      google_compute_address.edge[key].address_type == "EXTERNAL"
    ])
    error_message = "The caller-owned address must preserve the former module-owned address configuration."
  }
}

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
    hub_mesh_address    = "10.200.0.10"
    subnet              = "10.200.0.0/24"
    network_secret_file = "/tmp/mini-site-tests-mesh/secret"
  }

  gcp = {
    project_id = "my-gcp-project"
  }
  gcp_credentials_json = "{}"

  # Fake ids only: the yandex provider is mocked and never dials.
  yc                          = { folder_id = "b1gfixturefolder" }
  yc_service_account_key_json = "{}"
  yc_image_family             = "ubuntu-2604-lts-oslogin"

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

# Validates: an edge with cloud = "yc" is built on Yandex Cloud — a caller-owned
#   zonal external address (prevent_destroy, as the GCP one) and the
#   yc_compute_host module with the stand key and operator keys — and never on
#   GCP; GCP edges beside it are untouched.
# Code: yc.tf::yandex_vpc_address.edge, module.yc_edges; gcp.tf::module.gcp_edges (cloud filter).
# Assertion: yandex_vpc_address.edge and module.yc_edges hold exactly ["ya"];
#   module.gcp_edges and google_compute_address.edge exactly ["pt"]; the YC
#   address is zonal in the edge's zone and deletion-protected; the YC VM
#   takes the edge's yc block, the mini-site SSH user and the stand +
#   operator keys.
# Method: Plan with edges = { pt (gcp), ya (yc) } and mock providers.
run "yc_edge_planned" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  assert {
    condition     = toset(keys(yandex_vpc_address.edge)) == toset(["ya"]) && toset(keys(module.yc_edges)) == toset(["ya"])
    error_message = "the yc edge alone must get a YC address and a yc_compute_host instance"
  }

  assert {
    condition     = toset(keys(google_compute_address.edge)) == toset(["pt"]) && toset(keys(module.gcp_edges)) == toset(["pt"])
    error_message = "a yc edge must never be planned on GCP (the gcp resources filter on cloud == \"gcp\")"
  }

  assert {
    condition     = toset(keys(output.connection_data_edges)) == toset(["pt", "ya"])
    error_message = "connection_data_edges must carry the GCP and the YC edge alike"
  }

  assert {
    condition     = yandex_vpc_address.edge["ya"].external_ipv4_address[0].zone_id == "ru-central1-d" && yandex_vpc_address.edge["ya"].deletion_protection == true
    error_message = "the YC address must be zonal in the edge's zone and protected from deletion on the YC side (prevent_destroy guards tofu destroy only)"
  }

  assert {
    condition = alltrue([
      module.yc_edges["ya"].zone == "ru-central1-d",
      module.yc_edges["ya"].subnet_id == "b1gfixturesubnet",
      module.yc_edges["ya"].ssh_user == "ubuntu",
      module.yc_edges["ya"].platform_id == "standard-v3",
    ])
    error_message = "the YC VM must take the edge's yc block (zone, subnet) and the mini-site SSH user"
  }

  # can(regex(...)) keeps the sensitive metadata out of the failure output.
  assert {
    condition     = can(regex("^${var.operator_ssh_keys[0]}\\nubuntu:${trimspace(file("tests/ssh_public_key.pub"))}$", module.yc_edges["ya"].test_ssh_keys_metadata))
    error_message = "the YC VM must seed the operator keys and the stand key for ubuntu, like the GCP edges"
  }
}

# Validates: a cloud edge accepts from the internet only what it serves there:
#   SSH (operator and the controller's bootstrap/mesh/k3s steps), the EasyTier
#   mesh listener on host_mesh.port over both protocols the collection listens
#   on (TCP and UDP) and ICMP (PMTU discovery) — no HTTP/HTTPS (ServiceLB is
#   hub-only), no UDP range, no other port.
# Code: gcp.tf::module.gcp_edges, yc.tf::module.yc_edges (default_ingress=false,
#   ingress_ports from host_mesh.port); mesh.tf::local.mesh.port.
# Assertion: on both clouds the planned rules are exactly
#   tcp/22, tcp/<port>, udp/<port> and icmp, all from 0.0.0.0/0, with <port>
#   taken from host_mesh.port (not a constant).
# Method: Plan with a GCP edge, a YC edge and a non-default host_mesh.port;
#   read the firewall allow blocks and the SG ingress rules.
run "edge_ingress_is_ssh_mesh_and_icmp_only" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address    = "10.200.0.10"
      subnet              = "10.200.0.0/24"
      port                = 12010
      network_secret_file = "/tmp/mini-site-tests-mesh/secret"
    }
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  # { "tcp/22", "tcp/<port>", "udp/<port>", "icmp" } as protocol/port-set pairs.
  assert {
    condition = alltrue([
      for k in ["pt"] : toset([
        for a in module.gcp_edges[k].test_ingress_rules :
        a.protocol == "icmp" ? "icmp" : "${a.protocol}/${join(",", a.ports)}"
      ]) == toset(["tcp/22", "tcp/${var.host_mesh.port}", "udp/${var.host_mesh.port}", "icmp"])
    ])
    error_message = "the GCP edge firewall must allow exactly SSH, the mesh port over TCP and UDP, and ICMP"
  }

  assert {
    condition = alltrue([
      for k in ["pt"] : alltrue([
        for a in module.gcp_edges[k].test_ingress_rules : toset(a.source_ranges) == toset(["0.0.0.0/0"])
      ])
    ])
    error_message = "the GCP edge firewall rules must keep the internet as source"
  }

  assert {
    condition = alltrue([
      for k in ["ya"] : alltrue([
        for r in module.yc_edges[k].test_ingress_rules : toset(r.v4_cidr_blocks) == toset(["0.0.0.0/0"])
      ])
    ])
    error_message = "the YC edge security group rules must keep the internet as source"
  }

  assert {
    condition = alltrue([
      for k in ["ya"] : toset([
        for r in module.yc_edges[k].test_ingress_rules : "${lower(r.protocol)}/${r.port == null ? "any" : r.port}"
      ]) == toset(["tcp/22", "tcp/${var.host_mesh.port}", "udp/${var.host_mesh.port}", "icmp/any"])
    ])
    error_message = "the YC edge security group must allow exactly SSH, the mesh port over TCP and UDP, and ICMP (port-less: YC's only form for ICMP)"
  }
}
# Validates: the per-cloud required fields are enforced at plan time — a GCP
#   edge without machine_type/region/zone, a yc edge without its yc object, a
#   yc edge without var.yc and a yc edge without the YC service-account key
#   all fail naming the variable.
# Code: variables.tf::var.edges, var.yc, var.yc_service_account_key_json validation.
# Assertion: plan fails on var.edges for the first two, on var.yc for the third
#   and on var.yc_service_account_key_json for the fourth.
# Method: Four plans with expect_failures.
run "gcp_edge_requires_machine_type" {
  command = plan

  variables {
    edges = {
      pt = {
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "yc_edge_requires_yc_object" {
  command = plan

  variables {
    edges = {
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "yc_edge_requires_folder" {
  command = plan

  variables {
    yc = null
    edges = {
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  expect_failures = [
    var.yc,
  ]
}

run "yc_edge_requires_sa_key" {
  command = plan

  variables {
    yc_service_account_key_json = null
    edges = {
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  expect_failures = [
    var.yc_service_account_key_json,
  ]
}

run "edge_rejects_unknown_cloud" {
  command = plan

  variables {
    edges = {
      pt = {
        cloud        = "aws"
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "vms_in_pool" {
  command = plan

  assert {
    condition     = proxmox_virtual_environment_vm.hub.pool_id == var.proxmox.pool_id
    error_message = "hub VM must live in var.proxmox.pool_id"
  }

  assert {
    condition     = proxmox_virtual_environment_vm.client[0].pool_id == var.proxmox.pool_id
    error_message = "client VM must live in var.proxmox.pool_id"
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.agent[0].enabled == true
    error_message = "hub VM agent must be enabled"
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.agent[0].timeout == "10s"
    error_message = "hub VM agent timeout must be 10s so create does not wait for an agent that k3s-bootstrap installs only later"
  }

  assert {
    condition     = proxmox_virtual_environment_vm.client[0].agent[0].enabled == true && proxmox_virtual_environment_vm.client[0].agent[0].timeout == "10s"
    error_message = "client VM agent must be enabled with the 10s timeout"
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.stop_on_destroy == true && proxmox_virtual_environment_vm.client[0].stop_on_destroy == true
    error_message = "both VMs must set stop_on_destroy"
  }
}

# Verify that the default exposes the host instructions required by runtime images.
run "proxmox_vms_default_to_host_cpu" {
  command = plan

  assert {
    condition     = proxmox_virtual_environment_vm.hub.cpu[0].type == "host" && proxmox_virtual_environment_vm.client[0].cpu[0].type == "host"
    error_message = "both VMs must default to the host CPU model instead of qemu64"
  }
}

# Verify that callers can select distinct portable CPU models for the two VMs.
run "proxmox_vms_accept_cpu_type_overrides" {
  command = plan

  variables {
    proxmox = {
      endpoint      = "https://proxmox.example.net/"
      node_name     = "node1"
      pool_id       = "garuda-test"
      datastore_id  = "local-lvm"
      bridge        = "vmbr0"
      image_file_id = "local:import/ubuntu-example.qcow2"
      gateway       = "203.0.113.1"
      dns_servers   = ["192.0.2.53", "198.51.100.53"]
      hub = {
        address   = "203.0.113.184"
        cores     = 2
        cpu_type  = "x86-64-v3"
        memory_mb = 4096
        disk_gb   = 40
      }
      client = {
        address   = "203.0.113.185"
        cores     = 1
        cpu_type  = "x86-64-v2-AES"
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.cpu[0].type == "x86-64-v3" && proxmox_virtual_environment_vm.client[0].cpu[0].type == "x86-64-v2-AES"
    error_message = "each VM must use its own configured CPU model"
  }
}

run "edges_image_is_ubuntu_2604" {
  command = plan

  assert {
    condition     = var.gcp_image == "projects/ubuntu-os-cloud/global/images/family/ubuntu-2604-lts-amd64"
    error_message = "gcp_image default must be the Ubuntu 26.04 LTS family (k3s-bootstrap v0.3.2 preflight asserts 26.04)"
  }

  assert {
    condition     = alltrue([for k in ["pt", "de"] : module.gcp_edges[k].test_boot_image == var.gcp_image])
    error_message = "every edge boot disk must use var.gcp_image"
  }
}

run "edges_reject_reserved_slug_hub" {
  command = plan

  variables {
    edges = {
      hub = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "hub-edge"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "edges_reject_reserved_slug_client" {
  command = plan

  variables {
    edges = {
      client = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "europe-west3"
        zone         = "europe-west3-a"
        fqdn_prefix  = "client-edge"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

# Validates: the host step (k3s-bootstrap) reaches exactly the cluster nodes
#   and the test client, with each host's own generation token and the hub's
#   guest agent — the wiring the mesh and k3s steps build on.
# Code: k3s.tf::local.keyscan_targets, local.k3s_nodes, local.k3s_hosts.
# Assertion: three nodes (hub + one per edge), no client among them; four
#   keyscan targets including the client; hub host/generation from the Proxmox
#   VM, edge hosts/generations from the GCP instances; qemu-guest-agent on the
#   hub alone.
# Method: Plan with mock providers. Asserts the wiring map (output.test_k3s_bootstrap_nodes), not module inputs: OpenTofu tests cannot reference module call arguments.
run "bootstrap_host_step_wiring" {
  command = plan

  assert {
    condition     = length(keys(output.test_k3s_bootstrap_nodes)) == 3
    error_message = "exactly three cluster nodes: hub + one per edge"
  }

  assert {
    condition     = !contains(keys(output.test_k3s_bootstrap_nodes), "client")
    error_message = "the test client must not be bootstrapped with k3s"
  }

  assert {
    condition     = length(terraform_data.known_hosts) == 4
    error_message = "known_hosts keyscan must cover hub, client and both edges"
  }

  assert {
    condition     = contains(keys(terraform_data.known_hosts), "client")
    error_message = "the client must be keyscanned too (trust-on-first-use for operator SSH)"
  }

  assert {
    condition     = output.test_k3s_bootstrap_nodes.hub.host == var.proxmox.hub.address
    error_message = "hub bootstrap host must be the Proxmox hub address"
  }

  assert {
    condition     = output.test_k3s_bootstrap_nodes.hub.host_generation == proxmox_virtual_environment_vm.hub.id
    error_message = "hub host_generation must be the hub VM id (recreate re-bootstraps the hub)"
  }

  assert {
    condition     = length(output.test_k3s_bootstrap_nodes.hub.extra_packages) == 1 && output.test_k3s_bootstrap_nodes.hub.extra_packages[0] == "qemu-guest-agent"
    error_message = "the Proxmox hub must install qemu-guest-agent (no custom cloud-init on Proxmox)"
  }

  assert {
    condition     = alltrue([for k in ["pt", "de"] : output.test_k3s_bootstrap_nodes[k].host == module.gcp_edges[k].public_ipv4])
    error_message = "edge bootstrap hosts must be the edge public IPv4s"
  }

  assert {
    condition     = alltrue([for k in ["pt", "de"] : output.test_k3s_bootstrap_nodes[k].host_generation == module.gcp_edges[k].instance_id])
    error_message = "edge host_generation must be its numeric GCP instance id"
  }

  assert {
    condition     = alltrue([for k in ["pt", "de"] : length(output.test_k3s_bootstrap_nodes[k].extra_packages) == 0])
    error_message = "GCP edges must not install qemu-guest-agent (guest agent ships with the image)"
  }
}

# Validates: the host step authorizes the operator keys for user garuda on
#   every bootstrapped node (the Proxmox hub included), not only through the
#   cloud metadata of the edges; the stand key stays first and the cloud
#   `username:` prefix is stripped.
# Code: k3s.tf::local.operator_authorized_keys, local.k3s_host_common.authorized_keys.
# Assertion: for hub, pt and de, authorized_keys == [stand key, bare operator
#   key] with no `operator:` prefix left.
# Method: Plan with the file-level operator_ssh_keys and mock providers, read
#   the testing-only output test_k3s_host_vars.
run "operator_keys_authorized_on_every_node" {
  command = plan

  assert {
    condition     = toset(keys(output.test_k3s_host_vars)) == toset(["hub", "pt", "de"])
    error_message = "the host step must run on the hub and both edges"
  }

  assert {
    condition = alltrue([for name, v in output.test_k3s_host_vars :
      length(v.authorized_keys) == 2 &&
      v.authorized_keys[0] == trimspace(file("tests/ssh_public_key.pub")) &&
      v.authorized_keys[1] == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample operator@example"
    ])
    error_message = "every node's host step must authorize [stand key, operator key without the username: prefix] for user garuda"
  }

  assert {
    condition     = alltrue([for name, v in output.test_k3s_host_vars : !anytrue([for k in v.authorized_keys : strcontains(k, "operator:")])])
    error_message = "the cloud metadata `username:` prefix must be stripped (the access role adds the key to the admin user)"
  }
}

# Validates: without operator_ssh_keys the host step still authorizes the
#   stand key alone — the defaults of an existing site plan no change.
# Code: k3s.tf::local.k3s_host_common.authorized_keys.
# Assertion: authorized_keys == [stand key] on every bootstrapped node.
# Method: Plan with operator_ssh_keys = [] and mock providers.
run "operator_keys_empty_defaults_to_stand_key_only" {
  command = plan

  variables {
    operator_ssh_keys = []
  }

  assert {
    condition     = alltrue([for name, v in output.test_k3s_host_vars : v.authorized_keys == [trimspace(file("tests/ssh_public_key.pub"))]])
    error_message = "empty operator_ssh_keys must leave only the stand key on every node"
  }
}

run "no_key_content" {
  command = plan

  assert {
    condition     = output.connection_data_hub.ssh_private_key == null
    error_message = "connection_data_hub must not carry key content"
  }

  assert {
    condition     = output.connection_data_hub.ssh_private_key_file == var.ssh_private_key_file
    error_message = "connection_data_hub must reference the stand private key by path"
  }

  assert {
    condition     = output.connection_data_hub.user == "garuda"
    error_message = "connection_data_hub user must be the k3s-bootstrap admin user"
  }

  assert {
    condition     = alltrue([for k, cd in output.connection_data_edges : cd.ssh_private_key == null && cd.ssh_private_key_file == var.ssh_private_key_file && cd.user == "garuda"])
    error_message = "every edge connection bundle must be key-path-only with user garuda"
  }

  assert {
    condition     = output.connection_data_client.ssh_private_key == null
    error_message = "connection_data_client must not carry key content"
  }

  assert {
    condition     = output.connection_data_client.ssh_private_key_file == var.ssh_private_key_file && output.connection_data_client.user == "ubuntu"
    error_message = "connection_data_client must be key-path-only with the un-bootstrapped ubuntu user"
  }
}

# Validates: a YC edge's connection bundle is key-path-only too — the module
#   gets the stand public key, generates no keypair, and the bundle carries the
#   k3s-bootstrap admin user like every edge.
# Code: yc.tf::module.yc_edges (ssh_public_key); outputs.tf::output.connection_data_edges.
# Assertion: connection_data_edges["ya"].ssh_private_key == null, user garuda,
#   the key by path; the host is the YC edge's public IPv4.
# Method: Plan with the mixed pt/ya edges and mock providers.
run "no_key_content_yc_edge" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  assert {
    condition     = output.connection_data_edges["ya"].ssh_private_key == null
    error_message = "a YC edge bundle must not carry key content (the stand key is caller-owned)"
  }

  assert {
    condition     = output.connection_data_edges["ya"].ssh_private_key_file == var.ssh_private_key_file && output.connection_data_edges["ya"].user == "garuda"
    error_message = "a YC edge bundle must be key-path-only with user garuda"
  }

  assert {
    condition     = output.connection_data_edges["ya"].host == module.yc_edges["ya"].public_ipv4
    error_message = "a YC edge bundle must point at the edge's public IPv4"
  }
}

run "dns_scope" {
  command = plan

  assert {
    condition     = cloudflare_record.hub.name == "${var.hub_fqdn_prefix}.${var.base_domain}"
    error_message = "hub record must be inside the stand base_domain"
  }

  assert {
    condition     = alltrue([for k, r in cloudflare_record.edges : r.name == "${var.edges[k].fqdn_prefix}.${var.base_domain}"])
    error_message = "every edge record must be inside the stand base_domain"
  }

  assert {
    condition     = alltrue([for k, r in cloudflare_record.edges : r.content == module.gcp_edges[k].public_ipv4]) && cloudflare_record.hub.content == var.proxmox.hub.address
    error_message = "records must point at the public addresses the nodes are reached on (the mesh underlay)"
  }
}

run "routeros_disabled_no_resources" {
  command = plan

  assert {
    condition     = length(routeros_interface_list.lan) == 0
    error_message = "routeros_interface_list must not exist when routeros_enabled is false"
  }

  assert {
    condition     = length(routeros_ip_dns.this) == 0
    error_message = "routeros_ip_dns must not exist when routeros_enabled is false"
  }

  assert {
    condition     = output.routeros == null
    error_message = "routeros output must be null when routeros_enabled is false"
  }
}

run "routeros_enabled_bootstrap_resources" {
  command = plan

  variables {
    routeros_enabled = true
    routeros = {
      hostname         = "routeros-example"
      management_host  = "203.0.113.1"
      user             = "admin"
      uplink_interface = "ether1"
    }
    routeros_password = "fixture"
  }

  assert {
    condition     = routeros_interface_list.lan[0].name == "LAN"
    error_message = "routeros_interface_list.lan name must be LAN when enabled"
  }

  assert {
    condition     = length(routeros_ip_dns.this[0].servers) == 2
    error_message = "routeros_ip_dns must have two DNS servers when enabled"
  }

  assert {
    condition     = output.routeros == var.routeros
    error_message = "routeros output must pass through var.routeros when enabled"
  }
}
