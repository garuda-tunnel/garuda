# Contract tests for modules/yc_compute_host. Uses mock_provider so no YC
# API calls are made. All runs are plan-only unless noted.

mock_provider "yandex" {}

variables {
  name             = "test_host"
  subnet_id        = "test-subnet"
  env_slug         = "test-env"
  ssh_keys         = []
  external_address = { external_ipv4_address = [{ address = "192.0.2.20", zone_id = "ru-central1-d" }] }
}

run "contract_env_slug_required" {
  command = plan

  variables {
    env_slug = ""
  }

  expect_failures = [var.env_slug]
}

run "contract_instance_name_uses_env_slug" {
  command = plan

  assert {
    condition     = yandex_compute_instance.this.name == "garuda-test-env-test-host"
    error_message = "Instance name must be prefix-env_slug-name"
  }

  assert {
    condition     = yandex_compute_instance.this.hostname == "test-env-test-host"
    error_message = "Hostname must embed env_slug to keep YC FQDN unique per stack"
  }
}

run "contract_attached_disk_attaches_caller_disk_id" {
  command = plan

  variables {
    attached_disks = [
      { disk_id = "existing-disk-id-42", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition = anytrue([
      for sd in yandex_compute_instance.this.secondary_disk :
      sd.disk_id == "existing-disk-id-42"
    ])
    error_message = "Caller disk must be attached as secondary_disk by id verbatim."
  }
}

run "contract_cloud_init_mounts_caller_disk_at_caller_path" {
  command = plan

  variables {
    attached_disks = [
      { disk_id = "fake-id", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition     = can(regex("/var/lib/data", yandex_compute_instance.this.metadata["user-data"]))
    error_message = "Caller-supplied mount_path must appear in rendered cloud-init user-data"
  }

  assert {
    condition     = can(regex("virtio-data", yandex_compute_instance.this.metadata["user-data"]))
    error_message = "Stable /dev/disk/by-id/virtio-<device_name> path must appear in user-data"
  }
}

run "contract_default_ingress_creates_security_group" {
  command = plan

  assert {
    condition     = length(yandex_vpc_security_group.this) == 1
    error_message = "SG must be created when default_ingress=true (default)"
  }
}

run "contract_default_ingress_false_no_sg_when_empty_ingress" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports   = []
  }

  assert {
    condition     = length(yandex_vpc_security_group.this) == 0
    error_message = "SG must not be created when default_ingress=false and ingress_ports empty"
  }
}

run "contract_ingress_ports_add_rules" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "UDP", port = 55824, description = "wg_uk" },
    ]
  }

  assert {
    condition     = length(yandex_vpc_security_group.this) == 1
    error_message = "SG must be created when ingress_ports non-empty even if default_ingress=false"
  }

  assert {
    condition     = length(yandex_vpc_security_group.this[0].ingress) >= 1
    error_message = "User-supplied ingress port must appear as SG ingress rule"
  }
}

# Validates: with default_ingress=false the caller composes the whole ingress
#   through ingress_ports, including ICMP (PMTU discovery), which has no port
#   in a YC SG rule.
# Code: locals.tf::local.all_ingress_rules, main.tf::yandex_vpc_security_group.this.
# Assertion: the ingress rules are exactly the caller's (TCP 22, UDP 52010,
#   ICMP without port), all from 0.0.0.0/0; the default http/https and the
#   UDP 0-65535 rule are gone; egress stays open.
# Method: Plan with default_ingress=false, SSH + UDP + ICMP in ingress_ports.
run "contract_ingress_ports_without_default_ingress_includes_portless_icmp" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "TCP", port = 22, description = "ssh" },
      { protocol = "UDP", port = 52010, description = "mesh" },
      { protocol = "ICMP", description = "pmtu" },
    ]
  }

  assert {
    condition = alltrue([
      for r in yandex_vpc_security_group.this[0].ingress : (
        r.protocol == "ICMP" ? r.port == null && r.from_port == null && r.to_port == null :
        r.protocol == "TCP" ? r.port == 22 : r.protocol == "UDP" ? r.port == 52010 : false
      ) && toset(r.v4_cidr_blocks) == toset(["0.0.0.0/0"])
    ])
    error_message = "every ingress_ports entry must map to one ingress rule from 0.0.0.0/0; ICMP carries no port"
  }

  assert {
    condition     = length([for r in yandex_vpc_security_group.this[0].ingress : r if r.protocol != "ANY"]) == 3
    error_message = "no default_ingress rule (http, https, UDP 0-65535) may be added when default_ingress=false"
  }

  assert {
    condition     = length([for e in yandex_vpc_security_group.this[0].egress : e if e.protocol == "ANY"]) == 1
    error_message = "egress stays open"
  }
}

