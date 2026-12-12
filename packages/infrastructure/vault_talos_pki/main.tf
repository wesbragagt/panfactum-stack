terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "5.13.0"
    }
  }
}

locals {
  # NOTE: Generating a root cannot exceed the mount max lease, so the mount max equals the CA lifetime and role max_ttl caps each leaf.
  ca_ttl_seconds = 10 * 365 * 24 * 60 * 60
  # NOTE: A role with no principals is omitted because an empty bound_claims list would not restrict the login.
  roles = {
    for role, r in {
      for role in distinct([for g in values(var.group_roles) : g.role]) : role => {
        name = replace(role, ":", "-")
        ttl  = one(distinct([for g in values(var.group_roles) : g.ttl if g.role == role]))
        arns = sort([for arn, group in var.principal_groups : arn if try(var.group_roles[group].role, null) == role])
      }
    } : role => r if length(r.arns) > 0
  }
}

/***************************************
* PKI
***************************************/

resource "vault_mount" "pki" {
  path                      = var.pki_path
  type                      = "pki"
  description               = "Talos client certificate CA"
  default_lease_ttl_seconds = 60 * 60
  max_lease_ttl_seconds     = local.ca_ttl_seconds
}

resource "vault_pki_secret_backend_root_cert" "ca" {
  backend              = vault_mount.pki.path
  type                 = "internal"
  common_name          = "talos-client-ca"
  ttl                  = tostring(local.ca_ttl_seconds)
  key_type             = "ed25519"
  exclude_cn_from_sans = true
}

resource "vault_pki_secret_backend_role" "talos" {
  for_each      = local.roles
  backend       = vault_mount.pki.path
  name          = each.value.name
  issuer_ref    = vault_pki_secret_backend_root_cert.ca.issuer_id
  key_type      = "ed25519"
  organization  = [each.key]
  client_flag   = true
  server_flag   = false
  ext_key_usage = ["ClientAuth"]
  key_usage     = ["DigitalSignature"]
  # NOTE: The only name the role signs is the caller's JWT entity alias, which is the IAM principal ARN from user_claim "sub", so a principal cannot request another principal's CN.
  allow_any_name     = false
  allow_bare_domains = true
  allow_localhost    = false
  # NOTE: With "email" enabled, a CN containing "@" is matched only on the part after it, so "x@<arn>" would sign. Omitting it also refuses any principal ARN containing "@".
  cn_validations           = ["hostname"]
  allowed_domains_template = true
  allowed_domains          = ["{{identity.entity.aliases.${vault_jwt_auth_backend.sts.accessor}.name}}"]
  enforce_hostnames        = false
  allow_ip_sans            = false
  no_store                 = true
  generate_lease           = false
  ttl                      = tostring(each.value.ttl)
  max_ttl                  = tostring(each.value.ttl)
}

/***************************************
* Policies
***************************************/

data "vault_policy_document" "talos" {
  for_each = local.roles
  rule {
    path         = "${vault_mount.pki.path}/sign/${each.value.name}"
    capabilities = ["update"]
    description  = "sign a Talos ${each.key} client CSR"
  }
}

resource "vault_policy" "talos" {
  for_each = local.roles
  name     = "${var.pki_path}-${each.value.name}"
  policy   = data.vault_policy_document.talos[each.key].hcl
}

/***************************************
* AWS STS web identity login
***************************************/

resource "vault_jwt_auth_backend" "sts" {
  path               = var.auth_path
  type               = "jwt"
  description        = "AWS STS web identity tokens for Talos client certificates"
  oidc_discovery_url = var.iam_login.issuer
  bound_issuer       = var.iam_login.issuer
}

resource "vault_jwt_auth_backend_role" "talos" {
  for_each        = local.roles
  backend         = vault_jwt_auth_backend.sts.path
  role_name       = each.value.name
  role_type       = "jwt"
  user_claim      = "sub"
  bound_audiences = [var.iam_login.pki_audience]
  # NOTE: The JSON pointer escapes the slashes in the STS claim key "https://sts.amazonaws.com/" per RFC 6901.
  bound_claims = {
    "sub"                                         = join(",", each.value.arns)
    "/https:~1~1sts.amazonaws.com~1/principal_id" = join(",", each.value.arns)
  }
  bound_claims_type       = "string"
  token_policies          = [vault_policy.talos[each.key].name]
  token_no_default_policy = true
  token_type              = "batch"
  token_ttl               = 300
  token_max_ttl           = 300
  token_explicit_max_ttl  = 300
}
