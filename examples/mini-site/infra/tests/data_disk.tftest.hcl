# Tests for the optional hub data disk of examples/mini-site/infra
# (proxmox.hub.data_disk_gb, proxmox.hub.protection): a second, backed-up
# virtio disk on the hub VM formatted and mounted by infra.k3s.data_disk before
# k3s, so the CNPG database (local-path volumes under /var/lib/rancher/k3s)
# lives on a disk the Proxmox backup job captures. Validates the disk contract
# (interface, serial, backup flag, datastore), the data_disk step's host, device
# and ordering (after the host step, before k3s), that a new size lands on the
# same disk block (the update-not-replace action is verified out-of-tree),
# the protection flag, and that unset inputs leave the plan as before.
# Uses mock providers and plan-only runs. The proxmox mock returns one value
# per attribute; the disk's serial, backup flag and size are configured here,
# so they are read back from the plan directly.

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
      address      = "203.0.113.184"
      cores        = 2
      memory_mb    = 4096
      disk_gb      = 40
      data_disk_gb = 50
      protection   = true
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

# Validates: with data_disk_gb set the hub VM gets exactly one more disk:
#   virtio1 on the same datastore, serial "garuda-data" (the stable
#   /dev/disk/by-id name the data_disk step mounts), flagged for the Proxmox
#   backup, of the requested size. The boot disk is untouched.
# Code: proxmox.tf::proxmox_virtual_environment_vm.hub (disk blocks).
# Assertion: the hub plans two disks: scsi0 (imported, no serial, size
#   disk_gb) and virtio1 (size data_disk_gb, serial garuda-data, backup true,
#   datastore_id var.proxmox.datastore_id, no import_from).
# Method: Plan with data_disk_gb = 50 and the mocked provider; read the disk
#   blocks back from the plan.
run "hub_data_disk" {
  command = plan

  assert {
    condition     = length(proxmox_virtual_environment_vm.hub.disk) == 2
    error_message = "the hub must get a second disk beside the boot disk when data_disk_gb is set"
  }

  assert {
    condition = alltrue([
      for d in proxmox_virtual_environment_vm.hub.disk : d.interface != "scsi0" || (d.size == var.proxmox.hub.disk_gb && d.import_from == var.proxmox.image_file_id)
    ])
    error_message = "the boot disk scsi0 must be unchanged beside the data disk"
  }

  assert {
    condition = alltrue([
      for d in proxmox_virtual_environment_vm.hub.disk : d.interface != "virtio1" || (
        d.datastore_id == var.proxmox.datastore_id &&
        d.size == var.proxmox.hub.data_disk_gb &&
        d.serial == "garuda-data" &&
        d.backup == true &&
        d.import_from == null
      )
    ])
    error_message = "the data disk must be virtio1 on the hub datastore, size data_disk_gb, serial garuda-data, backup = true, not imported"
  }
}

