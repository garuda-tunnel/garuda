# --- environment ---
variable "env_slug" {
  description = "Short identifier for this environment (e.g. mini-site). Used as a prefix in resource names."
  type        = string
}

# --- Component sources (public GitHub by default; a private GitLab selects it) ---
variable "sources_prefix" {
  description = <<-EOT
    Git host base URL (no trailing slash) prepended to the garuda component
    module source, `git::<sources_prefix>/k3s-bootstrap.git?ref=vX.Y.Z`. Pass
    the same value to the garuda unit (`oci_prefix` is not used here: this unit
    installs no chart). Re-run `tofu init` after switching and use the same
    value for init, plan, test and apply.
  EOT
  type        = string
  default     = "https://github.com/garuda-tunnel"

  validation {
    condition = (
      var.sources_prefix != "" &&
      !endswith(var.sources_prefix, "/")
    )
    error_message = "sources_prefix must be a non-empty base URL without a trailing slash, e.g. https://github.com/garuda-tunnel."
  }
}

# --- Proxmox VE (hub and client VMs) ---
variable "proxmox" {
  description = <<EOT
Proxmox VE node, pool, storage, network and per-VM sizing for the hub and
the optional test client VM. Both cpu_type inputs default to "host" because
these VMs are pinned to their node and qemu64 lacks instructions required by
current runtime images. Changing cpu_type reboots the VM in place once through
the provider's default reboot_after_update behavior. The provider API token
comes from the PROXMOX_VE_API_TOKEN environment variable.
EOT
  type = object({
    endpoint      = string
    node_name     = string
    pool_id       = string
    datastore_id  = string
    bridge        = string
    image_file_id = string
    gateway       = string
    dns_servers   = list(string)
    hub = object({
      address   = string
      cores     = number
      cpu_type  = optional(string, "host")
      memory_mb = number
      disk_gb   = number
      # Optional second disk (virtio1, serial garuda-data, included in the
      # Proxmox backup) for the k3s data directory, i.e. the CNPG database.
      data_disk_gb = optional(number)
      # Proxmox protection flag: refuses remove-VM and remove-disk on the hub.
      # Required (true) with data_disk_gb, see the validation below. A
      # replacing or destroying apply first hard-stops the hub (stop_on_destroy)
      # and then fails on the protected VM: the service stays down until
      # `qm start`; clear the flag in the Proxmox UI to recover.
      protection = optional(bool, false)
    })
    # Test client VM (optional): an idle, egress-only VM that is not
    # bootstrapped with k3s. Null (default) provisions no client: a
    # production site does not need one.
    client = optional(object({
      address   = string
      cores     = number
      cpu_type  = optional(string, "host")
      memory_mb = number
      disk_gb   = number
    }))
  })

  validation {
    condition     = can(cidrnetmask("${var.proxmox.gateway}/32"))
    error_message = "proxmox.gateway must be an IPv4 address."
  }

  validation {
    condition     = var.proxmox.hub.data_disk_gb == null || (var.proxmox.hub.data_disk_gb >= 1 && floor(var.proxmox.hub.data_disk_gb) == var.proxmox.hub.data_disk_gb)
    error_message = "proxmox.hub.data_disk_gb must be null or a whole number of gigabytes of at least 1."
  }

  # The data disk is a disk of the hub VM: a plan that replaces the VM, a
  # destroy, or unsetting data_disk_gb deletes it (the provider default
  # delete_unreferenced_disks_on_destroy = true), and the data disk role then
  # formats the fresh empty disk. Protection makes Proxmox refuse the removal,
  # so such an apply fails instead of deleting the database — but only after
  # vmDelete stopped the hub (stop_on_destroy = true): the hub stays off until
  # `qm start`. Never apply such a plan; it is not a safety net to rely on.
  validation {
    condition     = var.proxmox.hub.data_disk_gb == null || var.proxmox.hub.protection
    error_message = "proxmox.hub.protection must be true when proxmox.hub.data_disk_gb is set: without it a hub replacement or destroy deletes the data disk (the database); recovery is only the Proxmox backup."
  }

  validation {
    condition     = can(cidrnetmask("${var.proxmox.hub.address}/32")) && (var.proxmox.client == null || can(cidrnetmask("${var.proxmox.client.address}/32")))
    error_message = "proxmox.hub.address and proxmox.client.address must be IPv4 addresses."
  }

  validation {
    condition     = length(var.proxmox.dns_servers) > 0
    error_message = "proxmox.dns_servers must not be empty (cloud-init static IP config needs explicit resolvers)."
  }
}