# Validates: an ingress_ports entry without a port is refused for TCP and UDP
#   (YC would read it as any port).
# Code: variables.tf::var.ingress_ports validation.
# Assertion: plan fails on var.ingress_ports.
# Method: Plan with a port-less TCP rule, expect_failures.
run "contract_ingress_ports_reject_portless_tcp" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "TCP", description = "no port" },
    ]
  }

  expect_failures = [var.ingress_ports]
}

run "contract_metadata_user_keys_merge_over_managed" {
  command = apply

  variables {
    metadata = { "serial-port-enable" = "1" }
  }

  assert {
    condition     = yandex_compute_instance.this.metadata["serial-port-enable"] == "1"
    error_message = "User metadata keys must flow through to the instance"
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 ", output.test_ssh_keys_metadata))
    error_message = "Managed ssh-keys metadata must still be present alongside user metadata"
  }
}

run "contract_connection_data_output_shape" {
  command = plan

  assert {
    condition     = output.connection_data.user == "garuda"
    error_message = "connection_data.user must default to garuda"
  }

  assert {
    condition     = output.connection_data.connection == "ssh"
    error_message = "connection_data.connection must be literal 'ssh'"
  }

  assert {
    condition     = output.connection_data.network_os == "linux"
    error_message = "connection_data.network_os must be literal 'linux'"
  }

  assert {
    condition     = output.connection_data.password == null
    error_message = "connection_data.password must be null (key-based auth)"
  }

  assert {
    condition     = output.connection_data.ssh_private_key_file == null
    error_message = "connection_data.ssh_private_key_file must be null (module does not persist a file)"
  }
}

run "contract_ssh_keys_metadata_includes_managed_user" {
  command = apply

  assert {
    condition     = can(regex("garuda:ssh-ed25519 ", output.test_ssh_keys_metadata))
    error_message = "metadata['ssh-keys'] must contain a `garuda:ssh-ed25519 ...` line for the module-managed user"
  }

  assert {
    condition     = !strcontains(output.test_ssh_keys_metadata, "\n\n")
    error_message = "metadata['ssh-keys'] must not contain blank lines"
  }
}

run "contract_ssh_keys_passthrough_verbatim" {
  command = apply

  variables {
    ssh_keys = [
      "alice:ssh-ed25519 AAAAtestkeyalice alice@hostA",
      "bob:ssh-ed25519 AAAAtestkeybob bob@hostB",
    ]
  }

  assert {
    condition     = can(regex("alice:ssh-ed25519 AAAAtestkeyalice alice@hostA", output.test_ssh_keys_metadata))
    error_message = "var.ssh_keys[0] must appear verbatim in metadata"
  }

  assert {
    condition     = can(regex("bob:ssh-ed25519 AAAAtestkeybob bob@hostB", output.test_ssh_keys_metadata))
    error_message = "var.ssh_keys[1] must appear verbatim in metadata"
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 ", output.test_ssh_keys_metadata))
    error_message = "managed user line must coexist with var.ssh_keys entries"
  }
}

