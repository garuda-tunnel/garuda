# Proxmox hub and client VMs (Ubuntu cloud image, native cloud-init only:
# no snippets, no custom user-data — there is no SSH to the node).
#
# The cloud image ships no qemu-guest-agent; it is installed on the hub by
# k3s-bootstrap (extra_packages). agent.timeout = "10s" keeps create prompt:
# VM create returns promptly instead of waiting ~15 min for an agent that
# exists only after bootstrap.

locals {
  stand_public_key = trimspace(file(pathexpand(var.ssh_public_key_file)))
}

resource "proxmox_virtual_environment_vm" "hub" {
  name        = "${var.env_slug}-hub"
  node_name   = var.proxmox.node_name
  description = "garuda mini-site hub (k3s, Firezone, ipt-server)"

  pool_id         = var.proxmox.pool_id
  stop_on_destroy = true
  protection      = var.proxmox.hub.protection

  agent {
    enabled = true
    timeout = "10s"
  }

  cpu {
    cores = var.proxmox.hub.cores
    type  = var.proxmox.hub.cpu_type
  }

  memory {
    dedicated = var.proxmox.hub.memory_mb
  }

  disk {
    datastore_id = var.proxmox.datastore_id
    import_from  = var.proxmox.image_file_id
    interface    = "scsi0"
    size         = var.proxmox.hub.disk_gb
  }

  # The k3s data directory (hence the CNPG database) on its own disk, mounted
  # by infra.k3s.data_disk through the serial's by-id path. Included in the
  # Proxmox backup. Grow-only: a smaller data_disk_gb fails at the provider.
  dynamic "disk" {
    for_each = var.proxmox.hub.data_disk_gb == null ? [] : [1]
    content {
      datastore_id = var.proxmox.datastore_id
      interface    = "virtio1"
      serial       = "garuda-data"
      backup       = true
      size         = var.proxmox.hub.data_disk_gb
    }
  }

  network_device {
    bridge = var.proxmox.bridge
  }

  initialization {
    datastore_id = var.proxmox.datastore_id

    dns {
      servers = var.proxmox.dns_servers
    }

    ip_config {
      ipv4 {
        # /24 with gateway .1 — the stand network contract; confirmed at the
        # first apply by pinging the gateway from the hub.
        address = "${var.proxmox.hub.address}/24"
        gateway = var.proxmox.gateway
      }
    }

    user_account {
      username = "ubuntu"
      keys     = [local.stand_public_key]
    }
  }

  operating_system {
    type = "l26"
  }
}

# Egress-only idle test client: no firewall rules, no NAT — sshd with key-only
# login is its only listener. Not bootstrapped with k3s. Optional
# (proxmox.client): a production site has no test client.
resource "proxmox_virtual_environment_vm" "client" {
  count = var.proxmox.client == null ? 0 : 1

  name        = "${var.env_slug}-client"
  node_name   = var.proxmox.node_name
  description = "garuda mini-site smoke client"

  pool_id         = var.proxmox.pool_id
  stop_on_destroy = true

  agent {
    enabled = true
    timeout = "10s"
  }

  cpu {
    cores = var.proxmox.client.cores
    type  = var.proxmox.client.cpu_type
  }

  memory {
    dedicated = var.proxmox.client.memory_mb
  }

  disk {
    datastore_id = var.proxmox.datastore_id
    import_from  = var.proxmox.image_file_id
    interface    = "scsi0"
    size         = var.proxmox.client.disk_gb
  }

  network_device {
    bridge = var.proxmox.bridge
  }

  initialization {
    datastore_id = var.proxmox.datastore_id

    dns {
      servers = var.proxmox.dns_servers
    }

    ip_config {
      ipv4 {
        address = "${var.proxmox.client.address}/24"
        gateway = var.proxmox.gateway
      }
    }

    user_account {
      username = "ubuntu"
      keys     = [local.stand_public_key]
    }
  }

  operating_system {
    type = "l26"
  }
}

# The client became optional (count): a site that keeps its client keeps the
# same VM — OpenTofu adopts the instance at its former address instead of
# planning a destroy and a create.
moved {
  from = proxmox_virtual_environment_vm.client
  to   = proxmox_virtual_environment_vm.client[0]
}