# --- GCP (public handle) ---
variable "gcp" {
  description = "Google Cloud project handle. Per-VM region/zone live on host objects."
  type = object({
    project_id = string
  })
}

variable "gcp_image" {
  description = "Boot image (family or full path) for the GCP edge VMs. Default is Ubuntu 26.04 LTS: infra.k3s (k3s-bootstrap v1.0.1) preflight asserts 26.04, while the gcp_compute_host default is 24.04."
  type        = string
  default     = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2604-lts-amd64"

  validation {
    condition     = trimspace(var.gcp_image) != ""
    error_message = "gcp_image must not be blank."
  }
}

# --- GCP service-account credentials (SOPS secret) ---
variable "gcp_credentials_json" {
  type      = string
  sensitive = true
}

# --- Yandex Cloud (public handle; required only with a yc edge) ---
variable "yc" {
  description = "Yandex Cloud folder handle. Required when any edges[*].cloud is \"yc\"; may be null for a GCP-only site. Per-VM zone/subnet live on the edge objects."
  type = object({
    folder_id = string
  })
  default  = null
  nullable = true

  validation {
    condition     = var.yc == null || trimspace(var.yc.folder_id) != ""
    error_message = "yc.folder_id must not be blank."
  }

  validation {
    condition     = var.yc != null || !contains([for e in values(var.edges) : e.cloud], "yc")
    error_message = "yc (folder_id) must be set when any edge has cloud = \"yc\"."
  }
}

variable "yc_service_account_key_json" {
  description = "Yandex Cloud service account key file (JSON content, SOPS secret). Required when any edges[*].cloud is \"yc\": the yandex provider takes it as service_account_key_file."
  type        = string
  sensitive   = true
  default     = null
  nullable    = true

  validation {
    condition     = var.yc_service_account_key_json == null || trimspace(var.yc_service_account_key_json) != ""
    error_message = "yc_service_account_key_json must not be blank."
  }

  validation {
    condition     = var.yc_service_account_key_json != null || !contains([for e in values(var.edges) : e.cloud], "yc")
    error_message = "yc_service_account_key_json must be set when any edge has cloud = \"yc\"."
  }
}

variable "yc_image_family" {
  description = "Boot image family for the YC edge VMs. Default is Ubuntu 26.04 LTS oslogin: k3s-bootstrap preflight asserts 26.04, and only *-oslogin families ship the guest agent that syncs metadata ssh-keys."
  type        = string
  default     = "ubuntu-2604-lts-oslogin"

  validation {
    condition     = can(regex("oslogin", var.yc_image_family))
    error_message = "yc_image_family must be an *-oslogin family (yandex-cloud-guest-agent ships only there; SSH key sync requires the agent)."
  }
}

# --- Cloudflare (public handle) ---
variable "cloudflare" {
  description = "Cloudflare zone handle."
  type = object({
    zone_name = string
  })
}

# --- Cloudflare API token (SOPS secret) ---
variable "cloudflare_api_token" {
  type      = string
  sensitive = true
}

# --- RouterOS connection (pre-existing physical device) ---
variable "routeros_enabled" {
  description = "Manage the RouterOS bootstrap resources. Set false for stands without RouterOS; the routeros inputs may then be null."
  type        = bool
  default     = true
}

