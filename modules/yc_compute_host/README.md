# yc_compute_host

Provisions a Linux VM in Yandex Cloud with:
- A keypair for a module-managed deploy user (default `garuda`):
  auto-generated, or caller-supplied via `ssh_public_key` (then no key
  material is generated and `connection_data.ssh_private_key` is null)
- Operator/extra ssh keys passed verbatim through metadata
- Optional caller-owned disks attached via `attached_disks` (caller creates
  `yandex_compute_disk`; module attaches, formats on first boot, mounts)
- Caller-owned reserved public IP (`external_address`), attached as one-to-one NAT
- Optional security group: `default_ingress` (SSH/HTTP/HTTPS, UDP 0-65535,
  ICMP) or a composed `ingress_ports` set (see "Ingress")

## SSH key management

Keys flow through `metadata["ssh-keys"]` only. The cloud guest agent
(`yandex-cloud-guest-agent`) polls metadata and rewrites each user's
`~/.ssh/authorized_keys` within seconds — no reboot, no cloud-init users
block, no per-boot scripts.

Rotating `tls_private_key.admin[0]` (`terraform apply -replace=module.X.tls_private_key.admin[0]`)
or editing `var.ssh_keys` triggers an in-place metadata update;
`allow_stopping_for_update` is hard-coded `true` inside the module
because YC may need to stop/start the instance to apply metadata changes.

With `ssh_public_key` set, no `tls_private_key` exists and
`connection_data.ssh_private_key` is `null`: the caller connects with its
own private key by path, and no private key content crosses the module
boundary or lands in state. Changing `ssh_public_key` is a metadata-only
update on the instance; the guest agent applies it live.

## Image family requirement

**Only `*-oslogin` Yandex Cloud image families are supported.** The
`yandex-cloud-guest-agent` is preinstalled there and not in plain
`ubuntu-2404-lts`. Default `image_family = "ubuntu-2404-lts-oslogin"`,
and the variable validation rejects any value not matching `oslogin`.

The `*-oslogin` name only means the agent is preinstalled — it does
**not** by itself activate OS Login (IAM-managed SSH). Activation is a
two-part contract; see below.

## OS Login activation

The module exposes `var.oslogin_enabled` (default **`false`** — opt-in)
to set the per-instance `metadata["enable-oslogin"] = "true"` key.

**Why opt-in.** yandex-cloud-guest-agent is a fork of the Google
Compute Engine guest agent and inherits its switching logic: when
`enable-oslogin=true` is set, the agent **stops** syncing
`metadata["ssh-keys"]` into per-user `authorized_keys` and serves
only IAM-managed OS Login profiles. Flipping the flag without the
full prerequisite chain locks every account out of the VM, including
the module-managed `garuda` deploy user.

Prerequisites before setting `oslogin_enabled = true`:

1. **Org-level toggle.** Enable OS Login at
   *Cloud Organization → Access management → SSH access via OS Login*.
   See <https://yandex.cloud/docs/organization/operations/os-login-access>.
2. **OS Login profile** with an SSH key uploaded for every operator
   (or service account) that needs SSH access. The agent creates the
   linux user matching the profile's `login` field on first connect.
3. **IAM role** `compute.osLogin` (or `compute.osAdminLogin` for
   sudo) granted on the target cloud/folder.

Once enabled, connect with `yc compute ssh --id <instance-id>` (uses
a short-lived SSH certificate) or with a standard SSH client using
the OS Login profile's login as the SSH user.

## Inputs

