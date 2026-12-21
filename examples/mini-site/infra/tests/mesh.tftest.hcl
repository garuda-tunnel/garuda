# Tests for the one-cluster composition of examples/mini-site/infra: one k3s
# cluster over a WireGuard + OSPF host mesh (Proxmox hub = k3s server, GCP or Yandex
# Cloud edges = agents). Validates the mesh wiring that mini-site/garuda and
# the e2e suite consume: output "mesh" keeps the contract of
# examples/local-stand/infra.
# Uses mock providers and plan-only runs — no real cloud credentials, SSH or
# host changes. The ansible-role runner modules have no outputs, so in a test
# every module instance is an empty object: the composition is asserted through
# the wiring that drives their for_each (the unit's testing-only outputs).
#
# Key sets are compared with toset(...): sort(keys(x)) is a list and never
# equals a tuple literal.

mock_provider "proxmox" {}
# The google mock returns one value per attribute, so every edge would get the
# same public IPv4 and the peers of a node would not be distinguishable from
# its own address. Each edge gets a distinct TEST-NET-3 address instead; the
# module's public_ipv4 follows the caller-owned address. The yandex mock gets
# the same treatment for the YC edge.
mock_provider "google" {
  override_resource {
    target = google_compute_address.edge["pt"]
    values = { address = "203.0.113.11" }
  }
  override_resource {
    target = google_compute_address.edge["de"]
    values = { address = "203.0.113.12" }
  }
}
mock_provider "yandex" {
  override_resource {
    target = yandex_vpc_address.edge["ya"]
    # A block is overridden by an object (not a list), and only by computed
    # attributes: zone_id is configured in yc.tf and must not be repeated.
    values = { external_ipv4_address = { address = "203.0.113.13" } }
  }
}
mock_provider "cloudflare" {}
mock_provider "routeros" {}
mock_provider "tls" {}
mock_provider "local" {}
mock_provider "random" {}
# Distinct public keys per node, so a link can be traced to its peer.
mock_provider "wireguard" {
  override_resource {
    target = wireguard_asymmetric_key.mesh["hub"]
    values = { public_key = "hub-public-key" }
  }
  override_resource {
    target = wireguard_asymmetric_key.mesh["pt"]
    values = { public_key = "pt-public-key" }
  }
  override_resource {
    target = wireguard_asymmetric_key.mesh["de"]
    values = { public_key = "de-public-key" }
  }
}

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

  edges = {
    pt = {
      machine_type = "e2-small"
      boot_disk_gb = 20
      region       = "us-central1"
      zone         = "us-central1-a"
      fqdn_prefix  = "pt"
      mesh_address = "10.200.0.11"
    }
    de = {
      machine_type = "e2-small"
      boot_disk_gb = 20
      region       = "europe-west3"
      zone         = "europe-west3-a"
      fqdn_prefix  = "de"
      mesh_address = "10.200.0.12"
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

  operator_ssh_keys = ["operator:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample operator@example"]
}

# Validates: the unit composes one cluster the way examples/local-stand/infra
#   does — the host step and the mesh on every node, the k3s server on the hub
#   alone, one k3s agent per edge — and no node is a cluster of its own any more.
# Code: k3s.tf::local.k3s_nodes (for_each of module.k3s_host), mesh.tf::local.mesh_nodes (for_each of module.wgmesh; module.k3s_hub takes its "hub" entry, module.k3s_agent every other one).
# Assertion: the hub and one entry per edge are cluster nodes and mesh nodes;
#   node_type is initial on the hub and agent on every edge (the collection
#   refuses a second initial node: every edge joins the hub's cluster); the
#   client VM is in none of them.
# Method: Plan with mock providers. The runner modules have no outputs, so
#   their instances are empty objects in a test: the composition is asserted
#   through the wiring that drives their for_each. The module blocks themselves
#   are checked by the plan compiling (an undeclared module fails the run).
run "one_cluster_modules" {
  command = plan

  assert {
    condition     = toset(keys(output.test_k3s_bootstrap_nodes)) == toset(["de", "hub", "pt"]) && toset(keys(output.mesh.nodes)) == toset(["de", "hub", "pt"])
    error_message = "the host step and the mesh must run on the hub and on every edge, and on nobody else"
  }

  assert {
    condition     = output.test_k3s_bootstrap_nodes.hub.node_type == "initial" && alltrue([for k in ["pt", "de"] : output.test_k3s_bootstrap_nodes[k].node_type == "agent"])
    error_message = "the hub must be the initial server and every edge an agent joining it (one cluster, none per node)"
  }

  assert {
    condition     = !contains(keys(output.mesh.nodes), "client") && !contains(keys(output.test_k3s_bootstrap_nodes), "client")
    error_message = "the client VM is not a cluster node and must be neither in the mesh nor bootstrapped"
  }
}

# Validates: mesh addresses are explicit inputs; adding or removing an edge
#   never shifts the address of another node (OVN remembers the Node IP).
# Code: variables.tf::var.host_mesh.hub_mesh_address, var.edges[*].mesh_address; mesh.tf::local.mesh_nodes; outputs.tf::output.mesh.
# Assertion: output.mesh.nodes[*].address is exactly the configured address;
#   without the "de" edge the hub and "pt" keep theirs and hub_ip is unchanged.
# Method: Plan with the shared variables, then plan again with edges = { pt }.
run "mesh_addresses_are_inputs" {
  command = plan

  assert {
    condition = alltrue([
      output.mesh.hub_ip == "10.200.0.10",
      output.mesh.nodes.hub.address == "10.200.0.10",
      output.mesh.nodes.pt.address == "10.200.0.11",
      output.mesh.nodes.de.address == "10.200.0.12",
    ])
    error_message = "every node must carry its configured mesh address and hub_ip the hub's"
  }

  assert {
    condition     = toset(keys(output.mesh.nodes)) == toset(["de", "hub", "pt"])
    error_message = "output.mesh.nodes must hold the hub and every edge"
  }
}

run "mesh_addresses_survive_edge_removal" {
  command = plan

  variables {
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
  }

  assert {
    condition = alltrue([
      output.mesh.hub_ip == "10.200.0.10",
      output.mesh.nodes.hub.address == "10.200.0.10",
      output.mesh.nodes.pt.address == "10.200.0.11",
      toset(keys(output.mesh.nodes)) == toset(["hub", "pt"]),
    ])
    error_message = "removing an edge must not change the mesh addresses of the remaining nodes"
  }

  assert {
    condition     = toset(keys(output.test_k3s_bootstrap_nodes)) == toset(["hub", "pt"])
    error_message = "the remaining edge alone is a cluster node beside the hub"
  }
}

# Validates: D6 of the host mesh plan: one link per node pair; on node A the
#   link to B listens on wg_base_port + last octet of B, and A dials B's public
#   address at B's port for A. Both ends of a link therefore agree.
# Code: mesh.tf::local.mesh_port, local.mesh_links (consumed by module.wgmesh).
# Assertion: the hub's link to pt is {peer pt, peer_address .11, pt's public
#   key, listen_port 52011, endpoint 203.0.113.11:52010}; every node has
#   exactly n-1 links, never to itself; for every link A->B, B's link to A
#   listens on the port in A's endpoint and dials A's underlay at A's
#   listen_port.
# Method: Plan with hub .10, pt .11, de .12 and mock providers (distinct
#   public keys per node).
run "links_are_full_mesh_with_d6_ports" {
  command = plan

  assert {
    condition = one([for l in output.test_mesh_links.hub : l if l.peer == "pt"]) == {
      peer            = "pt"
      peer_address    = "10.200.0.11"
      peer_public_key = "pt-public-key"
      listen_port     = 52011
      endpoint        = "203.0.113.11:52010"
    }
    error_message = "the hub's link to pt must listen on 52011 and dial pt's public address at 52010"
  }

  assert {
    condition = alltrue([
      for name, links in output.test_mesh_links :
      length(links) == length(output.mesh.nodes) - 1 &&
      toset([for l in links : l.peer]) == toset([for k in keys(output.mesh.nodes) : k if k != name])
    ])
    error_message = "every node must have exactly one link to every other node and none to itself"
  }

  assert {
    condition = alltrue(flatten([
      for a, links in output.test_mesh_links : [
        for l in links : [
          for back in output.test_mesh_links[l.peer] :
          l.endpoint == "${output.mesh.nodes[l.peer].underlay_ip}:${back.listen_port}" &&
          back.endpoint == "${output.mesh.nodes[a].underlay_ip}:${l.listen_port}"
          if back.peer == a
        ]
      ]
    ]))
    error_message = "both ends of every link must agree: A dials B at B's listen port for A, and the other way round"
  }

  assert {
    condition     = output.mesh.nodes.pt.underlay_ip == "203.0.113.11" && cloudflare_record.edges["pt"].content == "203.0.113.11"
    error_message = "the edge underlay address must be the public IPv4 that DNS publishes (one source: local.edge_public_ipv4)"
  }
}

# Validates: adding an edge changes no existing link (Review Focus 2).
# Code: mesh.tf::local.mesh_links.
# Assertion: with a fourth node yy (.13, YC), every link among hub, pt and de
#   is exactly as in the three-node plan above (literal values).
# Method: Plan with edges pt, de and yy.
run "adding_an_edge_keeps_existing_links" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      de = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "europe-west3"
        zone         = "europe-west3-a"
        fqdn_prefix  = "de"
        mesh_address = "10.200.0.12"
      }
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  assert {
    condition = toset([for l in output.test_mesh_links.hub : "${l.peer}/${l.listen_port}/${l.endpoint}" if l.peer != "ya"]) == toset([
      "pt/52011/203.0.113.11:52010",
      "de/52012/203.0.113.12:52010",
      ]) && toset([for l in output.test_mesh_links.pt : "${l.peer}/${l.listen_port}/${l.endpoint}" if l.peer != "ya"]) == toset([
      "hub/52010/${var.proxmox.hub.address}:52011",
      "de/52012/203.0.113.12:52011",
    ])
    error_message = "adding an edge must not change any existing link's port or endpoint"
  }

  assert {
    condition     = one([for l in output.test_mesh_links.hub : l.listen_port if l.peer == "ya"]) == 52013
    error_message = "the new edge gets its own port on every existing node"
  }
}

