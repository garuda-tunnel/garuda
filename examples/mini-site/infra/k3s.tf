# Hosts of the one k3s cluster: the Proxmox hub and the cloud edges (GCP or
# Yandex Cloud), prepared by infra.k3s.host over SSH (controller-side Ansible).
# The mesh (mesh.tf) and k3s itself follow in their own modules. The Proxmox
# client is not a cluster node and is not bootstrapped.

locals {
  # renovate: datasource=gitlab-tags depName=garuda/k3s-bootstrap
  k3s_collection = { source = "git+${var.sources_prefix}/k3s-bootstrap.git", ref = "v1.0.2" }

  # Edges by cloud: each cloud's resources and module take only its own.
  gcp_edges = { for k, e in var.edges : k => e if e.cloud == "gcp" }
  yc_edges  = { for k, e in var.edges : k => e if e.cloud == "yc" }

  # Every edge module by slug, whatever its cloud.
  edge_modules = merge(
    { for k, m in module.gcp_edges : k => m },
    { for k, m in module.yc_edges : k => m },
  )

  # Public IPv4 of every edge: reached by SSH (keyscan), published in DNS and
  # peered on the mesh.
  edge_public_ipv4 = { for k, m in local.edge_modules : k => m.public_ipv4 }

  # Every host the controller SSHes to: the cluster nodes plus the (not
  # bootstrapped) idle test client, so its host key is verified too. The
  # client entry exists only with a client VM (proxmox.client).
  keyscan_targets = merge(
    {
      hub = {
        host            = var.proxmox.hub.address
        host_generation = proxmox_virtual_environment_vm.hub.id
      }
    },
    var.proxmox.client == null ? {} : {
      client = {
        host            = var.proxmox.client.address
        host_generation = proxmox_virtual_environment_vm.client[0].id
      }
    },
    {
      for k, ip in local.edge_public_ipv4 : k => {
        host            = ip
        host_generation = local.edge_modules[k].instance_id
      }
    },
  )

  # The cluster nodes: the hub is the k3s server (initial), every edge an agent.
  # The test client (when present) is not a node.
  k3s_nodes = {
    for k, v in local.keyscan_targets : k => merge(v, {
      node_type = k == "hub" ? "initial" : "agent"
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

  # Operator keys reach every bootstrapped node for user garuda (the
  # username: prefix is the cloud metadata form; the access role adds to the
  # admin user). The role never removes keys.
  operator_authorized_keys = [for k in var.operator_ssh_keys : trimspace(replace(k, "/^[^:]+:/", ""))]

  # Host-step vars shared by every node; node_type and extra_packages are
  # merged per node.
  k3s_host_common = {
    bootstrap_user  = "ubuntu"
    authorized_keys = concat([local.stand_public_key], local.operator_authorized_keys)
    firewall_mode   = "managed"
    # 100.64.0.0/16 is the Kube-OVN join CIDR: node-to-pod traffic arrives from
    # the ovn0 interface of that range, so the managed firewall must trust it.
    cluster_cidrs = concat(var.cluster_cidrs, ["100.64.0.0/16"])
    # The mesh carries the agents' API traffic to the hub; in the collection's
    # firewall node trust implies API/etcd trust.
    node_trusted_cidrs = [var.host_mesh.subnet]
    api_trusted_cidrs  = var.api_trusted_cidrs
    # The host mesh forwards cluster traffic between the nodes (transit), and
    # OSPF neighbours arrive on links without a route back yet: no host-wide
    # reverse-path filter (the collection relaxes its own links).
    sysctls = {
      "net.ipv4.ip_forward"         = "1"
      "net.ipv4.conf.all.rp_filter" = "0"
    }
  }
  k3s_host_vars = {
    for name, node in local.k3s_nodes : name => merge(local.k3s_host_common, {
      node_type      = node.node_type
      extra_packages = node.extra_packages
    })
  }

  # The hub's data disk (proxmox.hub.data_disk_gb), formatted and mounted at
  # the collection default /var/lib/rancher/k3s by infra.k3s.data_disk. The
  # device is the by-id path of the disk serial: a virtio device name (vdb)
  # depends on enumeration order. Empty without the input: no step, no module.
  k3s_data_disk = var.proxmox.hub.data_disk_gb == null ? {} : {
    hub = {
      host_generation = local.k3s_nodes.hub.host_generation
      vars            = { data_disk_device = "/dev/disk/by-id/virtio-garuda-data" }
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
  # The host step's preflight and firewall roles take the node type too.
  vars = local.k3s_host_vars[each.key]
}

# The hub's data disk: infra.k3s.data_disk after the host step and before the
# mesh and k3s (the collection's order): the role refuses a non-empty unmounted
# /var/lib/rancher/k3s, so it must run before k3s writes anything there. The
# mount point and filesystem type are the collection defaults.
module "k3s_data_disk" {
  # renovate: datasource=gitlab-tags depName=garuda/ansible-role
  source     = "git::${var.sources_prefix}/ansible-role.git?ref=v1.0.1"
  for_each   = local.k3s_data_disk
  depends_on = [module.k3s_host]

  collection = local.k3s_collection
  playbook   = "infra.k3s.data_disk"
  hosts      = { (each.key) = local.k3s_hosts[each.key] }
  limit      = [each.key]
  generation = each.value.host_generation
  vars       = each.value.vars
}
