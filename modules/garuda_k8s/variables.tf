variable "oci_prefix" {
  description = "Registry namespace without scheme or trailing slash that serves the frr-sidecar image (<oci_prefix>/garuda-frr-sidecar). Required: reusable modules have no default, so a forgotten pass-through fails instead of silently selecting a registry. Public surface: ghcr.io/garuda-tunnel."
  type        = string
  nullable    = false

  validation {
    condition = (
      var.oci_prefix != "" &&
      !strcontains(var.oci_prefix, "://") &&
      !endswith(var.oci_prefix, "/")
    )
    error_message = "oci_prefix must be a non-empty registry namespace without a scheme or trailing slash, e.g. ghcr.io/garuda-tunnel."
  }
}

variable "namespace" {
  description = "Kubernetes namespace to create and configure."
  type        = string
  default     = "garuda"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.namespace))
    error_message = "namespace must be a valid DNS-1123 label."
  }
}

variable "backbone_subnet" {
  description = "CIDR for the host-side `backbone` IPAM, for example 10.250.0.0/24. With kube_ovn set it must not overlap the pod and service CIDRs (defaults 10.42.0.0/16 and 10.43.0.0/16)."
  type        = string

  validation {
    condition     = can(cidrhost(var.backbone_subnet, 0))
    error_message = "backbone_subnet must be a valid CIDR."
  }
}

variable "border_subnet" {
  description = "CIDR for the host-side `border` bridge IPAM, for example 10.251.0.0/24. With kube_ovn set it must not overlap the pod and service CIDRs (defaults 10.42.0.0/16 and 10.43.0.0/16)."
  type        = string

  validation {
    condition     = can(cidrhost(var.border_subnet, 0))
    error_message = "border_subnet must be a valid CIDR."
  }
}

variable "install_cni" {
  description = <<EOT
When true, the chart installs Multus using k3s-native CNI paths. Set to
false if it is pre-installed by the cluster operator.
Trap: the persist-multus-conf init container leaves
00-multus-persistent.conf in the CNI conf dir (/var/lib/rancher/k3s/agent/etc/cni/net.d)
after the release is gone (install_cni=false or module destroy); it delegates to
multus-shim, which waits for the Multus daemon, so delete the file by hand when
removing garuda-cni from a node.
EOT
  type        = bool
  default     = true
}

variable "mtu_policy" {
  description = "Site MTU/MSS policy. site_mtu derives effective_mtu and fixed_mss; otherwise effective_mtu and fixed_mss must be supplied explicitly. garuda_k8s uses effective_mtu as the `border` NAD's bridge MTU; fixed_mss and mss_clamp_enabled belong to the component modules."
  nullable    = false
  default     = { site_mtu = 1330 }

  type = object({
    site_mtu          = optional(number)
    effective_mtu     = optional(number)
    fixed_mss         = optional(number)
    mss_clamp_enabled = optional(bool, true)
  })

  validation {
    condition = (
      (var.mtu_policy.site_mtu != null && var.mtu_policy.effective_mtu == null && var.mtu_policy.fixed_mss == null) ||
      (var.mtu_policy.site_mtu == null && var.mtu_policy.effective_mtu != null && var.mtu_policy.fixed_mss != null)
    )
    error_message = "Set either mtu_policy.site_mtu or both mtu_policy.effective_mtu and mtu_policy.fixed_mss."
  }

  validation {
    condition = (
      var.mtu_policy.site_mtu == null ||
      (var.mtu_policy.site_mtu >= 1280 && var.mtu_policy.site_mtu <= 1420)
    )
    error_message = "mtu_policy.site_mtu must be between 1280 and 1420."
  }

  validation {
    condition = (
      var.mtu_policy.effective_mtu == null ||
      (var.mtu_policy.effective_mtu >= 1280 && var.mtu_policy.effective_mtu <= 1420)
    )
    error_message = "mtu_policy.effective_mtu must be between 1280 and 1420."
  }

  validation {
    condition = (
      var.mtu_policy.fixed_mss == null ||
      (var.mtu_policy.fixed_mss >= 536 && var.mtu_policy.fixed_mss <= 1460)
    )
    error_message = "mtu_policy.fixed_mss must be between 536 and 1460."
  }

  validation {
    condition = (
      var.mtu_policy.fixed_mss == null ||
      var.mtu_policy.effective_mtu == null ||
      var.mtu_policy.fixed_mss <= var.mtu_policy.effective_mtu - 40
    )
    error_message = "mtu_policy.fixed_mss must be less than or equal to mtu_policy.effective_mtu - 40."
  }
}