# Validates: an edge accepts from the internet only SSH, its WireGuard port for
#   every other node and ICMP; nothing else.
# Code: mesh.tf::local.edge_ingress_ports (gcp.tf, yc.tf).
# Assertion: pt's ingress is exactly tcp/22, udp/52010 (hub), udp/52012 (de),
#   icmp.
# Method: Plan; the per-edge list is exposed by test_edge_ingress_ports.
run "edge_ingress_is_wireguard_only" {
  command = plan

  assert {
    condition = toset([
      for r in output.test_edge_ingress_ports.pt : "${lower(r.protocol)}/${try(r.port, "any")}"
    ]) == toset(["tcp/22", "udp/52010", "udp/52012", "icmp/any"])
    error_message = "pt must accept exactly SSH, UDP 52010 (hub) and 52012 (de), and ICMP"
  }
}

# Validates: wg_base_port moves the whole port block (A9: the perimeter reads
#   the block from output mesh).
# Code: variables.tf::var.host_mesh.wg_base_port; mesh.tf::local.mesh.
# Assertion: wg_base_port = 53000 gives wg_port_block [53000, 53255] and the
#   hub's link to pt listens on 53011.
# Method: Plan with wg_base_port = 53000.
run "base_port_moves_the_block" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      wg_base_port     = 53000
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  assert {
    condition     = output.mesh.wg_port_block == [53000, 53255] && one([for l in output.test_mesh_links.hub : l.listen_port if l.peer == "pt"]) == 53011
    error_message = "wg_base_port 53000 must give the block [53000, 53255] and ports from 53000"
  }
}