| Variable                  | Default                          | Description                                                            |
|---------------------------|----------------------------------|------------------------------------------------------------------------|
| `name`                    | (required)                       | Host slug; used to derive instance name and Linux hostname.            |
| `prefix`                  | `"garuda"`                       | First segment of the full instance name.                               |
| `env_slug`                | _(required)_                     | Mandatory environment slug. Embedded in `instance_name` and `hostname` so multiple stacks sharing a YC VPC produce distinct per-network FQDNs. Format: 2–24 chars, lowercase alnum and hyphens. |
| `zone`                    | `"ru-central1-d"`                | YC availability zone.                                                  |
| `subnet_id`               | (required)                       | VPC subnet id for the primary NIC.                                     |
| `network_id`              | `null` (resolved from subnet)    | VPC network id; needed when default_ingress=true.                      |
| `image_family`            | `"ubuntu-2404-lts-oslogin"`      | Image family; **must contain "oslogin"** (validated).                  |
| `cores` / `memory_gb`     | `2` / `4`                        | vCPU count / RAM (GiB).                                                |
| `external_address`        | _(required)_                     | Caller-owned zonal `yandex_vpc_address` (resource or data source) attached as 1:1 NAT; must be in `zone`. Changing it on a live instance is applied in place (no stop, no replacement). See "Caller-owned address" below. |
| `ssh_user`                | `"garuda"`                       | Module-managed deploy user; seeded with `ssh_public_key` when set, otherwise with a module-generated keypair. |
| `ssh_public_key`          | `null`                           | External public key for `ssh_user` in `user`-less OpenSSH form (`keytype keydata [comment]`), a single line: a trailing newline (`file("*.pub")`) is trimmed, an embedded line break is rejected. When set, no `tls_private_key` is created and `connection_data.ssh_private_key` is null — the caller connects with its own private key by path. |
| `ssh_keys`                | _(required)_                     | List of raw `user:public_key` lines for metadata['ssh-keys']. Pass `[]` to opt into "generated admin key only" mode. Format-validated; rejects malformed entries and entries with an embedded line break (each must be a single line; a trailing newline as returned by `file("*.pub")` is trimmed); `null` is not allowed (`nullable = false`). |
| `oslogin_enabled`         | `false`                          | Opt-in. When `true`, sets `metadata["enable-oslogin"]="true"` and the guest agent abandons `metadata["ssh-keys"]` in favour of OS Login profiles. Requires org-level OS Login + per-user profile + `compute.osLogin` role. |
| `attached_disks`          | `[]`                             | Caller-owned disks to attach and mount. Each entry: `{ disk_id, device_name, mount_path, fs_type }`. The module never creates disks. See "With attached disks" below. |
| `default_ingress`         | `true`                           | Create module-managed SG (SSH/HTTP/HTTPS, UDP 0-65535, ICMP from 0.0.0.0/0). Prefer `false` plus `ingress_ports` for internet-facing hosts; see "Ingress". |
| `ingress_ports`           | `[]`                             | Additional ingress rules merged into the module-managed SG: `{ protocol, port, description, source_cidrs }`; tcp/udp need `port`, icmp takes none. See "Ingress". |
| `metadata`                | `{}`                             | Caller-supplied metadata; merges over module-managed `ssh-keys` and `user-data`. |
| `user_data_parts`         | `[]`                             | Additional cloud-config documents (each starting with `#cloud-config`) merged after the module's data-disk bootstrap. See "Extending cloud-init" below. |
| `labels`                  | `{}`                             | Instance labels.                                                       |

## Outputs

| Output              | Description                                                              |
|---------------------|--------------------------------------------------------------------------|
| `connection_data`   | Bundle: `{host, user, ssh_private_key, connection, network_os, ...}`. Pass to Linux workload modules unchanged. The `instance_token` field carries the cloud instance id (`yandex_compute_instance.id`). Downstream consumers use it to detect VM recreation (the `instance_token` changes when the instance is replaced). `ssh_private_key` is null when `ssh_public_key` was set. |
| `public_ipv4`       | Public IPv4 of the caller-owned `external_address`.                      |
| `private_ipv4`      | Primary NIC private IP.                                                  |
| `fqdn` / `hostname` | YC-assigned FQDN / configured Linux hostname.                            |
| `instance_id`       | YC compute instance id.                                                  |

## Examples

### Caller-owned address

Create or import the address in the caller. It can be created in the same
apply as the VM. The module never creates or destroys it, so it survives VM
replacement. Keep `prevent_destroy` on it.

```hcl
resource "yandex_vpc_address" "host" {
  name = "garuda-${var.env_slug}-host-ext"

  external_ipv4_address {
    zone_id = var.zone
  }

  lifecycle {
    prevent_destroy = true
  }
}

module "vm" {
  source           = "../yc_compute_host"
  name             = "host"
  env_slug         = var.env_slug
  zone             = var.zone
  subnet_id        = data.yandex_vpc_subnet.primary.id
  ssh_keys         = []
  external_address = yandex_vpc_address.host
}
```

The module reads only `external_ipv4_address[0].address` and `.zone_id` (it
accepts the resource or the `yandex_vpc_address` data source as is) and
requires exactly one such block, a non-null address, and
`zone_id == var.zone`; static addresses are zonal.