variable "routeros" {
  description = "RouterOS connection handles used for infra bootstrap and provider setup. Required when routeros_enabled."
  type = object({
    hostname         = string
    management_host  = string
    user             = string
    uplink_interface = string
  })
  default  = null
  nullable = true

  validation {
    condition     = !var.routeros_enabled || var.routeros != null
    error_message = "routeros must be set when routeros_enabled is true."
  }
}

# --- RouterOS password (SOPS secret) ---
variable "routeros_password" {
  description = "RouterOS API password. Required when routeros_enabled."
  type        = string
  sensitive   = true
  default     = null
  nullable    = true

  validation {
    condition     = !var.routeros_enabled || var.routeros_password != null
    error_message = "routeros_password must be set when routeros_enabled is true."
  }
}

# --- Stand SSH key (path only; the private key never enters state) ---
variable "ssh_public_key_file" {
  description = "Path to the stand SSH public key. Seeded on every VM (Proxmox cloud-init user_account, GCP metadata, k3s-bootstrap authorized_keys)."
  type        = string

  validation {
    condition     = trimspace(var.ssh_public_key_file) != ""
    error_message = "ssh_public_key_file must not be blank."
  }
}

variable "ssh_private_key_file" {
  description = "Path to the stand SSH private key matching ssh_public_key_file. Referenced by path only; this root never reads its content."
  type        = string

  validation {
    condition     = trimspace(var.ssh_private_key_file) != ""
    error_message = "ssh_private_key_file must not be blank."
  }
}

variable "known_hosts_file" {
  description = <<EOT
Absolute path to the stand known_hosts file, appended by the ssh-keyscan
step after each VM is created (trust-on-first-use). Must be absolute (a
leading ~ is expanded) because it is also consumed outside this module:
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=<this path>" so that
k3s-bootstrap's StrictHostKeyChecking=yes verifies against the scanned
keys — see the README.

The keyscan reruns only when a host or its generation changes — not when
this path moves. Keep the path stable; if you move it, repopulate the new
file by replacing the scan resources explicitly, e.g.
terragrunt apply -replace='terraform_data.known_hosts["hub"]' (client and
each edge slug likewise).
EOT
  type        = string

  validation {
    condition     = trimspace(var.known_hosts_file) != ""
    error_message = "known_hosts_file must not be blank."
  }

  validation {
    condition     = can(regex("^/", pathexpand(var.known_hosts_file)))
    error_message = "known_hosts_file must resolve to an absolute path (~/... is expanded; bare relative paths are rejected)."
  }
}

# --- k3s (installed by k3s-bootstrap, not cloud-init): one cluster ---
variable "k3s_version" {
  description = "Exact k3s version pin passed to every node of the cluster (the hub and every edge)."
  type        = string

  validation {
    condition     = can(regex("^v\\d+\\.\\d+\\.\\d+\\+k3s\\d+$", var.k3s_version))
    error_message = "k3s_version must be an exact pin matching ^v\\d+\\.\\d+\\.\\d+\\+k3s\\d+$, for example v1.33.0+k3s1."
  }
}

variable "cluster_cidrs" {
  description = "Pod and service network CIDRs of the cluster (k3s defaults 10.42.0.0/16 and 10.43.0.0/16). The managed node firewall trusts these, the Kube-OVN join CIDR 100.64.0.0/16 (added by this unit) and the mesh subnet."
  type        = list(string)

  validation {
    condition     = length(var.cluster_cidrs) > 0 && alltrue([for cidr in var.cluster_cidrs : can(cidrhost(cidr, 0))])
    error_message = "cluster_cidrs must be a non-empty list of valid CIDRs."
  }
}

variable "api_trusted_cidrs" {
  description = "CIDRs allowed to reach the k3s API on every node besides the mesh (for example the stand's backbone and border subnets)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.api_trusted_cidrs : can(cidrhost(cidr, 0))])
    error_message = "Every api_trusted_cidrs entry must be a valid CIDR."
  }
}