# Validates: the data disk is prepared by infra.k3s.data_disk on the hub alone
#   — the device is the by-id path of the serial, the mount is the
#   collection default (/var/lib/rancher/k3s: k3s data and local-path, hence
#   the CNPG database) — with the hub's own SSH bundle and generation token.
# Code: k3s.tf::local.k3s_data_disk (for_each, hosts, vars of module.k3s_data_disk), module.k3s_data_disk; mesh.tf::module.wgmesh depends_on.
# Assertion: the data_disk step is keyed "hub" only, takes the hub's host
#   bundle and generation, device /dev/disk/by-id/virtio-garuda-data and no
#   fstype/mount overrides.
# Method: Plan with data_disk_gb = 50 and mock providers. The runner module
#   has no outputs, so its inputs are exposed by the testing-only output
#   test_k3s_data_disk. The ordering (after module.k3s_host, before the mesh
#   and k3s through module.wgmesh's depends_on) is not observable from a
#   test assertion: a module instance is an empty object here. It is pinned
#   by the plan compiling only as far as the references go; the chain itself
#   is documented in k3s.tf and infra/README.md.
run "data_disk_step_wiring" {
  command = plan

  assert {
    condition     = toset(keys(output.test_k3s_data_disk)) == toset(["hub"])
    error_message = "the data disk step must run on the hub alone (no edge and not the client has a data disk)"
  }

  assert {
    condition     = output.test_k3s_data_disk.hub.vars.data_disk_device == "/dev/disk/by-id/virtio-garuda-data"
    error_message = "the data disk step must mount the disk by its serial's by-id path (a virtio device name is not stable)"
  }

  assert {
    condition     = !contains(keys(output.test_k3s_data_disk.hub.vars), "data_disk_mount") && !contains(keys(output.test_k3s_data_disk.hub.vars), "data_disk_fstype")
    error_message = "the data disk must use the collection defaults: mounted at /var/lib/rancher/k3s (where k3s and local-path put the database), ext4"
  }

  assert {
    condition = alltrue([
      output.test_k3s_data_disk.hub.hosts.hub.address == var.proxmox.hub.address,
      output.test_k3s_data_disk.hub.hosts.hub.user == "garuda",
      output.test_k3s_data_disk.hub.hosts.hub.ssh_private_key_file == abspath(pathexpand(var.ssh_private_key_file)),
      output.test_k3s_data_disk.hub.generation == proxmox_virtual_environment_vm.hub.id,
      output.test_k3s_data_disk.hub.generation == output.test_k3s_bootstrap_nodes.hub.host_generation,
    ])
    error_message = "the data disk step must reach the hub like the host step: hub address, user garuda, stand key by path, rerun on a rebuilt hub"
  }
}

# Validates: a larger data_disk_gb yields a plan with the data disk at the
#   new size and nothing else moved — still exactly the hub's two disks, the
#   boot disk untouched, serial and backup flag intact, the data disk step
#   bound to the same hub VM. Proxmox cannot shrink a disk.
# Code: proxmox.tf::proxmox_virtual_environment_vm.hub (disk virtio1 size).
# Assertion: two disks; virtio1 at the new size with serial and backup flag;
#   scsi0 unchanged.
# Method: Plan with data_disk_gb = 80 against the 50 of the shared fixture.
#   What this cannot show: the plan action. OpenTofu test assertions cannot
#   read plan actions (resource_changes is Terraform-only) and an apply run
#   would execute the real keyscan provisioner, so the in-place resize
#   (update, not replace) is verified out-of-tree: `tofu plan` with real
#   state lists the hub VM under "update" with no replacement.
run "data_disk_size_follows_input" {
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
        address      = "203.0.113.184"
        cores        = 2
        memory_mb    = 4096
        disk_gb      = 40
        data_disk_gb = 80
        protection   = true
      }
      client = {
        address   = "203.0.113.185"
        cores     = 1
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  assert {
    condition     = length(proxmox_virtual_environment_vm.hub.disk) == 2
    error_message = "a larger data_disk_gb must keep exactly the hub's two disks (no second data disk)"
  }

  assert {
    condition = alltrue([
      for d in proxmox_virtual_environment_vm.hub.disk : d.interface != "virtio1" || (d.size == 80 && d.serial == "garuda-data" && d.backup == true)
    ])
    error_message = "the data disk must be planned at the new size with its serial and backup flag intact"
  }

  assert {
    condition = alltrue([
      for d in proxmox_virtual_environment_vm.hub.disk : d.interface != "scsi0" || (d.size == 40 && d.import_from == var.proxmox.image_file_id)
    ])
    error_message = "resizing the data disk must leave the boot disk unchanged"
  }
}

