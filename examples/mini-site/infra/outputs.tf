# Hub SSH connection bundle (single object). Key path only — key content
# never leaves the caller (C7); user is the k3s-bootstrap admin.
output "connection_data_hub" {
  description = "SSH connection bundle for the hub host (user garuda, stand key by path)."
  sensitive   = true
  value = {
    host                 = var.proxmox.hub.address
    user                 = "garuda"
    connection           = "ssh"
    network_os           = "linux"
    password             = null
    ssh_private_key_file = var.ssh_private_key_file
    ssh_private_key      = null
    instance_token       = proxmox_virtual_environment_vm.hub.id
  }
}

# Edge SSH connection bundles (map keyed by edge slug: pt, de, ya, …; GCP and
# YC edges alike), brought to the same key-path-only shape (the modules would
# otherwise expose their generated key; with ssh_public_key set it is null
# already).
output "connection_data_edges" {
  description = "Per-edge SSH connection bundles (keyed by edge slug, user garuda, stand key by path)."
  sensitive   = true
  value = {
    for k, m in local.edge_modules : k => merge(m.connection_data, {
      user                 = "garuda"
      ssh_private_key_file = var.ssh_private_key_file
      ssh_private_key      = null
    })
  }
}

# Test-client VM connection bundle. The client is not bootstrapped, so the
# cloud-init user is the only login. Null without a client VM.
output "connection_data_client" {
  description = "SSH connection bundle for the Proxmox test-client VM (user ubuntu, stand key by path), or null when proxmox.client is not set."
  sensitive   = true
  value = var.proxmox.client == null ? null : {
    host                 = var.proxmox.client.address
    user                 = "ubuntu"
    connection           = "ssh"
    network_os           = "linux"
    password             = null
    ssh_private_key_file = var.ssh_private_key_file
    ssh_private_key      = null
    instance_token       = proxmox_virtual_environment_vm.client[0].id
  }
}

# Cloudflare record for the hub host (used by garuda/ as WG endpoint host).
output "cloudflare_hub" {
  description = "Cloudflare record for hub (FQDN used as WG endpoint host)."
  value = {
    zone_id     = data.cloudflare_zone.main.id
    record_name = cloudflare_record.hub.hostname
  }
}

# Cloudflare records for edges (keyed by edge slug).
output "cloudflare_edges" {
  description = "Cloudflare records for edge hosts (keyed by edge slug)."
  value = {
    for k, r in cloudflare_record.edges : k => {
      zone_id     = data.cloudflare_zone.main.id
      record_name = r.hostname
    }
  }
}

# Firezone portal record (firezone_fqdn): CNAME to the hub record. Null when
# the portal runs on the hub record (firezone_fqdn unset or equal to the hub
# FQDN).
output "cloudflare_portal" {
  description = "Cloudflare record of the Firezone portal ({zone_id, record_name}), or null when the portal is served on the hub record."
  value = var.firezone_fqdn == null || length(cloudflare_record.portal) == 0 ? null : {
    zone_id     = data.cloudflare_zone.main.id
    record_name = cloudflare_record.portal[0].hostname
  }
}

# RouterOS handles pulled from variables (not Terraform-managed ingress).
# Kept here so garuda/ consumes one "infra facts" surface via dependency;
# null when routeros_enabled is false.
output "routeros" {
  description = "RouterOS connection handles."
  value       = var.routeros_enabled ? var.routeros : null
}

# The WireGuard + OSPF host mesh the one k3s cluster runs on — the same contract as
# examples/local-stand/infra output "mesh": mini-site/garuda checks its
# one_cluster against it (infra_mesh) and the e2e suite uses the same values.
output "mesh" {
  description = "The host mesh the k3s cluster runs on: {interface, mtu, wg_port_block = [first, last] (UDP), subnet, hub_ip, nodes = {<name> = {address, underlay_ip, underlay_interface}}}."
  value       = local.mesh
}

# --- Testing-only outputs ------------------------------------------------
# Expose the wiring of the runner modules (they have no outputs of their own)
# so terraform tests can assert the contracts above without reaching into
# module call inputs, which OpenTofu tests cannot reference.
output "test_k3s_bootstrap_nodes" {
  description = "Internal: per-node bootstrap wiring (host, host_generation, node_type, extra_packages). Testing use only."
  value       = local.k3s_nodes
}

output "test_k3s_host_vars" {
  description = "Internal: host-step vars per node, exactly as passed to module.k3s_host. Testing use only."
  value       = local.k3s_host_vars
}

output "test_mesh_links" {
  description = "Internal: host mesh links per node, exactly as passed to module.wgmesh. Testing use only."
  value       = local.mesh_links
}

output "test_edge_ingress_ports" {
  description = "Internal: internet ingress per edge, exactly as passed to the compute modules. Testing use only."
  value       = local.edge_ingress_ports
}

output "test_mesh_key_files" {
  description = "Internal: file_permission of every controller key file. Testing use only."
  value       = merge({ for k, f in local_sensitive_file.mesh_key : k => f.file_permission }, { ospf = local_sensitive_file.ospf_key.file_permission })
}

output "test_k3s_config" {
  description = "Internal: k3s config.yaml keys per node. Testing use only."
  value       = local.k3s_config
}

output "test_k3s_data_disk" {
  description = "Internal: per-host data disk step wiring (hosts, generation, vars), exactly as passed to module.k3s_data_disk. Testing use only."
  value = {
    for name, step in local.k3s_data_disk : name => {
      hosts      = { (name) = local.k3s_hosts[name] }
      generation = step.host_generation
      vars       = step.vars
    }
  }
}