run "contract_cloud_init_has_no_user_provisioning" {
  # plan (not apply): cloudinit_config is a data source, fully evaluated
  # during plan, so output.test_cloud_init_user_data is materialized.
  # Apply would also work but triggers prevent_destroy on the data disk
  # at teardown — plan-only sidesteps that and is sufficient for content
  # introspection.
  command = plan

  # Enable disk so the bootstrap cloud-init part is rendered; without it
  # output.test_cloud_init_user_data is null (new contract from
  # user-data-extension feature) and strcontains() would error on null.
  # The assertions below check that the module's bootstrap part does NOT
  # introduce user-provisioning artifacts — that property is meaningful
  # only when the bootstrap is actually present.
  variables {
    attached_disks = [
      { disk_id = "fake-id", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition     = !strcontains(output.test_cloud_init_user_data, "users:")
    error_message = "cloud-init user-data must not declare a users: block — guest agent handles users"
  }

  assert {
    condition     = !strcontains(output.test_cloud_init_user_data, "write_files")
    error_message = "cloud-init user-data must not write any files — per-boot key sync is gone"
  }

  assert {
    condition     = !strcontains(output.test_cloud_init_user_data, "per-boot")
    error_message = "cloud-init user-data must not reference per-boot scripts"
  }
}

run "contract_image_family_default_is_oslogin" {
  command = plan

  assert {
    condition     = can(regex("oslogin", var.image_family))
    error_message = "default image_family must be an *-oslogin family for guest-agent SSH key sync"
  }
}

run "contract_image_family_rejects_non_oslogin" {
  command = plan

  variables {
    image_family = "ubuntu-2404-lts"
  }

  expect_failures = [
    var.image_family,
  ]
}

run "contract_allow_stopping_for_update_hardcoded_true" {
  command = plan

  assert {
    condition     = yandex_compute_instance.this.allow_stopping_for_update == true
    error_message = "allow_stopping_for_update must be hardcoded true (not configurable)"
  }
}

run "contract_connection_data_carries_instance_token" {
  command = plan

  assert {
    condition     = output.connection_data.instance_token == output.instance_id
    error_message = "connection_data.instance_token must equal output.instance_id so VM recreation propagates to downstream replacement triggers"
  }
}

run "contract_oslogin_default_false_omits_metadata_key" {
  command = plan

  assert {
    condition     = !contains(keys(yandex_compute_instance.this.metadata), "enable-oslogin")
    error_message = "enable-oslogin metadata key must be absent by default — opt-in only, otherwise guest agent stops syncing metadata['ssh-keys'] and locks everyone out"
  }
}

run "contract_oslogin_enabled_sets_metadata_key" {
  command = plan

  variables {
    oslogin_enabled = true
  }

  assert {
    condition     = yandex_compute_instance.this.metadata["enable-oslogin"] == "true"
    error_message = "oslogin_enabled=true must set enable-oslogin=true metadata"
  }
}

run "contract_user_metadata_can_override_enable_oslogin" {
  command = plan

  variables {
    oslogin_enabled = true
    metadata        = { "enable-oslogin" = "false" }
  }

  assert {
    condition     = yandex_compute_instance.this.metadata["enable-oslogin"] == "false"
    error_message = "user-supplied metadata must win over module-managed enable-oslogin"
  }
}

# NOTE: there is no runtime test for "ssh_keys is required".
# In Terraform/OpenTofu, required-ness is a structural property of the
# variable declaration (no default, `nullable = false`) enforced by the
# language at plan/apply time. The error emitted is "No value for required
# variable" / "required variable may not be set to null" — these are
# variable-layer diagnostics, not check/validation/precondition failures,
# so they are NOT catchable via `expect_failures = [var.ssh_keys]`.
#
# Required-ness is therefore audited via:
#   - source inspection (no `default` keyword in the variable block;
#     `nullable = false` set)
#   - the validation runs below that exercise non-null, non-default
#     inputs and prove the variable is exposed and validated.
#
# See spec section "ssh_keys required (no default)" and the rationale
# table in the design doc.

run "contract_ssh_keys_accepts_empty_list" {
  command = apply

  variables {
    ssh_keys = []
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 ", output.test_ssh_keys_metadata))
    error_message = "Empty ssh_keys must still produce the module-managed garuda admin key in metadata."
  }
}

run "contract_ssh_keys_validation_rejects_malformed" {
  command = plan

  variables {
    ssh_keys = ["not-a-valid-entry"]
  }

  expect_failures = [var.ssh_keys]
}

run "contract_ssh_keys_validation_rejects_bad_username" {
  command = plan

  variables {
    ssh_keys = ["1invalid:ssh-ed25519 AAAAtestkey 1invalid@host"]
  }

  expect_failures = [var.ssh_keys]
}

run "contract_ssh_keys_validation_rejects_bad_keytype" {
  command = plan

  variables {
    ssh_keys = ["alice:ssh-dsa AAAAtestkey alice@host"]
  }

  expect_failures = [var.ssh_keys]
}

# Validates: Each ssh_keys entry must be a single line.
# Code: variables.tf::ssh_keys (validation)
# Assertion: An entry with an embedded newline fails variable validation.
# Method: Plan with a two-line entry (a valid line followed by an extra
#   "user:key" line) and expect the variable failure.
run "contract_ssh_keys_validation_rejects_embedded_newline" {
  command = plan

  variables {
    ssh_keys = ["alice:ssh-ed25519 AAAAtestkeyalice alice@host\nroot:ssh-ed25519 AAAAevilkey evil@host"]
  }

  expect_failures = [var.ssh_keys]
}

# Validates: Each ssh_keys entry must be a single line — CR is a line break too.
# Code: variables.tf::ssh_keys (validation)
# Assertion: An entry containing a carriage return fails variable validation.
# Method: Plan with a CR-separated entry and expect the variable failure.
run "contract_ssh_keys_validation_rejects_carriage_return" {
  command = plan

  variables {
    ssh_keys = ["alice:ssh-ed25519 AAAAtestkeyalice alice@host\rroot:ssh-ed25519 AAAAevilkey evil@host"]
  }

  expect_failures = [var.ssh_keys]
}

# Validates: A trailing newline on an ssh_keys entry is legitimate and trimmed.
# Code: variables.tf::ssh_keys (validation), locals.tf::ssh_keys_metadata
# Assertion: The shape "operator:${file("x.pub")}" (entry ends in "\n") passes
#   validation, and metadata['ssh-keys'] holds the entry as exactly one line
#   with no line break inside it. Rejecting it would break existing callers;
#   passing it through verbatim would leave a blank line in the metadata.
# Method: Plan with a trailing-newline entry; assert the plan is accepted and
#   the landed line is intact.
run "contract_ssh_keys_accepts_trailing_newline" {
  command = plan

  variables {
    ssh_keys = ["alice:ssh-ed25519 AAAAtestkeyalice alice@host\n"]
  }

  assert {
    condition     = !strcontains(output.test_ssh_keys_metadata, "\r")
    error_message = "A trailing newline on an ssh_keys entry must be trimmed, not written into metadata['ssh-keys']."
  }

  assert {
    condition     = length(regexall("\n", output.test_ssh_keys_metadata)) == 1
    error_message = "metadata['ssh-keys'] must hold exactly two lines (entry + managed user): one separator, no blank line."
  }

  assert {
    condition     = can(regex("(^|\\n)alice:ssh-ed25519 AAAAtestkeyalice alice@host\\n", output.test_ssh_keys_metadata))
    error_message = "The trimmed entry must land in metadata['ssh-keys'] as its own line."
  }
}

run "user_data_parts_default_empty_no_user_data_metadata" {
  command = plan

  variables {
    ssh_keys = []
    # attached_disks default []; user_data_parts default []
  }

  assert {
    condition     = output.test_cloud_init_user_data == null
    error_message = "With no disk and no user_data_parts, test_cloud_init_user_data must be null (metadata['user-data'] key absent)."
  }
}

run "user_data_parts_default_with_disk_renders_auto_part_only" {
  command = plan

  variables {
    ssh_keys = []
    attached_disks = [
      { disk_id = "fake-id", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition     = output.test_cloud_init_user_data != null
    error_message = "Disk enabled must produce a cloud-init bundle."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "data")
    error_message = "Auto-injected disk part must include the caller device_name label."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "virtio-data")
    error_message = "Auto-injected disk part must reference /dev/disk/by-id/virtio-data."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "00-attached-disks.yaml")
    error_message = "Module-managed disk part must use filename prefix '00-attached-disks.yaml'."
  }
}

run "user_data_parts_appended_to_bundle" {
  command = plan

  variables {
    ssh_keys = []
    attached_disks = [
      { disk_id = "fake-id", device_name = "data", mount_path = "/var/lib/data" }
    ]
    user_data_parts = [
      <<-EOT
        #cloud-config
        runcmd:
          - echo "hello from user part zero"
      EOT
    ]
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "00-attached-disks.yaml")
    error_message = "Bootstrap filename '00-attached-disks.yaml' must be present."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "10-user-0.yaml")
    error_message = "First user part must use filename prefix '10-user-0.yaml'."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "hello from user part zero")
    error_message = "User part content must pass through verbatim."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "mount -a")
    error_message = "Bootstrap runcmd 'mount -a' must still appear."
  }
}