variable "pod_reaper_max_unready" {
  description = <<EOT
Override of the garuda chart's podReaper.maxUnready, for example "600s": how
long a crash-looping unready pod is tolerated before the reaper evicts it. Pods
without a sandbox or still pulling images are never reaped (issue #179). Null
keeps the chart default (120s).
EOT
  type        = string
  default     = null

  validation {
    condition     = var.pod_reaper_max_unready == null || can(regex("^[1-9][0-9]*[smh]$", var.pod_reaper_max_unready))
    error_message = "pod_reaper_max_unready must be null or match ^[1-9][0-9]*[smh]$, for example 600s."
  }
}

variable "kube_ovn" {
  description = <<EOT
Opt-in Kube-OVN primary CNI for the one-cluster (host mesh) topology: the
module installs Kube-OVN as its own helm_release before garuda-cni and pins
kube-ovn-controller and ovn-central to the hub node. Null (default) keeps
flannel + the bridge backbone. Requires install_cni = true: the module's own
Multus is what gets the Kube-OVN CNI paths.
Trap: an installed node cannot be switched between modes in place (the OVN DB
remembers node IPs); rebuild the cluster (spec N1).
ssl = true enables TLS with client-certificate authentication on the OVN NB/SB
databases. With the chart default the hub listens in plaintext on TCP 6641/6642
(standalone NB/SB with a single master; 6643/6644 exist only with Raft) and
anyone who can reach that address can rewrite the pod network. Limit: one
shared key is mounted on every node and Kube-OVN's Go clients do not verify
the server certificate, so it keeps out hosts and pods without the key, not a
compromised node. See the module README.
EOT
  type = object({
    master_node    = string # k3s node name of the hub, e.g. "hub"
    master_node_ip = string # its node IP (mesh address), e.g. "10.200.0.10"
    iface          = string # tunnel interface, e.g. "mesh0"
    mtu            = number # pod MTU: the iface MTU minus the Geneve headroom
    pod_cidr       = optional(string, "10.42.0.0/16")
    pod_gateway    = optional(string, "10.42.0.1")
    svc_cidr       = optional(string, "10.43.0.0/16")
    ssl            = optional(bool, false) # networking.ENABLE_SSL of the kube-ovn chart
  })
  default = null

  validation {
    condition     = var.kube_ovn == null || can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.kube_ovn.master_node)) && length(var.kube_ovn.master_node) <= 253
    error_message = "kube_ovn.master_node must be a DNS-1123 subdomain (the k3s node name of the hub): lowercase letters, digits, '-' or '.', starting and ending with an alphanumeric, at most 253 characters."
  }

  # cidrhost() also accepts IPv6 ("fd00::1/32" parses), so the colon check is
  # what keeps MASTER_NODES IPv4: Kube-OVN's node-to-node Geneve tunnel is IPv4.
  validation {
    condition     = var.kube_ovn == null || (can(cidrhost("${var.kube_ovn.master_node_ip}/32", 0)) && !strcontains(var.kube_ovn.master_node_ip, ":"))
    error_message = "kube_ovn.master_node_ip must be a valid IPv4 address, e.g. 10.200.0.10 (IPv6 is not supported)."
  }

  validation {
    condition     = var.kube_ovn == null || try(floor(var.kube_ovn.mtu) == var.kube_ovn.mtu && var.kube_ovn.mtu >= 1280, false)
    error_message = "kube_ovn.mtu must be a whole number of at least 1280 (the IPv6 minimum)."
  }

  validation {
    condition     = var.kube_ovn == null || can(regex("^[a-z][a-z0-9]{0,14}$", var.kube_ovn.iface))
    error_message = "kube_ovn.iface must match ^[a-z][a-z0-9]{0,14}$ (a Linux interface name)."
  }

  validation {
    condition     = var.kube_ovn == null || (can(cidrhost(var.kube_ovn.pod_cidr, 0)) && can(cidrhost(var.kube_ovn.svc_cidr, 0)) && can(cidrhost("${var.kube_ovn.pod_gateway}/32", 0)) && !strcontains(var.kube_ovn.pod_gateway, ":"))
    error_message = "kube_ovn.pod_cidr and kube_ovn.svc_cidr must be CIDRs and kube_ovn.pod_gateway an IPv4 address."
  }

  # cidrcontains(prefix, ip_or_cidr) is true only when the second argument lies
  # inside the first; it is not symmetric for two prefixes (a wider second
  # argument is "not contained"), so every prefix pair is checked both ways
  # through the network address (cidrhost(x, 0)). CIDR blocks nest or are
  # disjoint, which makes the two directions complete.
  validation {
    condition     = var.kube_ovn == null || cidrcontains(var.kube_ovn.pod_cidr, var.kube_ovn.pod_gateway)
    error_message = "kube_ovn.pod_gateway must lie inside kube_ovn.pod_cidr (Kube-OVN assigns it to the ovn-cluster ClusterRole router port; outside the subnet pods cannot reach it)."
  }

  validation {
    condition     = var.kube_ovn == null || !(cidrcontains(var.kube_ovn.pod_cidr, cidrhost(var.kube_ovn.svc_cidr, 0)) || cidrcontains(var.kube_ovn.svc_cidr, cidrhost(var.kube_ovn.pod_cidr, 0)))
    error_message = "kube_ovn.pod_cidr and kube_ovn.svc_cidr must not overlap."
  }

  # The backbone is a Kube-OVN Subnet routed by the hub, and the border bridge
  # is host-local: an address range shared with pods or services would be
  # ambiguous in the OVN logical topology and in the host routing table.
  validation {
    condition     = var.kube_ovn == null || alltrue([for c in [var.backbone_subnet, var.border_subnet] : !(cidrcontains(var.kube_ovn.pod_cidr, cidrhost(c, 0)) || cidrcontains(c, cidrhost(var.kube_ovn.pod_cidr, 0)) || cidrcontains(var.kube_ovn.svc_cidr, cidrhost(c, 0)) || cidrcontains(c, cidrhost(var.kube_ovn.svc_cidr, 0)))])
    error_message = "backbone_subnet and border_subnet must not overlap kube_ovn.pod_cidr or kube_ovn.svc_cidr (pick ranges outside the cluster pod and service CIDRs, e.g. 10.250.0.0/24 and 10.251.0.0/24 with the default k3s CIDRs)."
  }

  # Kube-OVN replaces the k3s CNI: only the module's own Multus gets the
  # Kube-OVN paths; the operator's would keep flannel and pods would never
  # get a primary NIC.
  validation {
    condition     = var.kube_ovn == null || var.install_cni
    error_message = "kube_ovn requires install_cni = true: the module's own Multus is configured for the Kube-OVN primary CNI."
  }
}