# Validates: the controller key files are private (D7).
# Code: mesh.tf::local_sensitive_file.mesh_key, local_sensitive_file.ospf_key.
# Assertion: one file per node plus the OSPF key, every one 0600.
run "key_files_private" {
  command = plan

  assert {
    condition     = output.test_mesh_key_files == { hub = "0600", pt = "0600", de = "0600", ospf = "0600" }
    error_message = "every controller key file must be 0600"
  }
}

# Validates: host mesh inputs the collection or the hub cannot honour are
#   refused at plan time (D6, D9, interface-name length).
# Code: variables.tf::var.host_mesh, var.edges validation.
# Assertion: each plan fails on the named variable.
# Method: One plan per rejection with expect_failures.
run "rejects_underlay_mtu_1459" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      underlay_mtu     = 1459
      key_dir          = "/tmp/mini-site-tests-mesh"
    }
  }

  expect_failures = [var.host_mesh]
}

run "rejects_base_port_past_the_range" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      wg_base_port     = 65400
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [var.host_mesh]
}

run "rejects_block_containing_firezone" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      wg_base_port     = 51609
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [var.host_mesh]
}

run "rejects_block_containing_geneve" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      wg_base_port     = 6071
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [var.host_mesh]
}

run "rejects_block_containing_vxlan" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      wg_base_port     = 8472
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [var.host_mesh]
}