# --- Edges map (GCP or Yandex Cloud, keyed by slug: pt, de, ya, …) ---
variable "edges" {
  description = "Map of edge hosts (GCP by default, Yandex Cloud with cloud = \"yc\"): k3s agents of the one cluster. Each entry provides the compute sizing of its cloud and the node's address on the host mesh (mesh_address, required inside host_mesh.subnet)."
  type = map(object({
    # gcp | yc (validated below); selects which cloud builds this edge.
    cloud = optional(string, "gcp")
    # GCP sizing: machine_type, region and zone are required when cloud = "gcp".
    machine_type = optional(string)
    boot_disk_gb = optional(number, 20)
    region       = optional(string)
    zone         = optional(string)
    # YC sizing: required when cloud = "yc". boot_disk_gb is shared.
    yc = optional(object({
      zone          = string
      subnet_id     = string
      cores         = number
      memory_gb     = number
      core_fraction = optional(number, 100)
    }))
    fqdn_prefix = string
    # Required in practice: validated below so a missing address fails the plan
    # naming the field (a missing object attribute would only fail the type).
    mesh_address = optional(string)
  }))

  validation {
    condition     = !contains(keys(var.edges), "hub") && !contains(keys(var.edges), "client")
    error_message = "The edge slugs \"hub\" and \"client\" are reserved by the Proxmox hub/client: k3s.tf merges them after the edges map, so these keys would silently replace the Proxmox entries. Use different slugs."
  }

  validation {
    condition     = !contains(keys(var.edges), "ospf")
    error_message = "The edge slug \"ospf\" is reserved: a node's WireGuard key is written to <key_dir>/<slug>.key, which would be the shared OSPF key file <key_dir>/ospf.key (mesh.tf). Use a different slug."
  }

  validation {
    condition     = alltrue([for e in var.edges : var.host_mesh.underlay_mtu <= lookup(local.underlay_nic_mtu, e.cloud, var.host_mesh.underlay_mtu)])
    error_message = "host_mesh.underlay_mtu (${var.host_mesh.underlay_mtu}) exceeds the NIC MTU of an edge cloud (GCP 1460, YC 1500). Set it to that NIC MTU on purpose: a lower value changes every MTU of the running site, so apply it in a maintenance window (docs/operations/operator-runbook-mtu-mss-clamping.md)."
  }

  # Same rule as garuda's edges map: the key is the node's k3s name.
  validation {
    condition     = alltrue([for key in keys(var.edges) : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", key))])
    error_message = "edge keys must be DNS-1123 labels (they are the k3s node names and become nodeSelector label values kubernetes.io/hostname=<key>)."
  }

  # The host mesh names the link to a node wg-<key>: an interface name has at
  # most 15 characters.
  validation {
    condition     = alltrue([for key in keys(var.edges) : can(regex("^[a-z][a-z0-9]{0,11}$", key))])
    error_message = "edge keys must match ^[a-z][a-z0-9]{0,11}$: every node gets the host mesh link wg-<key>, and an interface name has at most 15 characters."
  }

  validation {
    condition     = alltrue([for e in values(var.edges) : contains(["gcp", "yc"], e.cloud)])
    error_message = "Every edges[*].cloud must be \"gcp\" or \"yc\"."
  }

  validation {
    condition     = alltrue([for e in values(var.edges) : e.cloud != "gcp" || (e.machine_type != null && e.region != null && e.zone != null)])
    error_message = "Every GCP edge (cloud = \"gcp\", the default) must set machine_type, region and zone."
  }

  validation {
    condition     = alltrue([for e in values(var.edges) : e.cloud != "yc" || e.yc != null])
    error_message = "Every YC edge (cloud = \"yc\") must set its yc object: zone, subnet_id, cores, memory_gb."
  }

  validation {
    condition     = alltrue([for e in values(var.edges) : e.mesh_address == null ? false : (can(cidrnetmask("${e.mesh_address}/32")) ? cidrcontains(var.host_mesh.subnet, e.mesh_address) : false)])
    error_message = "Every edges[*].mesh_address is required and must be an IPv4 address inside host_mesh.subnet."
  }

  validation {
    condition     = length(distinct([for e in values(var.edges) : e.mesh_address])) == length(var.edges) && !contains([for e in values(var.edges) : e.mesh_address], var.host_mesh.hub_mesh_address)
    error_message = "edges[*].mesh_address must be unique and differ from host_mesh.hub_mesh_address: every node needs its own address on the mesh."
  }

  # The host mesh ports are wg_base_port + last octet of the peer.
  validation {
    condition     = length(distinct([for a in concat([var.host_mesh.hub_mesh_address], [for e in values(var.edges) : e.mesh_address]) : try(split(".", a)[3], a)])) == length(var.edges) + 1
    error_message = "the last octets of host_mesh.hub_mesh_address and every edges[*].mesh_address must be unique: they select the host mesh ports."
  }
}

# --- Host mesh (WireGuard + OSPF): the network the one k3s cluster runs on ---
variable "host_mesh" {
  description = <<-EOT
    Host mesh every node (hub and edges) joins before k3s; the cluster's node
    IPs are the mesh addresses. hub_mesh_address is the hub's address inside
    subnet (the agents join the API there). Every node pair gets a WireGuard
    link; on node A the link to B listens on wg_base_port + last octet of B,
    so the UDP block [wg_base_port, wg_base_port + 255] is the perimeter
    contract (output mesh.wg_port_block). key_dir is a stable absolute
    controller directory the node keys and the OSPF key are written to
    (0600) from state, for the collection to read.

    underlay_mtu is the site's one MTU input: what the internet path between
    the nodes carries (1500 by default). It must not exceed the NIC MTU of
    any edge cloud (GCP 1460): the plan fails instead of lowering it, because
    a lower value changes every MTU of the site (a maintenance window, see
    docs/operations/operator-runbook-mtu-mss-clamping.md). Every other MTU is
    derived from it
    (output mesh.mtu here, the pod MTU and mtu_policy.site_mtu in
    mini-site/garuda).
  EOT
  type = object({
    hub_mesh_address = string
    subnet           = string
    interface        = optional(string, "mesh0")
    underlay_mtu     = optional(number, 1500)
    wg_base_port     = optional(number, 52000)
    key_dir          = string
  })

  validation {
    condition     = can(cidrnetmask(var.host_mesh.subnet)) && can(cidrnetmask("${var.host_mesh.hub_mesh_address}/32")) && cidrcontains(var.host_mesh.subnet, var.host_mesh.hub_mesh_address)
    error_message = "host_mesh.subnet must be a valid CIDR and hub_mesh_address an IPv4 address inside it."
  }

  # Three 60-byte encapsulations sit below the clients' tunnel MTU (mesh
  # WireGuard, Geneve, the tunnel servers' WireGuard): 1460 keeps it at 1280,
  # the IPv6 minimum; above 1500 the internet path no longer carries it.
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,14}$", var.host_mesh.interface)) && var.host_mesh.underlay_mtu >= 1460 && var.host_mesh.underlay_mtu <= 1500
    error_message = "host_mesh.interface must match ^[a-z][a-z0-9]{0,14}$ and underlay_mtu must be 1460 to 1500 (three 60-byte encapsulations must leave the clients' tunnel MTU at 1280 or more)."
  }

  validation {
    condition     = floor(var.host_mesh.wg_base_port) == var.host_mesh.wg_base_port && var.host_mesh.wg_base_port >= 1024 && var.host_mesh.wg_base_port + 255 <= 65535
    error_message = "host_mesh.wg_base_port must be an integer from 1024 to 65280 (the block [wg_base_port, wg_base_port + 255] must fit)."
  }

  # Firezone's WireGuard listens on the hub at 51620 (mini-site/garuda passes it
  # explicitly and re-checks); the k3s-bootstrap managed firewall accepts the
  # overlay ports 6081 (Geneve) and 8472 (VXLAN) only from node-trusted CIDRs,
  # never from the peers' public addresses the mesh links arrive from.
  validation {
    condition     = alltrue([for port in [51620, 6081, 8472] : port < var.host_mesh.wg_base_port || port > var.host_mesh.wg_base_port + 255])
    error_message = "host_mesh.wg_base_port: the block [wg_base_port, wg_base_port + 255] must not contain 51620 (Firezone's WireGuard on the hub), 6081 or 8472 (overlay ports the node firewall accepts from trusted node CIDRs only)."
  }

  validation {
    condition     = can(regex("^/", pathexpand(var.host_mesh.key_dir)))
    error_message = "host_mesh.key_dir must be an absolute controller path (a fresh terragrunt cache must not recreate the key files)."
  }
}

