data "cloudflare_zone" "main" {
  name = var.cloudflare.zone_name
}

# Every record of this unit lives under the stand base_domain (blast radius:
# a stand must never touch records outside its own domain).

# hub.<base_domain> → Proxmox hub IPv4. Firezone server_url uses this FQDN;
# the k3s API is served on it too (tls-san in mesh.tf).
resource "cloudflare_record" "hub" {
  zone_id = data.cloudflare_zone.main.id
  name    = "${var.hub_fqdn_prefix}.${var.base_domain}"
  type    = "A"
  content = var.proxmox.hub.address
  ttl     = 300
  proxied = false
  comment = "garuda: mini-site hub/Firezone"
}

# <fqdn_prefix>.<base_domain> → edge public IPv4 (GCP and YC edges alike).
resource "cloudflare_record" "edges" {
  for_each = var.edges

  zone_id = data.cloudflare_zone.main.id
  name    = "${each.value.fqdn_prefix}.${var.base_domain}"
  type    = "A"
  content = local.edge_public_ipv4[each.key]
  ttl     = 300
  proxied = false
  comment = "garuda: mini-site edge/${each.key}"
}