run "user_data_parts_multiple_parts_filename_indices" {
  command = plan

  variables {
    ssh_keys = []
    user_data_parts = [
      "#cloud-config\nruncmd:\n  - echo FIRST",
      "#cloud-config\nruncmd:\n  - echo SECOND",
      "#cloud-config\nruncmd:\n  - echo THIRD",
    ]
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "10-user-0.yaml")
    error_message = "First user part must have filename '10-user-0.yaml'."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "11-user-1.yaml")
    error_message = "Second user part must have filename '11-user-1.yaml'."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "12-user-2.yaml")
    error_message = "Third user part must have filename '12-user-2.yaml'."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "echo FIRST")
    error_message = "User part 0 content must appear verbatim."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "echo SECOND")
    error_message = "User part 1 content must appear verbatim."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "echo THIRD")
    error_message = "User part 2 content must appear verbatim."
  }
}

run "user_data_parts_validation_rejects_missing_header" {
  command = plan

  variables {
    ssh_keys = []
    user_data_parts = [
      "runcmd:\n  - echo no-header"
    ]
  }

  expect_failures = [var.user_data_parts]
}

run "user_data_parts_validation_rejects_shellscript_header" {
  command = plan

  variables {
    ssh_keys = []
    user_data_parts = [
      "#!/bin/bash\necho 'shell script not allowed'"
    ]
  }

  expect_failures = [var.user_data_parts]
}

