variable "iam_login" {
  description = "The iam_login output of aws_kube_talos. The module reads its STS issuer and its PKI audience, which the Kubernetes API does not accept."
  type = object({
    issuer       = string
    pki_audience = string
  })
}

variable "principal_groups" {
  description = "Map of IAM principal ARN to Panfactum group, as the iam_login_role_groups output of aws_kube_talos."
  type        = map(string)

  validation {
    # NOTE: The vault provider splits bound_claims values on commas, and IAM names may contain commas, so such an ARN would bind a different principal.
    condition     = alltrue([for arn in keys(var.principal_groups) : !strcontains(arn, ",")])
    error_message = "Principal ARNs must not contain a comma."
  }
}

variable "group_roles" {
  description = "Map of Panfactum group to the Talos role its principals may sign for and the certificate lifetime in seconds. Groups that share a role must share the lifetime."
  type = map(object({
    role = string
    ttl  = number
  }))
  default = {
    "pf:superusers"         = { role = "os:admin", ttl = 15 * 60 }
    "pf:admins"             = { role = "os:operator", ttl = 60 * 60 }
    "pf:readers"            = { role = "os:reader", ttl = 8 * 60 * 60 }
    "pf:restricted-readers" = { role = "os:reader", ttl = 8 * 60 * 60 }
  }

  validation {
    # NOTE: os:impersonator lets the holder claim any role, so it must never be issuable.
    condition     = alltrue([for g in values(var.group_roles) : contains(["os:reader", "os:operator", "os:admin", "os:etcd:backup"], g.role)])
    error_message = "Each role must be os:reader, os:operator, os:admin or os:etcd:backup."
  }

  validation {
    condition     = alltrue([for g in values(var.group_roles) : g.ttl > 0 && g.ttl <= 24 * 60 * 60])
    error_message = "Each ttl must be between 1 second and 24 hours."
  }

  validation {
    condition     = alltrue([for r in distinct([for g in values(var.group_roles) : g.role]) : length(distinct([for g in values(var.group_roles) : g.ttl if g.role == r])) == 1])
    error_message = "Groups that share a role must share the ttl."
  }
}

variable "pki_path" {
  description = "Mount path of the Talos client PKI. Never an existing PKI mount."
  type        = string
  default     = "pki-talos"
}

variable "auth_path" {
  description = "Mount path of the JWT auth method that accepts AWS STS web identity tokens."
  type        = string
  default     = "jwt-talos"
}
