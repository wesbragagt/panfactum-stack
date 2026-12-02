variable "service_account" {
  description = "The name of the cert-manager service account."
  type        = string
  default     = "cert-manager"
}

variable "namespace" {
  description = "The name of the cert-manager namespace."
  type        = string
  default     = "cert-manager"
}

variable "route53_zones" {
  description = "A mapping of public DNS domains managed by AWS to their configuration; cert-manager uses this to issue public-facing certificates."
  type = map(object({
    record_manager_role_arn = string
    zone_id                 = string
  }))
  default = {}
}

variable "cloudflare_zones" {
  description = "A list of public DNS domains managed by Cloudflare; cert-manager uses this to issue public-facing certificates."
  type        = list(string)
  default     = []
}

variable "cloudflare_api_token" {
  description = "Cloudflare API Token"
  type        = string
  sensitive   = true
  default     = null
}

variable "alert_email" {
  description = "An email that will receive certificate alerts."
  type        = string
}

variable "vault_internal_url" {
  description = "The url to the vault instance for internal cert issuance"
  type        = string
}

variable "aws_iam_ip_allow_list" {
  description = "A list of IPs that can use the service account token to authenticate with AWS API"
  type        = list(string)
  default     = []
}

variable "kube_domain" {
  description = "The domain under which cluster utilities have subdomains registered."
  type        = string
}

variable "oidc_provider_arn" {
  description = "Existing OIDC provider ARN; null retains EKS discovery."
  type        = string
  default     = null
}

variable "oidc_issuer_url" {
  description = "Existing OIDC issuer URL paired with its ARN."
  type        = string
  default     = null
}

variable "ip_restrictions_enabled" {
  description = "Enable source-IP deny policies."
  type        = bool
  default     = true
}

variable "cluster_subnet_ids" {
  description = "Explicit subnets for source-IP policy discovery."
  type        = set(string)
  default     = null
}

variable "kyverno_cel_policies_enabled" {
  description = "Compatibility input for existing callers. Kyverno policies always use CEL."
  type        = bool
  default     = true
  nullable    = false

  validation {
    condition     = var.kyverno_cel_policies_enabled
    error_message = "Kyverno policies require CEL. Remove this input or set it to true."
  }
}

variable "public_issuer_enabled" {
  description = "Create the public Let's Encrypt ClusterIssuer and the ingress-tls Certificate. Disable for clusters without public DNS; the internal Vault issuers are unaffected."
  type        = bool
  default     = true
}
