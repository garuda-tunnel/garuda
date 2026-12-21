# Tests for the optional Firezone portal FQDN of examples/mini-site/infra
# (firezone_fqdn): a CNAME to the hub record, created only when the name
# differs from the hub FQDN. Validates the record contract the garuda unit
# and a production cutover rely on (name, type, target, TTL, unproxied) and
# that an unset input leaves the plan as before.
# Uses mock providers and plan-only runs. The cloudflare mock returns one
# value per attribute, so the portal record's computed hostname is pinned
# by an override_resource on the mock (see below).

mock_provider "proxmox" {}
mock_provider "google" {}
mock_provider "yandex" {}
# The portal record's hostname is computed by the provider (the zone turns
# "vpn" into "vpn.example.net"). The mock returns one fixed value per
# attribute, so it is pinned here; the assertions then prove the record is
# created as var.firezone_fqdn and that the output follows the record.
mock_provider "cloudflare" {
  override_resource {
    target = cloudflare_record.portal[0]
    values = { hostname = "vpn.example.net" }
  }
}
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

# Validates: with firezone_fqdn set to a name other than the hub FQDN, the
#   unit plans exactly one portal record: an unproxied CNAME named by the
#   input, inside the Cloudflare zone, pointing at the hub record's hostname,
#   with TTL 60 so a cutover to the hub address propagates within a minute.
# Code: cloudflare.tf::cloudflare_record.portal, outputs.tf::output.cloudflare_portal
# Assertion: one cloudflare_record.portal in the zone, name == var.firezone_fqdn,
#   type CNAME, content == cloudflare_record.hub.hostname, ttl 60, proxied false;
#   output cloudflare_portal = { zone_id, record_name } with record_name the
#   record's hostname.
# Method: Plan with firezone_fqdn = "vpn.example.net" and mock providers.
run "portal_cname_to_hub" {
  command = plan

  variables {
    firezone_fqdn = "vpn.example.net"
  }

  assert {
    condition = alltrue([
      for r in cloudflare_record.portal : r.zone_id == data.cloudflare_zone.main.id && r.name == var.firezone_fqdn
    ])
    error_message = "the portal record must be one CNAME named var.firezone_fqdn inside the Cloudflare zone"
  }

  assert {
    condition = alltrue([
      for r in cloudflare_record.portal : r.type == "CNAME" && r.content == cloudflare_record.hub.hostname
    ])
    error_message = "the portal record must be a CNAME to the hub record's hostname (content = cloudflare_record.hub.hostname)"
  }

  assert {
    condition     = cloudflare_record.portal[0].ttl == 60 && cloudflare_record.portal[0].proxied == false
    error_message = "the portal record must be unproxied with TTL 60 (clients resolve the hub address directly; a cutover propagates within a minute)"
  }

  assert {
    condition     = output.cloudflare_portal == { zone_id = data.cloudflare_zone.main.id, record_name = cloudflare_record.portal[0].hostname } && output.cloudflare_portal.record_name == var.firezone_fqdn
    error_message = "output cloudflare_portal must publish the portal record's zone and hostname (the record's FQDN in the zone)"
  }
}

# Validates: firezone_fqdn equal to the hub FQDN plans no portal record (a
#   CNAME pointing at itself is a DNS loop and Cloudflare rejects it) and the
#   output is null, exactly as with the input unset.
# Code: cloudflare.tf::cloudflare_record.portal (count), outputs.tf::output.cloudflare_portal
# Assertion: no cloudflare_record.portal; output cloudflare_portal == null.
# Method: Plan with firezone_fqdn = "<hub_fqdn_prefix>.<base_domain>".
run "portal_equal_to_hub_adds_no_record" {
  command = plan

  variables {
    firezone_fqdn = "hub.example.net"
  }

  assert {
    condition     = length(cloudflare_record.portal) == 0
    error_message = "a portal FQDN equal to the hub FQDN must plan no record (the hub A record already serves the portal)"
  }

  assert {
    condition     = output.cloudflare_portal == null
    error_message = "output cloudflare_portal must be null when no portal record is planned"
  }
}