# Validates: switching a live host from default_ingress to a composed
#   ingress_ports set (garuda #210: drop TCP 80/443 and UDP 0-65535 from the
#   internet) updates the security group in place and leaves the VM alone.
# Code: main.tf::yandex_vpc_security_group.this, yandex_compute_instance.this (security_group_ids).
# Assertion: the SG keeps its name (same resource, rules changed) and the
#   instance id and SG binding are unchanged — nothing to replace. (Mock
#   providers generate ids per attribute, so the binding is checked by shape.)
# Method: Apply with default_ingress=true, then plan the switch on that state.
run "switch_default_ingress_off_baseline" {
  command = apply

  assert {
    condition     = length(yandex_vpc_security_group.this) == 1
    error_message = "the starting point is the default security group, as on a live site"
  }
}

run "contract_switch_default_ingress_off_keeps_instance_and_sg" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "TCP", port = 22, description = "ssh" },
      { protocol = "ICMP", description = "pmtu" },
    ]
    labels = { previous_instance_id = run.switch_default_ingress_off_baseline.instance_id }
  }

  assert {
    condition     = length(yandex_vpc_security_group.this) == 1 && yandex_vpc_security_group.this[0].name == "${yandex_compute_instance.this.name}-sg"
    error_message = "the same security group (name derived from the instance name) must be updated, no destroy/create"
  }

  # sg_enabled stays true on both sides, so effective_sg_ids (the instance's
  # binding) is the same list: the SG id is the instance's only change-free input.
  assert {
    condition     = length(yandex_compute_instance.this.network_interface[0].security_group_ids) == 1
    error_message = "the instance must stay bound to exactly the module's security group"
  }

  assert {
    condition     = yandex_compute_instance.this.id == var.labels.previous_instance_id
    error_message = "the instance must not be replaced or touched by an ingress change"
  }
}
