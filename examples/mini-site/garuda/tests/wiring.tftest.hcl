# Validates that the workload modules are correctly wired from the unit's inputs.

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

  # The edge key is the node's k3s name; the only field is the router-id of the
  # node's border-router (the egress next-hop of that role).
  edges = {
    pt = { ospf_router_id_peer = "198.51.100.23" }
    de = { ospf_router_id_peer = "198.51.100.33" }
  }

  one_cluster = { hub_node = "hub", hub_node_ip = "10.200.0.10", mesh_interface = "mesh0", pod_mtu = 1280 }
  infra_mesh = {
    interface     = "mesh0"
    mtu           = 1380
    wg_port_block = [52000, 52255]
    subnet        = "10.200.0.0/24"
    hub_ip        = "10.200.0.10"
    nodes = {
      hub = { address = "10.200.0.10", underlay_ip = "192.0.2.1", underlay_interface = "eth0" }
      pt  = { address = "10.200.0.11", underlay_ip = "192.0.2.2", underlay_interface = "ens4" }
      de  = { address = "10.200.0.12", underlay_ip = "192.0.2.3", underlay_interface = "ens4" }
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

}

run "edge_border_routers_are_wired" {
  command = plan

  assert {
    condition     = alltrue([for k, m in module.border_router_edge : m.deployment_name == "border-router-${k}"])
    error_message = "each edge border-router deployment must be border-router-<edge key>"
  }

  assert {
    condition     = keys(module.border_router_edge) == ["de", "pt"]
    error_message = "one border-router per edge key, none for the hub"
  }
}

run "hub_k3s_modules_are_wired" {
  command = plan

  assert {
    condition     = module.garuda_k8s_hub.namespace == "garuda"
    error_message = "hub Kubernetes bootstrap must create/use namespace garuda"
  }

  assert {
    condition     = module.wireguard_kube_hub_ros[0].deployment_name == "wg-hub-ros"
    error_message = "hub-side RouterOS deployment must be wg-hub-ros"
  }

  assert {
    condition     = module.cert_manager.cluster_issuer_name == "letsencrypt-prod"
    error_message = "cert_manager module must expose letsencrypt-prod cluster issuer by default"
  }

  assert {
    condition     = module.k8s_gateway_bootstrap.gateway_name == "platform-gateway"
    error_message = "k8s_gateway_bootstrap must expose stable gateway name"
  }

  assert {
    condition     = module.k8s_gateway_bootstrap.gateway_namespace == "gateway-system"
    error_message = "k8s_gateway_bootstrap must live in gateway-system namespace"
  }

  # firezone_kube receives gateway_ref inline from k8s_gateway_bootstrap outputs (see main.tf).
  # module.firezone_kube does not re-expose gateway_ref, so the wiring contract is
  # validated by locking both k8s_gateway_bootstrap outputs above and confirming the
  # service URL is reachable under the same FQDN that the gateway routes.
  assert {
    condition     = module.firezone_kube.service_url == "https://${var.hub_fqdn_prefix}.${var.base_domain}"
    error_message = "firezone_kube service_url must match the hub FQDN routed by platform-gateway (gateway_ref wiring contract)"
  }

  assert {
    condition     = module.firezone_kube.deployment_name == "firezone"
    error_message = "firezone_kube deployment must be firezone"
  }

  assert {
    condition     = module.ipt_server_kube.deployment_name == "ipt-server"
    error_message = "ipt_server_kube deployment must be ipt-server"
  }
}

run "border_router_module_is_wired" {
  command = plan

  assert {
    condition     = module.border_router.deployment_name == "border-router"
    error_message = "border_router module must be wired and named border-router"
  }
}

run "tunnel_path_empty_yields_inert_kubeconfig_path" {
  command = plan

  # One cluster: the hub connection is the only one read.
  assert {
    condition     = local.hub_kubeconfig_path == ""
    error_message = "hub_kubeconfig_path must be \"\" when var.tunnel_path is unset (mock-state / tofu test path)"
  }
}

# Validates: with firezone_fqdn set, the Firezone portal is served on that
#   name end to end: the Firezone EXTERNAL_URL / HTTPRoute host (module
#   firezone_kube.server_fqdn) and the platform Gateway HTTPS listener whose
#   cert-manager Certificate is issued for the same DNS name. A mismatch
#   between the two yields a certificate for one name and a route on another:
#   clients get TLS errors.
# Code: locals.tf::local.firezone_fqdn, main.tf::module.firezone_kube (server_fqdn),
#   main.tf::module.k8s_gateway_bootstrap (hostnames)
# Assertion: local.firezone_fqdn == var.firezone_fqdn; firezone_kube.service_url
#   == "https://<firezone_fqdn>"; the Gateway listener hostname == <firezone_fqdn>
#   under the stable listener name "hub" (cert secret "hub-tls").
# Method: Plan with firezone_fqdn = "vpn.example.net" and mock providers; the
#   Gateway listeners are read from the module's output "hostnames" (module
#   call arguments and module-internal resources are not referenceable).
run "firezone_fqdn_overrides_hub" {
  command = plan

  variables {
    firezone_fqdn = "vpn.example.net"
  }

  assert {
    condition     = local.firezone_fqdn == "vpn.example.net" && local.hub_fqdn == "hub.example.net"
    error_message = "local.firezone_fqdn must be var.firezone_fqdn while the hub FQDN keeps serving the hub-ros WireGuard endpoint and the k3s API"
  }

  assert {
    condition     = module.firezone_kube.service_url == "https://vpn.example.net"
    error_message = "firezone_kube must advertise the portal on var.firezone_fqdn (EXTERNAL_URL and HTTPRoute host)"
  }

  assert {
    condition = (
      length(module.k8s_gateway_bootstrap.hostnames) == 1 &&
      module.k8s_gateway_bootstrap.hostnames[0].name == "hub" &&
      module.k8s_gateway_bootstrap.hostnames[0].hostname == "vpn.example.net" &&
      module.k8s_gateway_bootstrap.hostnames[0].cert_secret_name == "hub-tls"
    )
    error_message = "the platform Gateway must listen for var.firezone_fqdn on the stable \"hub\" listener (cert secret hub-tls): the certificate is reissued for the new DNS name"
  }
}

# Validates: firezone_fqdn must be a lowercase DNS name, the same rule as
#   infra/ (one key feeds both units; neither may accept what the other
#   refuses). A Gateway listener hostname is a DNS name, so an uppercase
#   name is rejected at the site boundary instead of deep in the
#   Gateway/cert apply.
# Code: variables.tf::var.firezone_fqdn validation
# Assertion: Plan fails on var.firezone_fqdn for an uppercase name, an
#   underscore label, an empty label and a trailing dot.
# Method: Plan and expect the variable validation failure.
run "firezone_fqdn_rejects_uppercase" {
  command = plan

  variables {
    firezone_fqdn = "VPN.Example.NET"
  }

  expect_failures = [var.firezone_fqdn]
}

run "firezone_fqdn_rejects_underscore_label" {
  command = plan

  variables {
    firezone_fqdn = "vpn_portal.example.net"
  }

  expect_failures = [var.firezone_fqdn]
}

run "firezone_fqdn_rejects_empty_label" {
  command = plan

  variables {
    firezone_fqdn = "vpn..example.net"
  }

  expect_failures = [var.firezone_fqdn]
}

run "firezone_fqdn_rejects_trailing_dot" {
  command = plan

  variables {
    firezone_fqdn = "vpn.example.net."
  }

  expect_failures = [var.firezone_fqdn]
}

# Validates: with firezone_fqdn unset (null), the portal stays on the hub FQDN
#   as before: Firezone service_url and the Gateway listener hostname are both
#   hub_fqdn_prefix.base_domain, so existing users of the example (local-stand,
#   test fixtures) see no plan change from the new input.
# Code: locals.tf::local.firezone_fqdn, main.tf::module.firezone_kube, module.k8s_gateway_bootstrap
# Assertion: local.firezone_fqdn == local.hub_fqdn; service_url and the Gateway
#   listener hostname are the hub FQDN.
# Method: Plan with the shared fixture (no firezone_fqdn).
run "firezone_fqdn_defaults_unchanged" {
  command = plan

  assert {
    condition     = local.firezone_fqdn == local.hub_fqdn && local.firezone_fqdn == "${var.hub_fqdn_prefix}.${var.base_domain}"
    error_message = "an unset firezone_fqdn must keep the portal on the hub FQDN"
  }

  assert {
    condition     = module.firezone_kube.service_url == "https://${local.hub_fqdn}"
    error_message = "firezone_kube must keep advertising the hub FQDN when firezone_fqdn is unset"
  }

  assert {
    condition = (
      length(module.k8s_gateway_bootstrap.hostnames) == 1 &&
      module.k8s_gateway_bootstrap.hostnames[0].name == "hub" &&
      module.k8s_gateway_bootstrap.hostnames[0].hostname == local.hub_fqdn &&
      module.k8s_gateway_bootstrap.hostnames[0].cert_secret_name == "hub-tls"
    )
    error_message = "the platform Gateway must keep listening for the hub FQDN on the \"hub\" listener when firezone_fqdn is unset"
  }
}