# Validates: firezone_fqdn must be a lowercase DNS name, the same rule as
#   garuda/ (one key feeds both units; neither may accept what the other
#   refuses). Uppercase is rejected at plan time instead of creating a record
#   the Gateway listener cannot match.
# Code: variables.tf::var.firezone_fqdn validation
# Assertion: Plan fails on var.firezone_fqdn for a mixed-case name and a
#   trailing dot.
# Method: Plan and expect the variable validation failure.
run "portal_rejects_uppercase" {
  command = plan

  variables {
    firezone_fqdn = "VPN.Example.NET"
  }

  expect_failures = [
    var.firezone_fqdn,
  ]
}

run "portal_rejects_trailing_dot" {
  command = plan

  variables {
    firezone_fqdn = "vpn.example.net."
  }

  expect_failures = [
    var.firezone_fqdn,
  ]
}

# Validates: a portal name outside the Cloudflare zone is refused at plan
#   time. The zone is the unit's whole DNS scope: a name under another zone
#   would be created in a zone this token may not own, or fail at apply with
#   an opaque API error instead of a named variable.
# Code: variables.tf::var.firezone_fqdn validation
# Assertion: the plan fails on var.firezone_fqdn.
# Method: Plan with expect_failures in a zone of its own (zone.example.net,
#   so every name stays under example.net): one name in a foreign zone and
#   one that only shares the zone's suffix as a label fragment
#   ("notzone.example.net").
run "portal_outside_zone_rejected" {
  command = plan

  variables {
    cloudflare = {
      zone_name = "zone.example.net"
    }
    base_domain   = "zone.example.net"
    firezone_fqdn = "vpn.other.example.net"
  }

  expect_failures = [
    var.firezone_fqdn,
  ]
}

run "portal_zone_suffix_is_label_bound" {
  command = plan

  variables {
    cloudflare = {
      zone_name = "zone.example.net"
    }
    base_domain   = "zone.example.net"
    firezone_fqdn = "vpn.notzone.example.net"
  }

  expect_failures = [
    var.firezone_fqdn,
  ]
}

# Validates: the zone apex itself is a valid portal name (the message of the
#   zone validation says "inside the zone", and the apex is inside it): a
#   portal on the bare zone name must plan a CNAME at the apex, not fail.
# Code: variables.tf::var.firezone_fqdn validation (zone suffix)
# Assertion: the plan succeeds with one portal record named example.net.
# Method: Plan with firezone_fqdn = "example.net" (the fixture zone).
run "portal_zone_apex_accepted" {
  command = plan

  variables {
    firezone_fqdn = "example.net"
  }

  assert {
    condition     = length(cloudflare_record.portal) == 1 && cloudflare_record.portal[0].name == "example.net"
    error_message = "the zone apex must be accepted as firezone_fqdn and plan one portal record"
  }
}

# Validates: a portal name equal to an edge FQDN is refused. The edge record
#   is an A record owned by cloudflare_record.edges; a portal of the same
#   name would be a second record of that name (a CNAME that Cloudflare
#   rejects next to the A record, or a conflict at apply), and Firezone would
#   be served from the edge address.
# Code: variables.tf::var.firezone_fqdn validation (edge FQDNs)
# Assertion: Plan fails on var.firezone_fqdn.
# Method: Plan with firezone_fqdn = "<edges.pt.fqdn_prefix>.<base_domain>".
run "portal_equal_to_edge_rejected" {
  command = plan

  variables {
    firezone_fqdn = "pt.example.net"
  }

  expect_failures = [
    var.firezone_fqdn,
  ]
}

# Validates: with firezone_fqdn unset (null) the unit plans no portal record
#   and no portal output, so existing users (local-stand, test fixtures) see
#   no plan change from the new input.
# Code: variables.tf::var.firezone_fqdn (default), cloudflare.tf::cloudflare_record.portal
# Assertion: no cloudflare_record.portal; output cloudflare_portal == null;
#   the hub record keeps its name and TTL.
# Method: Plan with the shared fixture (no firezone_fqdn).
run "defaults_unchanged" {
  command = plan

  assert {
    condition     = length(cloudflare_record.portal) == 0 && output.cloudflare_portal == null
    error_message = "an unset firezone_fqdn must plan no portal record and publish no portal output"
  }

  assert {
    condition     = cloudflare_record.hub.name == "${var.hub_fqdn_prefix}.${var.base_domain}" && cloudflare_record.hub.ttl == 300
    error_message = "the hub record must be unchanged when firezone_fqdn is unset"
  }
}
