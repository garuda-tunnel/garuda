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
client VMs. The provider API token is never a variable: it comes from the
PROXMOX_VE_API_TOKEN environment variable.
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
      memory_mb = number
      disk_gb   = number
    })
    client = object({
      address   = string
      cores     = number
      memory_mb = number
      disk_gb   = number
    })
  })

  validation {
    condition     = can(cidrnetmask("${var.proxmox.gateway}/32"))
    error_message = "proxmox.gateway must be an IPv4 address."
  }

  validation {
    condition     = can(cidrnetmask("${var.proxmox.hub.address}/32")) && can(cidrnetmask("${var.proxmox.client.address}/32"))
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

  # Same rule as garuda's edges map: the key is the node's k3s name.
  validation {
    condition     = alltrue([for key in keys(var.edges) : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", key))])
    error_message = "edge keys must be DNS-1123 labels (they are the k3s node names and become nodeSelector label values kubernetes.io/hostname=<key>)."
  }

  validation {
    condition     = alltrue([for key in keys(var.edges) : length(key) <= 39])
    error_message = "edge keys must be at most 39 characters: the garuda unit deploys the Helm release border-router-<key> (maximum 53)."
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
}

# --- Host mesh (EasyTier): the network the one k3s cluster runs on ---
variable "host_mesh" {
  description = <<-EOT
    EasyTier host mesh every node (hub and edges) joins before k3s; the
    cluster's node IPs are the mesh addresses. hub_mesh_address is the hub's
    address inside subnet (the agents join the API there). network_secret_file
    is a controller path to the mesh network secret: read there by the
    collection only, never by tofu, so the secret never enters plan or state.
  EOT
  type = object({
    hub_mesh_address    = string
    subnet              = string
    interface           = optional(string, "mesh0")
    mtu                 = optional(number, 1380)
    port                = optional(number, 11010)
    network_secret_file = string
  })

  validation {
    condition     = can(cidrnetmask(var.host_mesh.subnet)) && can(cidrnetmask("${var.host_mesh.hub_mesh_address}/32")) && cidrcontains(var.host_mesh.subnet, var.host_mesh.hub_mesh_address)
    error_message = "host_mesh.subnet must be a valid CIDR and hub_mesh_address an IPv4 address inside it."
  }

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,14}$", var.host_mesh.interface)) && var.host_mesh.mtu >= 1280 && var.host_mesh.mtu <= 1500 && var.host_mesh.port >= 1 && var.host_mesh.port <= 65535 && floor(var.host_mesh.port) == var.host_mesh.port
    error_message = "host_mesh.interface must match ^[a-z][a-z0-9]{0,14}$, mtu must be 1280 to 1500 and port an integer 1 to 65535 (the infra.easytier.mesh contract)."
  }

  validation {
    condition     = trimspace(var.host_mesh.network_secret_file) != "" && can(regex("^/", pathexpand(var.host_mesh.network_secret_file)))
    error_message = "host_mesh.network_secret_file must be an absolute controller path (the collection reads it there; tofu never does)."
  }
}

# --- Operator SSH keys appended to every managed VM ---
variable "operator_ssh_keys" {
  type        = list(string)
  description = <<EOT
Operator/extra SSH keys appended on every managed GCP and YC VM (GCP
metadata['ssh-keys'], YC metadata ssh-keys through the *-oslogin guest agent);
the Proxmox VMs take the stand key only. Each entry MUST be in
`username:keytype keydata [comment]` format (e.g.
`operator:ssh-ed25519 AAAA... operator@workstation`). The cloud guest agent on
the VM creates the user on first contact and writes the key into that user's
~/.ssh/authorized_keys. See modules/gcp_compute_host/README.md and
modules/yc_compute_host/README.md for details.
EOT
  default     = []
}

# --- DNS ---
variable "hub_fqdn_prefix" {
  description = "FQDN prefix for the hub host (prepended to base_domain)."
  type        = string
}

variable "base_domain" {
  description = "Base DNS domain for this topology (e.g. example.net). Every Cloudflare record of this unit lives under it."
  type        = string
}
