data "cloudflare_zone" "main" {
  name = var.cloudflare.zone_name
}

locals {
  # hub.<base_domain>: the k3s API name (tls-san in mesh.tf), the hub-ros
  # WireGuard endpoint and, without firezone_fqdn, the Firezone portal (the
  # portal record is not created for it: a CNAME to itself is a loop).
  hub_fqdn = "${var.hub_fqdn_prefix}.${var.base_domain}"
}

# The hub and edge records live under the stand base_domain (blast radius: a
# stand must never touch records outside its own domain); the optional portal
# record may be any name inside the Cloudflare zone (firezone_fqdn).

# hub.<base_domain> → Proxmox hub IPv4. Firezone serves on it unless firezone_fqdn is set;
# the k3s API is served on it too (tls-san in mesh.tf).
resource "cloudflare_record" "hub" {
  zone_id = data.cloudflare_zone.main.id
  name    = local.hub_fqdn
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

# firezone_fqdn → hub record: the portal on its own name, a CNAME so a
# cutover to the hub address is one record change (TTL 60). Unproxied: the
# WireGuard handshake must reach the hub address, not Cloudflare's edge.
# Not created when the name is the hub FQDN itself (a CNAME to itself is a
# loop) or unset (the portal runs on the hub record). An existing record of
# the final name is adopted with an import block — only after state rm of
# the staging instance (README, "Cutover to an existing portal record").
resource "cloudflare_record" "portal" {
  count = var.firezone_fqdn != null && var.firezone_fqdn != local.hub_fqdn ? 1 : 0

  zone_id = data.cloudflare_zone.main.id
  name    = var.firezone_fqdn
  type    = "CNAME"
  content = cloudflare_record.hub.hostname
  ttl     = 60
  proxied = false
  comment = "garuda: mini-site Firezone portal (CNAME to the hub)"
}