# A GCP edge on a site left at the default underlay_mtu 1500 (e.g. the first
# GCP edge of a YC-only site) must fail the plan, not lower every MTU.
run "rejects_underlay_above_an_edge_nic" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      key_dir          = "/tmp/mini-site-tests-mesh"
    }
  }

  expect_failures = [var.edges]
}

run "rejects_edge_named_ospf" {
  command = plan

  variables {
    edges = {
      ospf = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "ospf"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [var.edges]
}

run "rejects_relative_key_dir" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      key_dir          = "keys"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [var.host_mesh]
}

run "rejects_duplicate_last_octet" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/16"
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.1.10"
      }
    }
  }

  expect_failures = [var.edges]
}

# Validates: a Yandex Cloud edge is a full mesh node — in output.mesh.nodes
#   with the only NIC of a YC VM (eth0) as its underlay interface, its public
#   IPv4 dialled by the hub and the GCP edge, dialling both back, and published
#   in DNS like a GCP edge.
# Code: k3s.tf::local.edge_public_ipv4; mesh.tf::local.underlay_interface, local.mesh_nodes, local.mesh_links; cloudflare.tf::cloudflare_record.edges.
# Assertion: output.mesh.nodes.ya = { address 10.200.0.13, underlay_ip
#   203.0.113.13, underlay_interface eth0 }; the hub and pt dial
#   203.0.113.13; ya dials the hub address and 203.0.113.11, never its own
#   address; the ya DNS record points at 203.0.113.13.
# Method: Plan with edges = { pt (gcp), ya (yc) } and mock providers (the YC
#   address is overridden with a distinct TEST-NET-3 address).
run "yc_edge_in_mesh" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  assert {
    condition     = toset(keys(output.mesh.nodes)) == toset(["hub", "pt", "ya"])
    error_message = "the YC edge must be a mesh node beside the hub and the GCP edge"
  }

  assert {
    condition = alltrue([
      output.mesh.nodes.ya.address == "10.200.0.13",
      output.mesh.nodes.ya.underlay_ip == "203.0.113.13",
      output.mesh.nodes.ya.underlay_interface == "eth0",
      output.mesh.nodes.pt.underlay_interface == "ens4",
    ])
    error_message = "the YC edge must use its mesh address, its public IPv4 as underlay and eth0 (the only NIC of a YC VM)"
  }

  assert {
    condition     = toset([for l in output.test_mesh_links.hub : l.endpoint]) == toset(["203.0.113.11:52010", "203.0.113.13:52010"]) && contains([for l in output.test_mesh_links.pt : l.endpoint], "203.0.113.13:52011")
    error_message = "the hub and the GCP edge must dial the YC edge's public address"
  }

  assert {
    condition     = toset([for l in output.test_mesh_links.ya : l.endpoint]) == toset(["${var.proxmox.hub.address}:52013", "203.0.113.11:52013"])
    error_message = "the YC edge must dial the hub address and the GCP edge's public address, never its own"
  }

  assert {
    condition     = cloudflare_record.edges["ya"].content == "203.0.113.13" && cloudflare_record.edges["ya"].name == "ya.${var.base_domain}"
    error_message = "the YC edge must be published in DNS at its public IPv4 like a GCP edge"
  }

  assert {
    condition     = toset(keys(output.test_k3s_bootstrap_nodes)) == toset(["hub", "pt", "ya"]) && output.test_k3s_bootstrap_nodes.ya.host == "203.0.113.13"
    error_message = "the YC edge must be bootstrapped as a cluster node at its public IPv4"
  }
}

