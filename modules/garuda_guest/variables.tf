variable "profile" {
  description = "Fabric role. Sets the net.garuda-tunnel/profile label (MAPBinding dispatch key)."
  type        = string
  validation {
    condition     = contains(["ospf-router", "transit-provider", "border"], var.profile)
    error_message = "profile must be one of: ospf-router, transit-provider, border."
  }
}

variable "ospf_router_id" {
  description = "Explicit OSPF router-id (dotted-decimal IP). Empty when the workload does not run OSPF."
  type        = string
  default     = ""
  validation {
    condition     = var.ospf_router_id == "" || can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", var.ospf_router_id))
    error_message = "ospf_router_id must be a valid dotted-decimal IP or an empty string."
  }
}

variable "networks" {
  description = "Fabric NAD names to attach. Composed into k8s.v1.cni.cncf.io/networks as name@iface."
  type        = list(string)
  validation {
    condition     = length(var.networks) > 0
    error_message = "networks must contain at least one fabric NAD (backbone or border)."
  }
  validation {
    condition     = alltrue([for n in var.networks : contains(["backbone", "border"], n)])
    error_message = "networks must contain only known fabric NAD names: backbone, border."
  }
  validation {
    condition     = length(distinct(var.networks)) == length(var.networks)
    error_message = "networks must not contain duplicate NAD names."
  }
}

variable "workload_nads" {
  description = "Workload-owned NAD names (e.g. wg-firezone) joined before fabric NADs in the networks annotation."
  type        = list(string)
  default     = []
  validation {
    condition     = length(distinct(var.workload_nads)) == length(var.workload_nads)
    error_message = "workload_nads must not contain duplicate NAD names."
  }
}

variable "interfaces" {
  description = "CSV of interface names OSPF runs on (net.garuda-tunnel/interfaces). Empty when not an OSPF role."
  type        = string
  default     = ""
}

variable "redistribute" {
  description = "CSV of OSPF redistribute proto names (net.garuda-tunnel/redistribute)."
  type        = string
  default     = ""
}

variable "passive_interfaces" {
  description = "CSV of interface names that run OSPF passively (net.garuda-tunnel/passive-interfaces). The sidecar renders these as `ip ospf area 0.0.0.0` + `ip ospf passive` (no hello/dead timers, no mtu-ignore) and excludes them from the active interfaces timer stanzas. Empty when no passive interfaces."
  type        = string
  default     = ""
}

variable "default_originate" {
  description = "Override profile default-originate. One of \"\", \"true\", \"false\"."
  type        = string
  default     = ""
  validation {
    condition     = contains(["", "true", "false"], var.default_originate)
    error_message = "default_originate must be one of: \"\" (unset), \"true\", \"false\"."
  }
}

variable "transit_interfaces" {
  description = "CSV of PBR consumer interfaces (net.garuda-tunnel/transit-interfaces). XOR with profile=transit-provider."
  type        = string
  default     = ""
  validation {
    condition     = !(var.profile == "transit-provider" && var.transit_interfaces != "")
    error_message = "profile 'transit-provider' must not set transit_interfaces (XOR invariant)."
  }
}

variable "nic_attach" {
  description = "Override profile default nic-attach (net.garuda-tunnel/nic-attach), CSV of NAD names."
  type        = string
  default     = ""
}

variable "mtu" {
  description = "MTU hint (net.garuda-tunnel/mtu). null = use profile default. Clamp stays workload-native."
  type        = number
  default     = null
  validation {
    condition     = var.mtu == null || (var.mtu >= 1280 && var.mtu <= 1420)
    error_message = "mtu must be null or in the range 1280..1420."
  }
}

variable "mtu_policy" {
  description = "Site MTU/MSS policy, same object as the component modules take. Hash-only input for guests that attach `border`: no annotation is emitted, but a change of the derived effective_mtu rolls the pods, because the border NAD's MTU reaches only new sandboxes and not every component carries it in its pod template (firezone caps its MSS by firezone_client_mtu). null for guests that do not attach border."
  type = object({
    site_mtu          = optional(number)
    effective_mtu     = optional(number)
    fixed_mss         = optional(number)
    mss_clamp_enabled = optional(bool, true)
  })
  default = null

  validation {
    condition = var.mtu_policy == null || (
      (var.mtu_policy.site_mtu != null && var.mtu_policy.effective_mtu == null && var.mtu_policy.fixed_mss == null) ||
      (var.mtu_policy.site_mtu == null && var.mtu_policy.effective_mtu != null && var.mtu_policy.fixed_mss != null)
    )
    error_message = "Set either mtu_policy.site_mtu or both mtu_policy.effective_mtu and mtu_policy.fixed_mss."
  }

  validation {
    condition = (
      var.mtu_policy == null || var.mtu_policy.site_mtu == null ||
      (var.mtu_policy.site_mtu >= 1280 && var.mtu_policy.site_mtu <= 1420)
    )
    error_message = "mtu_policy.site_mtu must be between 1280 and 1420."
  }

  validation {
    condition = (
      var.mtu_policy == null || var.mtu_policy.effective_mtu == null ||
      (var.mtu_policy.effective_mtu >= 1280 && var.mtu_policy.effective_mtu <= 1420)
    )
    error_message = "mtu_policy.effective_mtu must be between 1280 and 1420."
  }

  validation {
    condition = (
      var.mtu_policy == null || var.mtu_policy.fixed_mss == null ||
      (var.mtu_policy.fixed_mss >= 536 && var.mtu_policy.fixed_mss <= 1460)
    )
    error_message = "mtu_policy.fixed_mss must be between 536 and 1460."
  }

  validation {
    condition = (
      var.mtu_policy == null || var.mtu_policy.fixed_mss == null || var.mtu_policy.effective_mtu == null ||
      var.mtu_policy.fixed_mss <= var.mtu_policy.effective_mtu - 40
    )
    error_message = "mtu_policy.fixed_mss must be less than or equal to mtu_policy.effective_mtu - 40."
  }
}

