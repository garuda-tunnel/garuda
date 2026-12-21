resource "google_compute_address" "edge" {
  for_each     = local.gcp_edges
  name         = "garuda-${var.env_slug}-${replace(each.key, "_", "-")}-ext"
  project      = var.gcp.project_id
  region       = each.value.region
  address_type = "EXTERNAL"

  lifecycle {
    prevent_destroy = true
  }
}

module "gcp_edges" {
  for_each = local.gcp_edges

  source = "./modules/gcp_compute_host"

  name              = each.key
  env_slug          = var.env_slug
  project_id        = var.gcp.project_id
  region            = each.value.region
  zone              = each.value.zone
  machine_type      = each.value.machine_type
  boot_disk_size_gb = each.value.boot_disk_gb

  # k3s-bootstrap preflight asserts Ubuntu 26.04; the module default is 24.04.
  image = var.gcp_image

  ssh_keys = var.operator_ssh_keys

  # The stand key seeds the ubuntu bootstrap user (k3s-bootstrap provisions
  # the garuda admin on top). No module-generated keypair: key content never
  # crosses the module boundary, callers connect with the key by path.
  ssh_user       = "ubuntu"
  ssh_public_key = local.stand_public_key

  external_address = google_compute_address.edge[each.key]

  # A machine_type change stops and starts the edge (a reboot) instead of failing;
  # the static address and the boot disk stay.
  allow_stopping_for_update = true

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