# Validates: output "mesh" is the contract examples/local-stand/infra publishes
#   (consumed by mini-site/garuda's infra_mesh precondition and the e2e suite).
# Code: outputs.tf::output.mesh; mesh.tf::local.mesh_nodes, local.underlay_interface.
# Assertion: the top-level keys and the keys of every node entry equal the
#   stand's contract; the underlay interface follows the cloud (Proxmox eth0,
#   GCP ens4) and the underlay IP is the public address each node is reached on.
# Method: Plan with mock providers and compare the key sets with the stand's
#   outputs.tf literally (toset: a sorted list never equals a tuple literal).
run "mesh_contract" {
  command = plan

  assert {
    condition     = toset(keys(output.mesh)) == toset(["interface", "mtu", "wg_port_block", "subnet", "hub_ip", "nodes"])
    error_message = "output.mesh must have exactly the stand's keys: interface, mtu, wg_port_block, subnet, hub_ip, nodes"
  }

  assert {
    condition     = toset(keys(output.mesh.nodes.hub)) == toset(["address", "underlay_ip", "underlay_interface"])
    error_message = "every output.mesh.nodes entry must have exactly address, underlay_ip, underlay_interface"
  }

  assert {
    condition     = alltrue([for k, n in output.mesh.nodes : toset(keys(n)) == toset(["address", "underlay_ip", "underlay_interface"])])
    error_message = "every node entry must keep the stand contract"
  }

  assert {
    condition     = output.mesh.interface == "mesh0" && output.mesh.mtu == 1400 && output.mesh.wg_port_block == [52000, 52255] && output.mesh.subnet == "10.200.0.0/24"
    error_message = "mesh defaults must be the stand's: mesh0, 1400 (underlay_mtu 1460 - 60), the block [52000, 52255], and the configured subnet"
  }

  assert {
    condition     = output.mesh.nodes.hub.underlay_interface == "eth0" && output.mesh.nodes.pt.underlay_interface == "ens4" && output.mesh.nodes.de.underlay_interface == "ens4"
    error_message = "underlay interface must follow the cloud: Proxmox eth0, GCP ens4"
  }

  assert {
    condition     = output.mesh.nodes.hub.underlay_ip == var.proxmox.hub.address && output.mesh.nodes.pt.underlay_ip == module.gcp_edges["pt"].public_ipv4
    error_message = "underlay_ip must be the public address each node is reached on"
  }
}

# Validates: the mesh MTU is host_mesh.underlay_mtu minus WireGuard's 60 bytes.
# Code: mesh.tf::local.mesh.mtu.
# Assertion: a YC-only site with underlay_mtu 1480 gets mesh.mtu 1420.
# Method: Plan with one yc edge and a lowered underlay_mtu.
run "mesh_mtu_follows_the_underlay" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.200.0.10"
      subnet           = "10.200.0.0/24"
      underlay_mtu     = 1480
      key_dir          = "/tmp/mini-site-tests-mesh"
    }
    edges = {
      ya = {
        cloud        = "yc"
        fqdn_prefix  = "ya"
        mesh_address = "10.200.0.13"
        yc = {
          zone      = "ru-central1-d"
          subnet_id = "b1gfixturesubnet"
          cores     = 2
          memory_gb = 4
        }
      }
    }
  }

  assert {
    condition     = output.mesh.mtu == 1420
    error_message = "mesh.mtu must be underlay_mtu - 60 (1420), got ${output.mesh.mtu}"
  }
}

