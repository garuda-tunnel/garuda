data "yandex_compute_image" "os" {
  family    = var.image_family
  folder_id = var.image_folder_id
}

# Used to resolve network_id for the module-managed security group and the
# network_id output. The data source uses the default provider folder. If the
# subnet is in a different folder, pass var.network_id directly to avoid this
# lookup (see variables.tf).
data "yandex_vpc_subnet" "primary" {
  subnet_id = var.subnet_id
}

# SSH key for the module-managed deploy user. Generated ONLY when the caller
# does not supply ssh_public_key; the external path never creates key material.
# The effective public key goes into metadata["ssh-keys"] together with
# var.ssh_keys; a generated private key is exposed via
# outputs.connection_data.ssh_private_key (null with an external key). No
# filesystem dump — callers must consume the key through the output.
resource "tls_private_key" "admin" {
  count = var.ssh_public_key == null ? 1 : 0

  algorithm = "ED25519"
}

# The resource moved from un-counted to count = 1 when ssh_public_key was
# added; keep existing state (generated keys) without regeneration.
moved {
  from = tls_private_key.admin
  to   = tls_private_key.admin[0]
}

# Module-managed Security Group
resource "yandex_vpc_security_group" "this" {
  count       = local.sg_enabled ? 1 : 0
  name        = "${local.instance_name}-sg"
  description = "Managed by garuda yc_compute_host for ${local.instance_name}"
  network_id  = coalesce(var.network_id, data.yandex_vpc_subnet.primary.network_id)

  # One rule per ingress_ports entry. A port-less entry (ICMP) sends no port:
  # YC reads that as the whole protocol, which is the only form ICMP takes.
  dynamic "ingress" {
    for_each = local.all_ingress_rules
    content {
      description    = ingress.value.description
      protocol       = ingress.value.protocol
      port           = ingress.value.port
      v4_cidr_blocks = ingress.value.source_cidrs
    }
  }

  # ICMP of the default set. YC SG ICMP rules have no port field.
  dynamic "ingress" {
    for_each = var.default_ingress ? [1] : []
    content {
      description    = "icmp-v4"
      protocol       = "ICMP"
      v4_cidr_blocks = ["0.0.0.0/0"]
    }
  }

  # UDP 0-65535 is a separate block because it needs from_port/to_port
  # (port range), which cannot be expressed via ingress_ports (single port
  # per rule). Every garuda host runs WireGuard and other UDP services on
  # many ports; opening the whole UDP range avoids duplicating the workload
  # port list in infra and garuda configs.
  dynamic "ingress" {
    for_each = var.default_ingress ? [1] : []
    content {
      description    = "udp-all"
      protocol       = "UDP"
      from_port      = 0
      to_port        = 65535
      v4_cidr_blocks = ["0.0.0.0/0"]
    }
  }

  # Caller-supplied port-range ingress rules. YC SG has no deny rules; use
  # allow ranges to express "open everything except ports X,Y,Z".
  dynamic "ingress" {
    for_each = var.ingress_port_ranges
    content {
      description    = ingress.value.description
      protocol       = ingress.value.protocol
      from_port      = ingress.value.from_port
      to_port        = ingress.value.to_port
      v4_cidr_blocks = ingress.value.source_cidrs
    }
  }

  egress {
    description    = "all-outbound"
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_compute_instance" "this" {
  name        = local.instance_name
  hostname    = local.hostname
  zone        = var.zone
  platform_id = var.platform_id

  allow_stopping_for_update = true

  resources {
    cores         = var.cores
    memory        = var.memory_gb
    core_fraction = var.core_fraction
  }

  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.os.id
      size     = var.boot_disk_size_gb
      type     = var.boot_disk_type
    }
  }

  dynamic "secondary_disk" {
    for_each = { for d in var.attached_disks : d.device_name => d }
    content {
      disk_id     = secondary_disk.value.disk_id
      device_name = secondary_disk.key
      mode        = "READ_WRITE"
    }
  }

  network_interface {
    subnet_id          = var.subnet_id
    nat                = true
    nat_ip_address     = try(var.external_address.external_ipv4_address[0].address, null)
    security_group_ids = local.effective_sg_ids
  }

  scheduling_policy {
    preemptible = var.preemptible
  }

  labels   = var.labels
  metadata = local.effective_metadata

  # metadata["ssh-keys"] flows through to the guest agent
  # (yandex-cloud-guest-agent on *-oslogin family). Rotating
  # tls_private_key.admin or var.ssh_keys triggers an in-place metadata
  # update; the agent rewrites per-user authorized_keys within seconds.
  # No reboot required. allow_stopping_for_update must be true for YC to
  # apply metadata changes on a running instance (see variables.tf).

  lifecycle {
    # try() instead of ||: OpenTofu < 1.10 does not short-circuit, and a
    # null list or element would otherwise fail as a raw index error.
    precondition {
      condition     = try(length(var.external_address.external_ipv4_address) == 1, false)
      error_message = "external_address must have exactly one external_ipv4_address block; got ${jsonencode(var.external_address.external_ipv4_address)}."
    }

    precondition {
      condition     = try(var.external_address.external_ipv4_address[0].address != null, false)
      error_message = "external_address.external_ipv4_address[0].address must not be null."
    }

    precondition {
      condition     = try(var.external_address.external_ipv4_address[0].zone_id == var.zone, false)
      error_message = "external_address zone ${jsonencode(try(var.external_address.external_ipv4_address[0].zone_id, null))} must match instance zone ${jsonencode(var.zone)} (YC static addresses are zonal)."
    }

    # Ignore boot-image drift. `data.yandex_compute_image` resolves the
    # *current* newest image in var.image_family at every plan; without
    # this, a routine upstream image publication in the family (e.g.
    # ubuntu-2404-lts-oslogin) would flip
    # `boot_disk.initialize_params.image_id` and force a full instance
    # replacement — destroying the boot disk of stateful hosts (hubs,
    # long-lived edges) with no operator intent. Everything else on the
    # boot_disk block (size, type) still applies in-place normally.
    #
    # Trade-off: a deliberate OS-image refresh now requires an explicit
    # `terragrunt apply -replace=…` (or `tofu taint`). This is the
    # accepted contract — image rollouts are opt-in, not incidental.
    ignore_changes = [boot_disk[0].initialize_params[0].image_id]
  }
}

