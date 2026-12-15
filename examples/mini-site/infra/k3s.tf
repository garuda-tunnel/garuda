# k3s on the hub and both GCP edges via infra.k3s (controller-side
# Ansible over SSH; replaces the old k3s_cloud_init user-data). Each node is
# a single-member cluster (node_type = "initial"). The Proxmox client is not
# a cluster node and is not bootstrapped.

locals {
  # renovate: datasource=gitlab-tags depName=garuda/k3s-bootstrap
  k3s_collection = { source = "git+${var.sources_prefix}/k3s-bootstrap.git", ref = "v1.0.0" }

  # Every host the controller SSHes to: the bootstrapped nodes plus the
  # (not bootstrapped) idle test client, so its host key is verified too.
  keyscan_targets = merge(
    {
      hub = {
        host            = var.proxmox.hub.address
        host_generation = proxmox_virtual_environment_vm.hub.id
      }
      client = {
        host            = var.proxmox.client.address
        host_generation = proxmox_virtual_environment_vm.client.id
      }
    },
    {
      for k, m in module.gcp_edges : k => {
        host            = m.public_ipv4
        host_generation = m.instance_id
      }
    },
  )

  k3s_nodes = {
    for k, v in local.keyscan_targets : k => merge(v, {
      # The Proxmox cloud image ships no guest agent; bootstrap installs it.
      extra_packages = k == "hub" ? ["qemu-guest-agent"] : []
    }) if k != "client"
  }
  k3s_hosts = {
    for name, node in local.k3s_nodes : name => {
      address              = node.host
      user                 = "garuda"
      ssh_private_key_file = abspath(pathexpand(var.ssh_private_key_file))
    }
  }
}

# Trust-on-first-use host keys: after each host exists, ssh-keyscan it into
# the stand known_hosts file (dedup by exact first-field host match).
#
# ansible-role verifies host keys by default — it has no
# known_hosts input. The scanned file takes effect through the operator
# environment: export
#   ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=<absolute known_hosts_file>"
# (plus keepalives as desired), exactly like the local stand's ./stand
# wrapper. The operator's terragrunt wrapper wires this.
resource "terraform_data" "known_hosts" {
  for_each = local.keyscan_targets

  # generation = VM id / instance id: a replaced host is re-scanned. host is
  # included so a replaced static address re-keys too.
  triggers_replace = [each.value.host, each.value.host_generation]

  provisioner "local-exec" {
    environment = {
      KH_HOST = each.value.host
      KH_ROLE = each.key
      KH_FILE = abspath(pathexpand(var.known_hosts_file))
    }

    command = <<-EOT
      set -eu
      for tool in ssh-keyscan flock; do
        command -v "$tool" >/dev/null 2>&1 || {
          echo "$tool not found on the controller (see infra README prerequisites)" >&2
          exit 1
        }
      done
      scan="$(mktemp)"
      ok=""
      # Bounded retry: 19 x (10s keyscan timeout + 5s sleep) < 5 min, then fail
      # with a clear message instead of hanging (wrong gateway/prefix symptom).
      i=0
      while [ "$i" -lt 19 ]; do
        if ssh-keyscan -T 10 -p 22 "$KH_HOST" > "$scan" 2>/dev/null && [ -s "$scan" ]; then
          ok=1
          break
        fi
        i=$((i + 1))
        sleep 5
      done
      if [ -z "$ok" ]; then
        echo "host $KH_ROLE ($KH_HOST) unreachable on 22: check gateway/prefix" >&2
        rm -f "$scan"
        exit 1
      fi
      touch "$KH_FILE"
      # shortcut: per-host whole-file rewrite under flock; per-host merge only if scans ever contend beyond apply time
      (
        flock 9
        awk -v h="$KH_HOST" '$1 != h' "$KH_FILE" > "$KH_FILE.tmp"
        cat "$scan" >> "$KH_FILE.tmp"
        mv "$KH_FILE.tmp" "$KH_FILE"
      ) 9>>"$KH_FILE.lock"
      rm -f "$scan"
    EOT
  }
}

module "k3s_host" {
  for_each = local.k3s_nodes
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source     = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  depends_on = [terraform_data.known_hosts]

  collection = local.k3s_collection
  playbook   = "infra.k3s.host"
  hosts      = { (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = each.value.host_generation
  vars = {
    node_type         = "initial"
    bootstrap_user    = "ubuntu"
    authorized_keys   = [local.stand_public_key]
    firewall_mode     = "managed"
    cluster_cidrs     = var.cluster_cidrs
    api_trusted_cidrs = var.api_trusted_cidrs
    extra_packages    = each.value.extra_packages
  }
}

module "k3s" {
  for_each = local.k3s_nodes
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source     = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  depends_on = [module.k3s_host]

  collection = local.k3s_collection
  playbook   = "infra.k3s.k3s"
  hosts      = { (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = each.value.host_generation
  vars = {
    node_type   = "initial"
    k3s_version = var.k3s_version
    # The WireGuard/FRR pods set these pod-scope sysctls; kubelet flags them
    # unsafe unless allow-listed at install time (the same set the retired
    # k3s_cloud_init module seeded). infra.k3s adds tls-san 127.0.0.1.
    # flannel-backend states the collection default explicitly: each node is a
    # single-member cluster, so switching a node installed by k3s-bootstrap
    # v0.3.x (vxlan) is safe, and v0.4.0 refuses that switch unless asked for.
    k3s_config = {
      "kubelet-arg"     = ["allowed-unsafe-sysctls=net.ipv4.ip_forward,net.ipv4.conf.all.src_valid_mark,net.ipv4.conf.all.rp_filter"]
      "flannel-backend" = "wireguard-native"
    }
  }
}