# --- Operator SSH keys: cloud metadata on the edges, user garuda on every node ---
variable "operator_ssh_keys" {
  type        = list(string)
  description = <<EOT
Operator/extra SSH keys. Each entry MUST be in `username:keytype keydata
[comment]` format (e.g. `operator:ssh-ed25519 AAAA... operator@workstation`).
On every GCP and YC VM the entry goes to cloud metadata as is (GCP
metadata['ssh-keys'], YC metadata ssh-keys through the *-oslogin guest agent):
the cloud guest agent creates that user on first contact and writes the key
into its ~/.ssh/authorized_keys (see modules/gcp_compute_host/README.md and
modules/yc_compute_host/README.md). The key without the `username:` prefix is
also authorized for user `garuda` on every bootstrapped node (the Proxmox hub
and every edge): the host step adds it on the next apply, without recreating
VMs. The Proxmox cloud-init `user_account` is untouched; a key removed here
is not removed from a node.
EOT
  default     = []
}

# --- DNS ---
variable "hub_fqdn_prefix" {
  description = "FQDN prefix for the hub host (prepended to base_domain)."
  type        = string
}

variable "base_domain" {
  description = "Base DNS domain for this topology (e.g. example.net). The hub and edge records live under it; the optional portal record (firezone_fqdn) may be any name inside the Cloudflare zone."
  type        = string
}

