mock_provider "vault" {}

variables {
  iam_login = { issuer = "https://example.tokens.sts.global.api.aws", pki_audience = "test/talos-pki" }
  principal_groups = {
    "arn:aws:iam::123456789012:user/reader"            = "pf:readers"
    "arn:aws:iam::123456789012:user/restricted-reader" = "pf:restricted-readers"
    "arn:aws:iam::123456789012:root"                   = "pf:superusers"
    "arn:aws:iam::123456789012:user/unmapped"          = "pf:other"
  }
}

run "each_principal_binds_only_its_group_role" {
  command = plan

  assert {
    condition     = keys(vault_jwt_auth_backend_role.talos) == ["os:admin", "os:reader"]
    error_message = "Only roles with principals get an auth role."
  }
  assert {
    condition     = alltrue([for r in values(vault_jwt_auth_backend_role.talos) : length(distinct(values(r.bound_claims))) == 1])
    error_message = "sub and the STS principal_id claim must bind the same ARNs."
  }
  assert {
    condition     = vault_jwt_auth_backend_role.talos["os:reader"].bound_claims["sub"] == "arn:aws:iam::123456789012:user/reader,arn:aws:iam::123456789012:user/restricted-reader"
    error_message = "Groups sharing a role must merge into one auth role."
  }
  assert {
    condition     = vault_jwt_auth_backend_role.talos["os:admin"].bound_claims["sub"] == "arn:aws:iam::123456789012:root"
    error_message = "The admin role must bind only the superuser ARN."
  }
}

run "each_policy_grants_one_sign_path" {
  command = plan

  assert {
    condition     = alltrue([for role, d in data.vault_policy_document.talos : length(d.rule) == 1 && d.rule[0].path == "pki-talos/sign/${replace(role, ":", "-")}" && d.rule[0].capabilities == tolist(["update"])])
    error_message = "Each policy must allow only update on its own sign path."
  }
}

run "role_signs_only_the_callers_alias_name" {
  command = plan

  assert {
    condition = alltrue([for r in values(vault_pki_secret_backend_role.talos) :
      r.allow_any_name == false && r.allowed_domains_template == true && length(r.allowed_domains) == 1 && strcontains(one(r.allowed_domains), "{{identity.entity.aliases.")
    ])
    error_message = "A role must sign only the CN templated from the caller's JWT alias."
  }
}

run "role_refuses_localhost_names" {
  command = plan

  assert {
    condition     = alltrue([for r in values(vault_pki_secret_backend_role.talos) : r.allow_localhost == false])
    error_message = "allow_localhost defaults to true and would sign CN=localhost."
  }
}

run "role_refuses_email_form_names" {
  command = plan

  assert {
    condition     = alltrue([for r in values(vault_pki_secret_backend_role.talos) : !contains(r.cn_validations, "email")])
    error_message = "The email form matches only the part after @, so it would sign x@<principal ARN>."
  }
}

run "rejects_impersonator" {
  command = plan
  variables {
    group_roles = { "pf:superusers" = { role = "os:impersonator", ttl = 900 } }
  }
  expect_failures = [var.group_roles]
}

run "rejects_ttl_over_24h" {
  command = plan
  variables {
    group_roles = { "pf:superusers" = { role = "os:admin", ttl = 25 * 60 * 60 } }
  }
  expect_failures = [var.group_roles]
}

run "rejects_shared_role_with_different_ttls" {
  command = plan
  variables {
    group_roles = {
      "pf:readers"            = { role = "os:reader", ttl = 3600 }
      "pf:restricted-readers" = { role = "os:reader", ttl = 7200 }
    }
  }
  expect_failures = [var.group_roles]
}

run "rejects_comma_in_arn" {
  command = plan
  variables {
    principal_groups = { "arn:aws:iam::123456789012:user/a,b" = "pf:readers" }
  }
  expect_failures = [var.principal_groups]
}
