# Validates the optional pinning_egress names of the garuda unit: the portal
# names users pick (name -> role) replace the derived one-entry-per-edge map.
# Does not cover the derived default shape per edge (locals.tftest.hcl,
# one_cluster.tftest.hcl) nor the slug rule of the ipt-server image itself
# (router repo, kube/image/ipt-server/tests/test_config_pinning.py).

mock_provider "routeros" {}
mock_provider "wireguard" {}
mock_provider "tls" {}
mock_provider "dns" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "helm" { alias = "hub" }
mock_provider "kubernetes" { alias = "hub" }

variables {
  env_slug = "mini-site"

  connection_data_hub = {
    host           = "192.0.2.1", user = "operator", connection = "ssh", network_os = "linux",
    password       = null, ssh_private_key_file = null, ssh_private_key = null,
    instance_token = "mock-hub",
  }

  cloudflare_hub = { zone_id = "fixture-zone", record_name = "hub.example.net" }

  routeros = {
    hostname = "routeros-example", management_host = "203.0.113.1",
    user     = "admin", uplink_interface = "ether1"
  }
  routeros_password    = "admin"
  routeros_lan_gateway = "203.0.113.1"

  backbone_subnet        = "192.0.2.0/26"
  border_subnet          = "192.0.2.64/26"
  firezone_client_subnet = "198.51.100.128/25"

  hub_fqdn_prefix = "hub"
  base_domain     = "example.net"

  edges = {
    usa    = { ospf_router_id_peer = "198.51.100.23" }
    mexico = { ospf_router_id_peer = "198.51.100.33" }
    yandex = { ospf_router_id_peer = "198.51.100.43" }
  }

  one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
  infra_mesh = {
    interface     = "mesh0"
    mtu           = 1380
    wg_port_block = [52000, 52255]
    subnet        = "10.200.0.0/24"
    hub_ip        = "10.200.0.10"
    nodes = {
      hub    = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
      usa    = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
      mexico = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
      yandex = { address = "10.200.0.13", underlay_ip = "192.0.2.4", underlay_interface = "ens4" }
    }
  }

  hub_ros = {
    hub_cidr           = "192.0.2.161/28"
    routeros_cidr      = "192.0.2.162/28"
    listen_port        = 51822
    ospf_router_id_hub = "198.51.100.21"
  }

  ospf_router_ids = {
    firezone   = "198.51.100.22"
    ipt_server = "198.51.100.99"
  }

  border_router = {
    router_id = "198.51.100.50"
  }

  ipt_routes_germany_nets = ["203.0.113.0/26", "203.0.113.64/26"]

  firezone_admin_password            = "test-password"
  firezone_wireguard_private_key     = "cAdtCnMYpX08FsFyUbJmRd9ML4frwJkqsXf7pR25LGo=" # RFC 7748 test vector
  firezone_oidc_google_client_id     = "test-id"
  firezone_oidc_google_client_secret = "test-secret"

  # The production shape: the portal names users know -> the role that owns
  # the egress (an edge key, or "border" for the hub's local border).
  pinning_egress = {
    usa    = "usa"
    mexico = "mexico"
    yandex = "yandex"
    russia = "border"
  }
}

# Validates: a portal name resolves to the next-hop of its role, so the name
#   users pick in the portal steers their traffic out of that role's
#   border-router. "russia" is the hub's local border (the production name of
#   role "border"); a typo here would route a whole country's pinned users out
#   of the wrong uplink.
# Code: locals.tf::local.pinning_egress, locals.tf::local.role_gw
# Assertion: russia -> border_router.router_id, usa -> edges.usa.ospf_router_id_peer,
#   mexico and yandex likewise.
# Method: Plan and inspect the local (main.tf passes it to ipt_server_kube
#   unchanged; the router kube module echoes no input as an output).
run "pinning_names_map_to_roles" {
  command = plan

  assert {
    condition     = local.pinning_egress["russia"].gw == var.border_router.router_id
    error_message = "the portal name russia must resolve to the hub border-router router-id (role border)"
  }

  assert {
    condition     = local.pinning_egress["usa"].gw == var.edges.usa.ospf_router_id_peer
    error_message = "the portal name usa must resolve to the usa edge border-router router-id"
  }

  assert {
    condition = (
      local.pinning_egress["mexico"].gw == var.edges.mexico.ospf_router_id_peer &&
      local.pinning_egress["yandex"].gw == var.edges.yandex.ospf_router_id_peer
    )
    error_message = "mexico and yandex must resolve to their edge border-router router-ids"
  }
}

# Validates: the names replace the derived map. A derived "border" entry next
#   to "russia" would show the users two names for one uplink, and the stored
#   pins of the production site refer to the names it configured, nothing else.
# Code: locals.tf::local.pinning_egress
# Assertion: the keys of local.pinning_egress are exactly the configured names.
# Method: Plan and compare the key sets.
run "pinning_names_replace_derived_keys" {
  command = plan

  assert {
    condition     = keys(local.pinning_egress) == ["mexico", "russia", "usa", "yandex"]
    error_message = "a configured pinning_egress must yield exactly its names as keys (no derived border entry)"
  }
}