# --- Firezone portal name (optional; the same key is read by garuda/) ---
variable "firezone_fqdn" {
  description = <<-EOT
    DNS name the Firezone portal is served on, in the Cloudflare zone
    cloudflare.zone_name (the zone itself or a name below it, never an
    edge FQDN). Null (default) keeps the portal on the hub FQDN
    (hub_fqdn_prefix.base_domain). A name that differs from the hub FQDN is
    created here as an unproxied CNAME to the hub record (TTL 60), so the
    portal can be moved to the hub at cutover by repointing one record.
    Unproxied because WireGuard clients dial this name: Firezone hands them
    the host of EXTERNAL_URL (the portal name) with WIREGUARD_PORT.
  EOT
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.firezone_fqdn == null || can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+$", var.firezone_fqdn)) && length(var.firezone_fqdn) <= 253
    error_message = "firezone_fqdn must be a lowercase DNS name of at least two labels (letters, digits, hyphens; no trailing dot), at most 253 characters. The same rule as garuda/."
  }

  validation {
    # The zone itself is allowed (a portal on the apex): equal, or one or more
    # labels below it.
    condition     = var.firezone_fqdn == null || var.firezone_fqdn == var.cloudflare.zone_name || endswith(var.firezone_fqdn, ".${var.cloudflare.zone_name}")
    error_message = "firezone_fqdn must lie inside the Cloudflare zone cloudflare.zone_name (${var.cloudflare.zone_name}): this unit owns no records outside it."
  }

  validation {
    # The hub FQDN plans no record (the hub A record serves the portal); an
    # edge FQDN is an A record this unit owns, so a portal CNAME of that name
    # would collide with it at apply.
    condition     = var.firezone_fqdn == null || !contains([for e in values(var.edges) : "${e.fqdn_prefix}.${var.base_domain}"], var.firezone_fqdn)
    error_message = "firezone_fqdn must not be an edge FQDN (<edges[*].fqdn_prefix>.<base_domain>): that name is the edge's own A record."
  }
}
