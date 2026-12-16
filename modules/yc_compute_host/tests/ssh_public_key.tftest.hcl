# Caller-owned SSH public key contracts, with no Yandex Cloud API calls.
mock_provider "yandex" {}

variables {
  name             = "host"
  subnet_id        = "test-subnet"
  env_slug         = "test-env"
  ssh_keys         = []
  external_address = { external_ipv4_address = [{ address = "192.0.2.20", zone_id = "ru-central1-d" }] }
}

# Validates: An external ssh_public_key seeds var.ssh_user without generating key material.
# Code: main.tf::tls_private_key.admin, locals.tf::ssh_keys_metadata, outputs.tf::connection_data
# Assertion: No tls_private_key is created, connection_data.ssh_private_key is null, and
#   metadata['ssh-keys'] carries `<ssh_user>:<ssh_public_key>` verbatim. Without this the
#   stand private key would have to cross the module boundary and land in state.
# Method: Plan with ssh_public_key and a non-default ssh_user, inspect resources and outputs.
run "external_key_no_keypair" {
  command = plan

  variables {
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net"
    ssh_user       = "ubuntu"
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
    condition     = output.connection_data.user == "ubuntu"
    error_message = "connection_data.user must follow var.ssh_user."
  }

  assert {
    condition     = can(regex("ubuntu:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net", output.test_ssh_keys_metadata))
    error_message = "The external key must be seeded for var.ssh_user in metadata['ssh-keys']."
  }
}

# Validates: The external key reaches the instance metadata merged with var.ssh_keys.
# Code: locals.tf::managed_metadata, locals.tf::ssh_keys_metadata
# Assertion: yandex_compute_instance.this.metadata["ssh-keys"] holds both the external
#   key line and the operator entry.
# Method: Plan with both ssh_public_key and ssh_keys, inspect the instance metadata.
run "external_key_merged_with_ssh_keys" {
  command = plan

  variables {
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal stand@example.net"
    ssh_user       = "ubuntu"
    ssh_keys       = ["operator:ssh-ed25519 AAAAtestkeyoperator operator@host"]
  }

  assert {
    condition     = can(regex("ubuntu:ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexternalexternal", yandex_compute_instance.this.metadata["ssh-keys"]))
    error_message = "The external key line must reach the instance ssh-keys metadata."
  }

  assert {
    condition     = can(regex("operator:ssh-ed25519 AAAAtestkeyoperator operator@host", yandex_compute_instance.this.metadata["ssh-keys"]))
    error_message = "var.ssh_keys entries must coexist with the external key line."
  }
}

# Validates: A null ssh_public_key keeps the module-generated keypair (default behaviour).
# Code: main.tf::tls_private_key.admin, outputs.tf::connection_data
# Assertion: Exactly one tls_private_key is created and connection_data.ssh_private_key is populated.
# Method: Apply (not plan): tls_private_key.private_key_openssh is unknown until apply, so
#   the non-null check is meaningful only against an applied state.
run "null_keeps_generated_key" {
  command = apply

  assert {
    condition     = length(tls_private_key.admin) == 1
    error_message = "Without ssh_public_key the module must keep generating its keypair."
  }

  assert {
    condition     = output.connection_data.ssh_private_key != null
    error_message = "connection_data.ssh_private_key must stay populated when ssh_public_key is null (existing behaviour)."
  }
}

# Validates: ssh_public_key is format-validated.
# Code: variables.tf::ssh_public_key
# Assertion: A value that is not an OpenSSH public key line fails variable validation.
# Method: Plan with a malformed key and expect the variable failure.
run "reject_malformed_key" {
  command = plan

  variables {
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
run "reject_embedded_newline_key" {
  command = plan

  variables {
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
run "accepts_trailing_newline_key" {
  command = plan

  variables {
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