# Validates: a name pointing at a role that is neither an edge key nor "border"
#   fails the plan. ipt-server would otherwise silently accept a catalog whose
#   next-hop no OSPF speaker advertises and install a blackhole for every
#   client pinned to that name.
# Code: variables.tf::var.pinning_egress validation
# Assertion: Plan fails on var.pinning_egress for an unknown role.
# Method: Plan and expect the variable validation failure.
run "pinning_unknown_role_rejected" {
  command = plan

  variables {
    pinning_egress = { russia = "border", usa = "brazil" }
  }

  expect_failures = [var.pinning_egress]
}

# Validates: the reserved name "auto" is refused here. The ipt-server image
#   refuses it too (Config.py, the no-pin selection), but at pod start: the
#   plan must fail instead of a site being stuck with a CrashLoop.
# Code: variables.tf::var.pinning_egress validation
# Assertion: Plan fails on var.pinning_egress for the key "auto".
# Method: Plan and expect the variable validation failure.
run "pinning_reserved_auto_name_rejected" {
  command = plan

  variables {
    pinning_egress = { russia = "border", auto = "border" }
  }

  expect_failures = [var.pinning_egress]
}

# Validates: a name must be a slug the ipt-server image accepts
#   (^[a-z0-9_-]+$, Config.py validate_pinning_egress_keys): the names are
#   shown in the portal URL/HTML and stored by ipt-server. A name the image
#   rejects would only fail at pod start, after the plan was green.
# Code: variables.tf::var.pinning_egress validation
# Assertion: Plan fails on var.pinning_egress for an uppercase name, a name
#   with a space and an empty name.
# Method: Plan and expect the variable validation failure.
run "pinning_name_rejects_uppercase" {
  command = plan

  variables {
    pinning_egress = { Russia = "border" }
  }

  expect_failures = [var.pinning_egress]
}

run "pinning_name_rejects_space" {
  command = plan

  variables {
    pinning_egress = { "united states" = "usa" }
  }

  expect_failures = [var.pinning_egress]
}

run "pinning_name_rejects_empty" {
  command = plan

  variables {
    pinning_egress = { "" = "usa" }
  }

  expect_failures = [var.pinning_egress]
}

# Validates: an empty map is refused. {} is not "no override" (that is null):
#   it is an empty catalog, which ipt-server takes as "pinning disabled"
#   (ipt_server/main.py: no kernel writes, no HTTP portal) while the plan
#   stays green. A site would silently lose its self-service pinning.
# Code: variables.tf::var.pinning_egress validation
# Assertion: Plan fails on var.pinning_egress for {}.
# Method: Plan with pinning_egress = {} and expect the validation failure.
run "pinning_empty_map_rejected" {
  command = plan

  variables {
    pinning_egress = {}
  }

  expect_failures = [var.pinning_egress]
}

# Validates: underscore and dash names are accepted, like the image accepts
#   them: the plan must not refuse what the component takes (same rule on
#   both sides of the boundary).
# Code: variables.tf::var.pinning_egress validation
# Assertion: the plan succeeds and both names resolve to their role.
# Method: Plan with such names and inspect the gateways.
run "pinning_name_accepts_underscore_and_dash" {
  command = plan

  variables {
    pinning_egress = { usa_east = "usa", yandex-ru = "yandex", russia = "border" }
  }

  assert {
    condition = (
      local.pinning_egress["usa_east"].gw == var.edges.usa.ospf_router_id_peer &&
      local.pinning_egress["yandex-ru"].gw == var.edges.yandex.ospf_router_id_peer
    )
    error_message = "underscore and dash names must be accepted and resolve to their role"
  }
}

# Validates: with pinning_egress unset (null), the catalog is the derived map
#   as before: one entry per edge key plus "border". local-stand and the test
#   fixtures do not set the input, so their plan must not change.
# Code: locals.tf::local.pinning_egress
# Assertion: keys == edges keys + border; each gw as derived (edge router-id,
#   border_router router-id).
# Method: Plan without the input and compare against the edge inputs.
run "defaults_unchanged" {
  command = plan

  variables {
    pinning_egress = null
  }

  assert {
    condition     = keys(local.pinning_egress) == ["border", "mexico", "usa", "yandex"]
    error_message = "an unset pinning_egress must keep one entry per edge key plus border"
  }

  assert {
    condition     = alltrue([for k, e in var.edges : local.pinning_egress[k].gw == e.ospf_router_id_peer])
    error_message = "an unset pinning_egress must keep resolving each edge key to its border-router router-id"
  }

  assert {
    condition     = local.pinning_egress["border"].gw == var.border_router.router_id
    error_message = "an unset pinning_egress must keep the border entry at the hub border-router router-id"
  }
}