Changing the address on a live instance is applied in place by the provider:
it removes the one-to-one NAT and adds the new one on the running VM, with no
stop and no replacement (provider source
`yandex/resource_yandex_compute_instance.go`: `nat_ip_address` is not
`ForceNew`; `getSpecsForAddRemoveNatNetworkInterfaces`; same in v0.130.0 and
v0.243.0). External connectivity is briefly interrupted.

The following examples assume the `yandex_vpc_address.host` above.

### Ingress

One security group, named `<instance name>-sg` and bound to the VM's NIC,
is created when `default_ingress` is true or `ingress_ports` /
`ingress_port_ranges` is non-empty; its egress is always open
(`ANY` to `0.0.0.0/0`). `default_ingress` (the default) opens TCP 22/80/443,
**UDP 0-65535** and ICMP from `0.0.0.0/0`; `ingress_ports` adds one rule per
entry (each with its own `source_cidrs`).

For an internet-facing host that serves only some of that, set
`default_ingress = false` and compose the set through `ingress_ports`:

```hcl
default_ingress = false
ingress_ports = [
  { protocol = "TCP", port = 22, description = "ssh" },
  { protocol = "UDP", port = 52010, description = "mesh" },
  { protocol = "ICMP", description = "pmtu" },
]
```

Protocols are the YC SG enum (`TCP`, `UDP`, `ICMP`). `tcp`/`udp` entries need
`port`; `icmp` takes none (YC has no port on an ICMP rule: ICMP as a whole,
for PMTU discovery and diagnostics). Switching an existing host between the
two forms updates the group's rules in place — the instance and its address
are untouched.

### Minimal

```hcl
module "vm" {
  source           = "../yc_compute_host"
  name             = "frontend"
  env_slug         = var.env_slug
  zone             = "ru-central1-d"
  subnet_id        = data.yandex_vpc_subnet.primary.id
  network_id       = data.yandex_vpc_network.default.id
  ssh_keys         = []
  external_address = yandex_vpc_address.host
}
```

Connects as `garuda` with the module-generated key:

```bash
ssh -i <(echo "${output.connection_data.ssh_private_key}") garuda@${output.public_ipv4}
```

### With operator key

```hcl
module "vm" {
  source           = "../yc_compute_host"
  name             = "frontend"
  env_slug         = var.env_slug
  zone             = "ru-central1-d"
  subnet_id        = data.yandex_vpc_subnet.primary.id
  external_address = yandex_vpc_address.host

  ssh_keys = [
    "operator:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... operator@workstation",
  ]
}
```

`operator` is created by the guest agent on first boot; its `~operator/.ssh/authorized_keys`
contains the operator key. `garuda` (Terraform-managed) coexists in `~garuda/.ssh/authorized_keys`.

### With a caller-owned key

```hcl
module "vm" {
  source           = "../yc_compute_host"
  name             = "edge"
  env_slug         = var.env_slug
  zone             = "ru-central1-d"
  subnet_id        = data.yandex_vpc_subnet.primary.id
  external_address = yandex_vpc_address.host

  ssh_user       = "ubuntu"
  ssh_public_key = file("~/.ssh/id_ed25519.pub")
  ssh_keys       = []
}
```

The `ubuntu` user is created by the guest agent on first contact with that
key; the module generates nothing and `output.connection_data.ssh_private_key`
is `null`. Connect with the matching private key:

```bash
ssh -i ~/.ssh/id_ed25519 ubuntu@${output.public_ipv4}
```

### With attached disks

```hcl
resource "yandex_compute_disk" "host_data" {
  name = "${var.env_slug}-host-data"
  zone = var.zone
  size = 50
  type = "network-ssd"

  lifecycle {
    prevent_destroy = true
  }
}

module "vm" {
  source           = "../yc_compute_host"
  name             = "stateful"
  env_slug         = var.env_slug
  subnet_id        = data.yandex_vpc_subnet.primary.id
  ssh_keys         = []
  external_address = yandex_vpc_address.host

  attached_disks = [
    {
      disk_id     = yandex_compute_disk.host_data.id
      device_name = "host-data"
      mount_path  = "/var/lib/host-data"
    },
  ]
}
```

`device_name` surfaces inside the guest as `/dev/disk/by-id/virtio-host-data`.
The compute-host module renders a `00-attached-disks.yaml` cloud-config part
that runs `fs_setup` with `overwrite: false`, writes an `/etc/fstab` entry
with `nofail`, and runs `mkdir -p` plus `mount -a` on first boot. On
instance recreate (same disk, new VM) the existing filesystem is preserved.