variable "sidecar_image" {
  description = "Per-guest frr-sidecar image override (net.garuda-tunnel/sidecar-image)."
  type        = string
  default     = ""
}

variable "frr_mode" {
  description = "Tier 3 escape hatch flag (net.garuda-tunnel/frr-mode). One of \"\" or \"raw\"."
  type        = string
  default     = ""
  validation {
    condition     = contains(["", "raw"], var.frr_mode)
    error_message = "frr_mode must be \"\" or \"raw\"."
  }
  validation {
    condition     = !(var.frr_mode == "raw" && var.frr_raw_configmap == "")
    error_message = "frr_mode=raw requires frr_raw_configmap to name the raw ConfigMap."
  }
  validation {
    condition     = !(var.frr_mode == "raw" && (var.interfaces != "" || var.redistribute != ""))
    error_message = "frr_mode=raw forbids interfaces and redistribute (raw ConfigMap is authoritative)."
  }
  validation {
    condition     = !(var.frr_mode == "raw" && var.frr_extra_configmap != "")
    error_message = "frr_mode=raw forbids frr_extra_configmap (raw ConfigMap is authoritative; nothing to append)."
  }
}

variable "frr_extra_configmap" {
  description = "Tier 2: ConfigMap name the sidecar appends to rendered frr.conf (net.garuda-tunnel/frr-extra-configmap)."
  type        = string
  default     = ""
}

variable "frr_raw_configmap" {
  description = "Tier 3: ConfigMap name holding the full frr.conf (net.garuda-tunnel/frr-raw-configmap)."
  type        = string
  default     = ""
}

variable "garuda_chart_version" {
  description = "Deployed garuda chart version. Part of the profile-rev rollout-trigger hash."
  type        = string
}

variable "configmaps" {
  description = "Passthrough to the guest's configmaps output. key=CM name, value={ filename => content }. Tier 3 raw MUST use filename \"frr.conf\" (render_frr.py:224); Tier 2 uses any *.conf filename."
  type        = map(map(string))
  default     = {}
}

variable "extra_annotations" {
  description = "Escape hatch: extra pod annotations. Reserved net.garuda-tunnel/* and k8s.v1.cni.cncf.io/networks keys are forbidden (would desync the profile-rev hash)."
  type        = map(string)
  default     = {}
  validation {
    condition     = alltrue([for k in keys(var.extra_annotations) : !startswith(k, "net.garuda-tunnel/") && k != "k8s.v1.cni.cncf.io/networks"])
    error_message = "extra_annotations must not contain reserved net.garuda-tunnel/* or k8s.v1.cni.cncf.io/networks keys."
  }
}

variable "node" {
  description = "Pin the workload to one k3s node by name (net.garuda-tunnel/node). The garuda chart MAP garuda-pin-node turns it into nodeSelector kubernetes.io/hostname=<node> at pod CREATE; the annotation is inert where nodePinning is not enabled (Kube-OVN mode). NOT part of the profile-rev hash: setting it changes the pod template but never rolls other guests. Empty = no pin."
  type        = string
  default     = ""
  nullable    = false

  validation {
    # The MAP turns the value into nodeSelector kubernetes.io/hostname=<node>, a
    # label value: the 63-character label limit applies, not the 253 of a
    # DNS subdomain (a k3s node name longer than 63 cannot carry the label).
    condition     = var.node == "" || (can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.node)) && length(var.node) <= 63)
    error_message = "node must be a k3s node name usable as a label value (it becomes nodeSelector kubernetes.io/hostname=<node>): lowercase letters, digits, '-' or '.', starting and ending with an alphanumeric, at most 63 characters; or empty for no pin."
  }
}
