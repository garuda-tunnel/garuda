# Contract tests for modules/gcp_compute_host. Uses mock_provider so no
# Google API calls are made. All runs are plan-only.

mock_provider "google" {}

variables {
  external_address = { address = "192.0.2.20", region = "us-central1", address_type = "EXTERNAL" }
  name             = "outer"
  project_id       = "test-project"
  region           = "us-central1"
  zone             = "us-central1-a"
  env_slug         = "test-env"
  ssh_keys         = []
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
    condition     = google_compute_instance.this.name == "garuda-test-env-outer"
    error_message = "Instance name must be prefix-env_slug-name"
  }

  assert {
    condition     = google_compute_instance.this.hostname == "test-env-outer.c.test-project.internal"
    error_message = "Hostname must embed env_slug; FQDN scoped to project's internal DNS zone"
  }
}

run "contract_default_ingress_creates_firewall_with_ssh_http_https_icmp" {
  command = plan

  assert {
    condition     = length(google_compute_firewall.this) == 1
    error_message = "Firewall must be created when default_ingress is true (default)"
  }

  assert {
    condition     = length(google_compute_firewall.this[0].allow) >= 4
    error_message = "Default ingress must include at least 4 allow blocks (SSH, HTTP, HTTPS, ICMP)"
  }
}

run "contract_default_ingress_false_no_firewall_when_empty_ingress" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports   = []
  }

  assert {
    condition     = length(google_compute_firewall.this) == 0
    error_message = "Firewall must not be created when default_ingress=false and ingress_ports empty"
  }
}

run "contract_ingress_ports_add_allow_blocks" {
  command = plan

  variables {
    ingress_ports = [
      { protocol = "UDP", port = 55824, description = "wg_uk" },
    ]
  }

  assert {
    condition     = length(google_compute_firewall.this[0].allow) >= 5
    error_message = "Ingress_ports entries must be added as extra allow blocks"
  }
}

# Validates: with default_ingress=false the caller composes the whole ingress
#   through ingress_ports, including ICMP (PMTU discovery), which carries no
#   port: the allow block is exactly { protocol = "icmp" }.
# Code: locals.tf::local.extra_allow_list (ports null when port is null).
# Assertion: the firewall holds exactly the caller's rules; the ICMP rule has
#   no ports and the source is the default 0.0.0.0/0.
# Method: Plan with default_ingress=false, SSH + UDP + ICMP in ingress_ports.
run "contract_ingress_ports_without_default_ingress_includes_portless_icmp" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "tcp", port = 22, description = "ssh" },
      { protocol = "udp", port = 52010, description = "mesh" },
      { protocol = "icmp", description = "pmtu" },
    ]
  }

  assert {
    condition = alltrue([
      for a in google_compute_firewall.this[0].allow :
      a.protocol == "icmp" ? a.ports == null : length(a.ports) == 1 && a.ports[0] == (a.protocol == "tcp" ? "22" : "52010")
    ])
    error_message = "every ingress_ports entry must map to one allow block; ICMP carries no ports"
  }

  assert {
    condition     = length(google_compute_firewall.this[0].allow) == 3
    error_message = "no default_ingress rule (HTTP, HTTPS, UDP 0-65535) may be added when default_ingress=false"
  }

  assert {
    condition     = toset(google_compute_firewall.this[0].source_ranges) == toset(["0.0.0.0/0"])
    error_message = "ingress_ports default to 0.0.0.0/0"
  }
}

# Validates: an ingress_ports entry without a port is refused for TCP and UDP
#   (the rule would silently mean "all ports").
# Code: variables.tf::var.ingress_ports validation.
# Assertion: plan fails on var.ingress_ports.
# Method: Plan with a port-less tcp rule, expect_failures.
run "contract_ingress_ports_reject_portless_tcp" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "tcp", description = "no port" },
    ]
  }

  expect_failures = [var.ingress_ports]
}