## Migration from `nat`

The removed `nat` input (default `true`) gave the VM an ephemeral one-to-one
NAT IP. It was not a Terraform resource and was lost when the VM was replaced;
there is no module-owned address in state, so nothing to `moved`. Keep the
current IP by reserving it and importing it into the caller (YC converts a
dynamic address to static in place, the IP stays):
<https://yandex.cloud/en/docs/vpc/operations/set-static-ip>.

1. Find the address id (`RESERVED=false`, `USED=true`) and reserve it:

   ```bash
   yc vpc address list
   yc vpc address update --reserved=true <address_id>
   ```

   Inactive static addresses are billed; see the Yandex Cloud VPC pricing page.

2. Declare it in the caller with the same zone as the VM and import it
   (for `for_each` callers, `to` takes an instance key, e.g.
   `to = yandex_vpc_address.edge["k"]`):

   ```hcl
   resource "yandex_vpc_address" "host" {
     name = "garuda-${var.env_slug}-host-ext"

     external_ipv4_address {
       zone_id = var.zone
     }

     lifecycle {
       prevent_destroy = true
     }
   }

   import {
     to = yandex_vpc_address.host
     id = "<address_id>"
   }
   ```

3. Remove `nat` and pass `external_address = yandex_vpc_address.host`.

The `external_ipv4_address` block and its `zone_id` must match the imported
address: any change in that block forces address replacement, which
`prevent_destroy` turns into a plan error (the safe outcome). Expect the plan
to show `1 to import` and no change to `yandex_compute_instance`: the instance
already has this IP in `network_interface.nat_ip_address`, so the provider sees
no diff. If the plan shows the instance being replaced or `forces
replacement` on the address, stop and do not apply. A `name` on the new
resource is applied to the address in place. After the import apply, the
`import` block can be removed.

Reserve before anything that stops or replaces the VM: only static addresses
stay attached across a VM stop (see the doc linked above), so a dynamic IP may
be lost first. Callers with no public IP to preserve just declare a new
address.

Callers that previously set `nat = false` (internal-only VM) become public:
the module now always attaches a public address. Review `default_ingress` /
`ingress_ports` / `security_group_ids` before upgrading.

## Hostname & FQDN

The module sets `hostname = "${env_slug}-${name}"` (with underscores in
`name` replaced by hyphens). YC computes the per-VPC FQDN as
`<hostname>.<zone>.internal`, which must be unique across instances
attached to the same network. Embedding `env_slug` is what allows two
garuda stacks (e.g. `prod` and `staging`) to coexist with the
same role (e.g. `hub`) inside one VPC.

`hostname` is a forces-replacement attribute: changing `env_slug` or
`name` on an existing instance recreates it. Persist state across
recreates by creating `yandex_compute_disk` resources in the caller
(with `prevent_destroy`) and passing them through `attached_disks`.

## Extending cloud-init

The module renders `metadata["user-data"]` as a multipart MIME bundle via the
`hashicorp/cloudinit` provider. Part ordering:

1. **Attached-disk bootstrap** (filename `00-attached-disks.yaml`) — only
   rendered when `attached_disks` is non-empty. Runs `fs_setup`,
   appends `/etc/fstab` entries with `nofail`, and runs
   `mkdir -p <mount_path>` plus `mount -a` for every entry.
2. **Caller parts** (filenames `10-user-0.yaml`, `11-user-1.yaml`, …) —
   each element of `var.user_data_parts` in declared order.

Cloud-init applies parts alphabetically by filename, so the numeric prefix
guarantees the bootstrap runs before any caller part on the VM.

Merge type: `list(append)+dict(no_replace,recurse_list)+str(append)`. Caller
`runcmd` lists are appended to the bootstrap; callers cannot overwrite the
module's `fs_setup`/`mounts`.

When neither the bootstrap nor `user_data_parts` is needed, the
`metadata["user-data"]` key is absent from the instance (rather than
empty).

### Example: k3s install

```hcl
module "vm" {
  source           = "../yc_compute_host"
  name             = "edge"
  env_slug         = "example-prod"
  subnet_id        = data.yandex_vpc_subnet.primary.id
  ssh_keys         = ["operator:${file("~/.ssh/id_ed25519.pub")}"]
  external_address = yandex_vpc_address.host

  user_data_parts = [
    "#cloud-config\n${yamlencode({
      packages = ["curl", "ca-certificates"]
      runcmd   = ["curl -sfL https://example.net/k3s-install | sh -"]
    })}",
  ]
}
```

