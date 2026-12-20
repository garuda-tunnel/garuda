# Yandex Cloud edges: a caller-owned zonal external address per edge (the
# module attaches it as one-to-one NAT and never touches it, so the public IP
# survives instance replacement) and the yc_compute_host module, wired like
# the GCP edges in gcp.tf.

resource "yandex_vpc_address" "edge" {
  for_each = local.yc_edges

  name      = "garuda-${var.env_slug}-${replace(each.key, "_", "-")}-ext"
  folder_id = var.yc.folder_id

  # deletion_protection guards the address on the YC side too (console, CLI),
  # not only against tofu destroy.
  deletion_protection = true

  external_ipv4_address {
    zone_id = each.value.yc.zone
  }

  lifecycle {
    prevent_destroy = true
  }
}

module "yc_edges" {
  for_each = local.yc_edges

  source = "./modules/yc_compute_host"

  name      = each.key
  env_slug  = var.env_slug
  zone      = each.value.yc.zone
  subnet_id = each.value.yc.subnet_id

  cores             = each.value.yc.cores
  memory_gb         = each.value.yc.memory_gb
  core_fraction     = each.value.yc.core_fraction
  boot_disk_size_gb = each.value.boot_disk_gb

  # k3s-bootstrap preflight asserts Ubuntu 26.04; only *-oslogin families ship
  # the guest agent that syncs metadata ssh-keys.
  image_family = var.yc_image_family

  ssh_keys = var.operator_ssh_keys

  # The stand key seeds the ubuntu bootstrap user (k3s-bootstrap provisions
  # the garuda admin on top). No module-generated keypair: key content never
  # crosses the module boundary, callers connect with the key by path.
  ssh_user       = "ubuntu"
  ssh_public_key = local.stand_public_key

  external_address = yandex_vpc_address.edge[each.key]

  # Edges serve the internet only SSH, their WireGuard mesh ports and ICMP
  # (mesh.tf::local.edge_ingress_ports); not default_ingress, which would also
  # open TCP 80/443 (served on the hub only since v2.1.3) and all of UDP.
  default_ingress = false
  ingress_ports   = local.edge_ingress_ports[each.key]

  labels = {
    garuda_role    = "edge"
    garuda_managed = "terraform"
    garuda_env     = var.env_slug
  }
}