# Validates: the hub FQDN and the hub public address are in the hub's k3s
#   tls-san, so the API is reachable by name and by public address; the hub
#   advertises its mesh address and runs no CNI of its own (garuda installs
#   Kube-OVN).
# Code: mesh.tf::local.hub_config, local.k3s_config (consumed by module.k3s_hub, module.k3s_agent).
# Assertion: tls-san = [hub FQDN, hub public address, hub mesh address];
#   advertise-address = hub mesh address; flannel-backend none;
#   disable-network-policy true; every node is named after its key and uses
#   its mesh address as node-ip; server-only keys stay on the hub.
# Method: Plan with mock providers; the config is exposed by the testing-only
#   output test_k3s_config.
run "hub_k3s_config" {
  command = plan

  assert {
    condition     = toset(output.test_k3s_config.hub["tls-san"]) == toset(["${var.hub_fqdn_prefix}.${var.base_domain}", var.proxmox.hub.address, "10.200.0.10"])
    error_message = "the hub must serve the API on its FQDN, its public address and its mesh address"
  }

  assert {
    condition     = output.test_k3s_config.hub["advertise-address"] == "10.200.0.10" && output.test_k3s_config.hub["flannel-backend"] == "none" && output.test_k3s_config.hub["disable-network-policy"] == true
    error_message = "the hub must advertise its mesh address and run no CNI (garuda installs Kube-OVN)"
  }

  assert {
    condition     = alltrue([for name, cfg in output.test_k3s_config : cfg["node-name"] == name && cfg["node-ip"] == output.mesh.nodes[name].address])
    error_message = "every node must be named after its key and use its mesh address as node-ip"
  }

  assert {
    condition     = alltrue([for k in ["pt", "de"] : !contains(keys(output.test_k3s_config[k]), "advertise-address") && !contains(keys(output.test_k3s_config[k]), "tls-san")])
    error_message = "server-only keys belong to the hub alone"
  }
}

# Validates: the managed node firewall trusts the mesh subnet as node source
#   and the Kube-OVN join CIDR beside the configured cluster CIDRs; every node
#   needs ip_forward (transit) and no host-wide reverse-path filter (OSPF over
#   the links), and no #228 socket buffer defaults any more; the host step keeps
#   the mini-site mechanics (ubuntu bootstrap user, managed firewall).
# Code: k3s.tf::local.k3s_host_vars (vars of module.k3s_host).
# Assertion: node_trusted_cidrs == [host_mesh.subnet]; cluster_cidrs ==
#   var.cluster_cidrs + 100.64.0.0/16; sysctls exactly ip_forward = "1" and
#   all.rp_filter = "0" on every node.
# Method: Plan with mock providers; the vars are exposed verbatim by the
#   testing-only output test_k3s_host_vars.
run "host_step_firewall_trusts_mesh" {
  command = plan

  assert {
    condition     = alltrue([for name, v in output.test_k3s_host_vars : v.node_trusted_cidrs == [var.host_mesh.subnet]])
    error_message = "every node's managed firewall must trust the mesh subnet as peer nodes"
  }

  assert {
    condition     = alltrue([for name, v in output.test_k3s_host_vars : toset(v.cluster_cidrs) == toset(concat(var.cluster_cidrs, ["100.64.0.0/16"]))])
    error_message = "every node must trust the configured cluster CIDRs plus the Kube-OVN join CIDR 100.64.0.0/16"
  }

  assert {
    condition = toset(keys(output.test_k3s_host_vars)) == toset(keys(output.mesh.nodes)) && alltrue([
      for name, v in output.test_k3s_host_vars : v.sysctls == {
        "net.ipv4.ip_forward"         = "1"
        "net.ipv4.conf.all.rp_filter" = "0"
      }
    ])
    error_message = "every mesh node must get exactly ip_forward = 1 and all.rp_filter = 0 (transit and OSPF over the links), no #228 socket buffer defaults"
  }

  assert {
    condition     = alltrue([for name, v in output.test_k3s_host_vars : v.bootstrap_user == "ubuntu" && v.firewall_mode == "managed"])
    error_message = "the host step must keep the mini-site mechanics: bootstrap_user ubuntu, managed firewall"
  }
}