# Validates: proxmox.hub.protection sets the VM's protection flag (Proxmox
#   then refuses remove-VM and remove-disk on the hub, which holds the
#   database disk); a hub without it — and so without a data disk — keeps
#   the Proxmox default false.
# Code: proxmox.tf::proxmox_virtual_environment_vm.hub (protection); variables.tf::var.proxmox.hub.protection (default).
# Assertion: protection == true with the input, false without it.
# Method: Two plans: one with data disk + protection = true, one with
#   neither (a data disk without protection fails the plan, see below).
run "protection_flag" {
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
        address      = "203.0.113.184"
        cores        = 2
        memory_mb    = 4096
        disk_gb      = 40
        data_disk_gb = 50
        protection   = true
      }
      client = {
        address   = "203.0.113.185"
        cores     = 1
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.protection == true
    error_message = "proxmox.hub.protection must set the hub VM's protection flag"
  }
}

run "protection_default_false" {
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
        address   = "203.0.113.185"
        cores     = 1
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  assert {
    condition     = proxmox_virtual_environment_vm.hub.protection == false
    error_message = "without proxmox.hub.protection the hub VM must keep the Proxmox default: protection false"
  }
}

# Validates: with data_disk_gb and protection unset the unit plans as before
#   the inputs existed — one boot disk on the hub, no data disk step — so
#   existing sites (local-stand, test-config, the test fixtures) see no plan
#   change.
# Code: variables.tf::var.proxmox.hub (optional data_disk_gb, protection); proxmox.tf; k3s.tf::local.k3s_data_disk.
# Assertion: the hub plans exactly the scsi0 boot disk; no data_disk step instance.
# Method: Plan with both inputs unset.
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
      client = {
        address   = "203.0.113.185"
        cores     = 1
        memory_mb = 2048
        disk_gb   = 20
      }
    }
  }

  assert {
    condition     = length(proxmox_virtual_environment_vm.hub.disk) == 1 && proxmox_virtual_environment_vm.hub.disk[0].interface == "scsi0"
    error_message = "without data_disk_gb the hub must plan exactly its boot disk"
  }

  assert {
    condition     = length(keys(output.test_k3s_data_disk)) == 0
    error_message = "without data_disk_gb no data disk step must be planned"
  }
}

# Validates: data_disk_gb below 1 is refused at plan time: a zero or negative
#   size would fail at the provider with an opaque error instead of naming
#   the input.
# Code: variables.tf::var.proxmox validation (hub.data_disk_gb).
# Assertion: plan fails on var.proxmox.
# Method: Plan with data_disk_gb = 0 and expect_failures.
run "data_disk_gb_must_be_positive" {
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
        address      = "203.0.113.184"
        cores        = 2
        memory_mb    = 4096
        disk_gb      = 40
        data_disk_gb = 0
      }
      client = {
        address   = "203.0.113.185"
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

# Validates: a hub with a data disk must be protected. The data disk is a
#   disk block of the hub VM: a plan that replaces the VM (or a destroy, or
#   unsetting data_disk_gb) deletes the disk under the provider default
#   delete_unreferenced_disks_on_destroy = true, and the role would then
#   format the fresh empty disk — the production database would be gone with
#   nothing but the Proxmox backup left. With protection set, Proxmox refuses
#   the removal, so such a plan fails at apply instead of deleting data.
# Code: variables.tf::var.proxmox validation (hub.data_disk_gb implies hub.protection).
# Assertion: plan fails on var.proxmox when data_disk_gb is set and
#   protection is unset or false; it passes with both set.
# Method: Two plans with expect_failures (protection omitted, protection =
#   false); the shared fixture (both set) is the positive case.
run "data_disk_requires_protection" {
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
        address      = "203.0.113.184"
        cores        = 2
        memory_mb    = 4096
        disk_gb      = 40
        data_disk_gb = 50
      }
      client = {
        address   = "203.0.113.185"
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

run "data_disk_rejects_protection_false" {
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
        address      = "203.0.113.184"
        cores        = 2
        memory_mb    = 4096
        disk_gb      = 40
        data_disk_gb = 50
        protection   = false
      }
      client = {
        address   = "203.0.113.185"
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