`yamlencode` emits a bare YAML document without the `#cloud-config`
header that cloud-init requires. Prepend the header explicitly when
building inline as shown above.

## Extending cloud-init

The module renders `metadata["user-data"]` as a multipart MIME bundle via the
`hashicorp/cloudinit` provider. Part ordering:

1. **Bootstrap** (filename `00-bootstrap-data-disk.yaml`) — only rendered
   when `data_disk_size_gb > 0` or `existing_data_disk_id != null`. Mounts
   the data disk at `/opt/garuda` with `fs_setup.overwrite: false`.
2. **Caller parts** (filenames `10-user-0.yaml`, `11-user-1.yaml`, …) —
   each element of `var.user_data_parts` in declared order.

Cloud-init applies parts alphabetically by filename, so the numeric prefix
guarantees the bootstrap runs before any caller part on the VM.

Merge type: `list(append)+dict(no_replace,recurse_list)+str(append)`. Caller
`runcmd` lists are appended to the bootstrap; callers cannot overwrite the
module's `fs_setup`/`mounts`.

When neither the bootstrap nor `user_data_parts` is needed, the
`metadata["user-data"]` key is absent from the instance (rather than
empty).

### Example: k3s install

```hcl
module "vm" {
  source           = "../yc_compute_host"
  name             = "edge"
  env_slug         = "example-prod"
  subnet_id        = data.yandex_vpc_subnet.primary.id
  ssh_keys         = ["operator:${file("~/.ssh/id_ed25519.pub")}"]
  external_address = yandex_vpc_address.host

  user_data_parts = [
    "#cloud-config\n${yamlencode({
      packages = ["curl", "ca-certificates"]
      runcmd   = ["curl -sfL https://example.net/k3s-install | sh -"]
    })}",
  ]
}
```

`yamlencode` emits a bare YAML document without the `#cloud-config`
header that cloud-init requires. Prepend the header explicitly when
building inline as shown above.

## Migration from previous contract (operator user, cloud-init users block)

VMs created on the old contract migrate as follows:

1. `terragrunt apply` updates metadata. **Image family change** (`ubuntu-2404-lts` → `ubuntu-2404-lts-oslogin`) triggers boot disk replacement.
2. Preserve data by pre-creating a `yandex_compute_disk` in the caller (with `prevent_destroy`) and passing it through `attached_disks`.
3. After apply, new VM comes up with `garuda` (Terraform-managed) plus any users from `var.ssh_keys`. The old `operator` user is gone with the boot disk.
4. Ansible inventory naturally picks up `connection_data.user = "garuda"`. Workload playbooks run as `garuda`.

For interactive operator access, add an entry to `var.ssh_keys`:

```hcl
ssh_keys = ["operator:${file("~/.ssh/id_ed25519.pub")}"]
```

### Migration from the old `data_disk_size_gb` / `existing_data_disk_id`

This release removes both variables. Pick the path that matches the previous caller setup:

- **Previously `data_disk_size_gb > 0` (module owned the disk).** Run
  `terraform state mv 'module.<name>.yandex_compute_disk.data[0]' <caller_disk_address>` before `terragrunt apply`. The `[0]` index is required — the historic resource was declared with `count = 1`. After the move the disk lives in caller TF state without recreation; then pass it via `attached_disks`.
- **Previously `existing_data_disk_id` (caller already owned the disk).** Stop passing `existing_data_disk_id`. Declare or reference the disk on the caller side and pass its id via `attached_disks`. No `state mv` is needed — the disk was never in the module's state.
- **Disposable stacks.** Drop the old variable, declare a fresh `yandex_compute_disk`, and apply. The old disk is destroyed; data is lost.

In all paths, set `device_name = "garuda-data"` and `mount_path = "/opt/garuda"` to keep compatibility with workload roles (ipt_server, backbone_network) that default to subpaths under `/opt/garuda`.

Production stacks should declare `lifecycle { prevent_destroy = true }` on the caller-owned `yandex_compute_disk` so an accidental `terragrunt destroy` cannot wipe the persistent data; only disposable test stacks (like `examples/mini-site/`) should leave it at `false`.