# Validates: an edge without a mesh address is refused at plan time — every
#   node needs an explicit address on the mesh (none is derived).
# Code: variables.tf::var.edges validation (mesh_address).
# Assertion: plan fails on var.edges.
# Method: Plan with one edge lacking mesh_address; expect_failures.
run "edge_requires_mesh_address" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

# Validates: a mesh address outside the mesh subnet is refused at plan time on
#   the edges and on the hub (the agent would never reach the hub's API).
# Code: variables.tf::var.edges validation, var.host_mesh validation.
# Assertion: plan fails on var.edges for an edge, on var.host_mesh for the hub.
# Method: Two plans with expect_failures.
run "mesh_address_inside_subnet" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.201.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "hub_mesh_address_inside_subnet" {
  command = plan

  variables {
    host_mesh = {
      hub_mesh_address = "10.201.0.10"
      subnet           = "10.200.0.0/24"
      key_dir          = "/tmp/mini-site-tests-mesh"
      underlay_mtu     = 1460
    }
  }

  expect_failures = [
    var.host_mesh,
  ]
}

# Validates: two nodes on the same mesh address are refused at plan time, both
#   among edges and between an edge and the hub.
# Code: variables.tf::var.edges validation (cross-checked with var.host_mesh).
# Assertion: plan fails on var.edges for a duplicate edge address and for an
#   edge address equal to the hub's.
# Method: Two plans with expect_failures.
run "mesh_addresses_unique" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
      de = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "europe-west3"
        zone         = "europe-west3-a"
        fqdn_prefix  = "de"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "edge_mesh_address_differs_from_hub" {
  command = plan

  variables {
    edges = {
      pt = {
        machine_type = "e2-small"
        boot_disk_gb = 20
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.10"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

# Validates: an edge key is the node's k3s name and must satisfy the rule
#   garuda/ applies to its own edges map (a DNS-1123 label), narrowed by the
#   host mesh: the link to a node is wg-<key>, at most 15 characters, so a key
#   matches ^[a-z][a-z0-9]{0,11}$.
# Code: variables.tf::var.edges validation (key form).
# Assertion: plan fails on var.edges for an upper-case key, for a key with a
#   dot and for a 13-character key; a 12-character key plans.
# Method: Four plans with one edge key each.
run "edge_key_is_a_dns1123_label" {
  command = plan

  variables {
    edges = {
      PT = {
        machine_type = "e2-small"
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "edge_key_has_no_dot" {
  command = plan

  variables {
    edges = {
      "pt.example" = {
        machine_type = "e2-small"
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "edge_key_at_most_12_characters" {
  command = plan

  variables {
    # 13 characters: one over the limit.
    edges = {
      "aaaaaaaaaaaaa" = {
        machine_type = "e2-small"
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  expect_failures = [
    var.edges,
  ]
}

run "edge_key_12_characters_is_accepted" {
  command = plan

  variables {
    # 12 characters: wg-<key> is 15, the interface name limit exactly.
    edges = {
      "edge01234567" = {
        machine_type = "e2-small"
        region       = "us-central1"
        zone         = "us-central1-a"
        fqdn_prefix  = "pt"
        mesh_address = "10.200.0.11"
      }
    }
  }

  assert {
    condition     = contains(keys(output.mesh.nodes), "edge01234567")
    error_message = "a 12-character edge key must plan and be a mesh node"
  }
}