run "contract_attached_disk_attaches_caller_disk_id" {
  command = plan

  variables {
    attached_disks = [
      { disk_id = "projects/test-project/zones/us-central1-a/disks/my-existing-disk", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition = anytrue([
      for ad in google_compute_instance.this.attached_disk :
      ad.source == "projects/test-project/zones/us-central1-a/disks/my-existing-disk"
    ])
    error_message = "Caller disk must be attached as attached_disk.source verbatim."
  }
}

run "contract_cloud_init_mounts_caller_disk_at_caller_path" {
  command = plan

  variables {
    attached_disks = [
      { disk_id = "projects/p/zones/z/disks/d", device_name = "data", mount_path = "/var/lib/data" }
    ]
  }

  assert {
    condition     = can(regex("/var/lib/data", google_compute_instance.this.metadata["user-data"]))
    error_message = "Caller-supplied mount_path must appear in rendered cloud-init user-data"
  }

  assert {
    condition     = can(regex("google-data", google_compute_instance.this.metadata["user-data"]))
    error_message = "Stable /dev/disk/by-id/google-<device_name> path must appear in user-data"
  }
}

run "contract_metadata_user_keys_merge_over_managed" {
  command = apply

  variables {
    metadata = { "block-project-ssh-keys" = "true" }
  }

  assert {
    condition     = google_compute_instance.this.metadata["block-project-ssh-keys"] == "true"
    error_message = "User metadata keys must flow through to the instance"
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 ", google_compute_instance.this.metadata["ssh-keys"]))
    error_message = "Managed ssh-keys metadata must still be present alongside user metadata"
  }
}

run "contract_connection_data_output_shape" {
  command = apply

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

  assert {
    condition     = output.connection_data.ssh_private_key != null
    error_message = "connection_data.ssh_private_key must be populated (module always generates a keypair)"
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
      { disk_id = "projects/p/zones/z/disks/d", device_name = "data", mount_path = "/var/lib/data" }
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

run "contract_connection_data_carries_instance_token" {
  command = plan

  assert {
    condition     = output.connection_data.instance_token == output.instance_self_link
    error_message = "connection_data.instance_token must equal output.instance_self_link so VM recreation propagates to downstream replacement triggers"
  }
}

run "contract_instance_id_is_numeric" {
  command = plan

  assert {
    condition     = output.instance_id == google_compute_instance.this.instance_id
    error_message = "instance_id output must be the numeric GCE instance id, not the self_link"
  }
}

run "contract_ssh_keys_accepts_ecdsa_and_sk_keytypes" {
  command = plan

  variables {
    ssh_keys = [
      "alice:ecdsa-sha2-nistp256 AAAE2VjZHNhLXNoYTItbmlzdHAyNTYtest alice@host",
      "bob:sk-ssh-ed25519@openssh.com AAAAC3NzaC1lZDI1NTE5test bob@host",
      "carol:sk-ecdsa-sha2-nistp256@openssh.com AAAAtest carol@host",
    ]
  }

  assert {
    condition     = can(regex("alice:ecdsa-sha2-nistp256 ", output.test_ssh_keys_metadata))
    error_message = "ecdsa-sha2-nistp256 keys must be accepted in ssh_keys"
  }

  assert {
    condition     = can(regex("bob:sk-ssh-ed25519@openssh.com ", output.test_ssh_keys_metadata))
    error_message = "sk-ssh-ed25519 hardware keys must be accepted in ssh_keys"
  }

  assert {
    condition     = can(regex("carol:sk-ecdsa-sha2-nistp256@openssh.com ", output.test_ssh_keys_metadata))
    error_message = "sk-ecdsa hardware keys must be accepted in ssh_keys"
  }
}

run "contract_ssh_public_key_accepts_ecdsa_and_sk_keytypes" {
  command = plan

  variables {
    ssh_keys       = []
    ssh_public_key = "sk-ssh-ed25519@openssh.com AAAAC3NzaC1lZDI1NTE5testsk stand@example.net"
  }

  assert {
    condition     = can(regex("garuda:sk-ssh-ed25519@openssh.com ", output.test_ssh_keys_metadata))
    error_message = "ssh_public_key must accept sk-* hardware keys"
  }
}

run "contract_boot_image_is_var_image" {
  command = plan

  variables {
    ssh_keys = []
  }

  assert {
    condition     = output.test_boot_image == var.image
    error_message = "boot disk must use var.image verbatim"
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

run "contract_ssh_public_key_external_replaces_generated_key" {
  command = plan

  variables {
    ssh_keys       = []
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net"
  }

  assert {
    condition     = length(tls_private_key.admin) == 0
    error_message = "An external ssh_public_key must not create tls_private_key.admin."
  }

  assert {
    condition     = output.connection_data.ssh_private_key == null
    error_message = "connection_data.ssh_private_key must be null when ssh_public_key is set — key content never leaves the caller."
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal", output.test_ssh_keys_metadata))
    error_message = "The external key must be seeded for var.ssh_user in metadata['ssh-keys']."
  }
}

run "contract_ssh_public_key_null_keeps_generated_key" {
  command = plan

  variables {
    ssh_keys = []
  }

  assert {
    condition     = length(tls_private_key.admin) == 1
    error_message = "Without ssh_public_key the module must keep generating its keypair."
  }

  assert {
    condition     = output.connection_data.ssh_private_key != null
    error_message = "connection_data.ssh_private_key must stay populated when ssh_public_key is null (existing behaviour)."
  }
}

run "contract_ssh_public_key_validation_rejects_malformed" {
  command = plan

  variables {
    ssh_keys       = []
    ssh_public_key = "not-a-public-key"
  }

  expect_failures = [var.ssh_public_key]
}

# Validates: ssh_public_key must be a single line.
# Code: variables.tf::ssh_public_key (validation), locals.tf::managed_public_key
# Assertion: A key with an embedded newline followed by a second "user:key" line
#   fails variable validation. The old regex was anchored only at the start, so
#   such a value passed and injected the extra line into metadata['ssh-keys'].
# Method: Plan with a two-line value and expect the variable failure.
run "contract_ssh_public_key_validation_rejects_embedded_newline" {
  command = plan

  variables {
    ssh_keys       = []
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net\nroot:ssh-ed25519 AAAAevilkey evil@host"
  }

  expect_failures = [var.ssh_public_key]
}

# Validates: A trailing newline on ssh_public_key is legitimate and trimmed.
# Code: variables.tf::ssh_public_key (validation), locals.tf::managed_public_key
# Assertion: The value file("...pub") returns (ends in "\n") passes validation,
#   and metadata['ssh-keys'] holds exactly one line for var.ssh_user with no
#   line break inside it.
# Method: Plan with a trailing-newline key; assert the plan is accepted and the
#   metadata line is intact.
run "contract_ssh_public_key_accepts_trailing_newline" {
  command = plan

  variables {
    ssh_keys       = []
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net\n"
  }

  assert {
    condition     = !strcontains(output.test_ssh_keys_metadata, "\r")
    error_message = "A trailing newline must be trimmed, not written into metadata['ssh-keys']."
  }

  assert {
    condition     = length(regexall("\n", output.test_ssh_keys_metadata)) == 0
    error_message = "With no ssh_keys, metadata['ssh-keys'] must be exactly one line."
  }

  assert {
    condition     = can(regex("garuda:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net", output.test_ssh_keys_metadata))
    error_message = "The trimmed external key must be seeded for var.ssh_user in metadata['ssh-keys']."
  }
}

run "user_data_parts_default_empty_no_user_data_metadata" {
  command = plan

  variables {
    ssh_keys = []
  }

  assert {
    condition     = output.test_cloud_init_user_data == null
    error_message = "With no disk and no user_data_parts, test_cloud_init_user_data must be null."
  }
}

run "user_data_parts_default_with_disk_renders_auto_part_only" {
  command = plan

  variables {
    ssh_keys       = []
    attached_disks = [{ disk_id = "projects/p/zones/z/disks/d", device_name = "data", mount_path = "/var/lib/data" }]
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
    condition     = strcontains(output.test_cloud_init_user_data, "google-data")
    error_message = "Auto-injected disk part must reference /dev/disk/by-id/google-data."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "00-attached-disks.yaml")
    error_message = "Module-managed disk part must use filename prefix '00-attached-disks.yaml'."
  }
}

run "user_data_parts_appended_to_bundle" {
  command = plan

  variables {
    ssh_keys       = []
    attached_disks = [{ disk_id = "projects/p/zones/z/disks/d", device_name = "data", mount_path = "/var/lib/data" }]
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
    error_message = "Auto-injected disk part filename must be present."
  }

  assert {
    condition     = strcontains(output.test_cloud_init_user_data, "10-user-0.yaml")
    error_message = "First user part must use filename '10-user-0.yaml'."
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
#   internet) updates the firewall in place and leaves the VM alone.
# Code: main.tf::google_compute_firewall.this, google_compute_instance.this (instance_tags).
# Assertion: the firewall keeps its name and target tag (same resource, allow
#   blocks changed) and the instance id and tags are unchanged — nothing to
#   replace.
# Method: Apply with default_ingress=true, then plan the switch on that state.
run "switch_default_ingress_off_baseline" {
  command = apply

  assert {
    condition     = length(google_compute_firewall.this) == 1
    error_message = "the starting point is the default firewall, as on a live site"
  }
}

run "contract_switch_default_ingress_off_keeps_instance_and_firewall" {
  command = plan

  variables {
    default_ingress = false
    ingress_ports = [
      { protocol = "tcp", port = 22, description = "ssh" },
      { protocol = "icmp", description = "pmtu" },
    ]
    labels = { previous_instance_id = run.switch_default_ingress_off_baseline.instance_id }
  }

  assert {
    condition     = length(google_compute_firewall.this) == 1 && google_compute_firewall.this[0].name == "garuda-fw-${google_compute_instance.this.name}"
    error_message = "the same firewall (name and tag derived from the instance name) must be updated, no destroy/create"
  }

  assert {
    condition     = output.instance_id == var.labels.previous_instance_id
    error_message = "the instance must not be replaced or touched by an ingress change"
  }
}
