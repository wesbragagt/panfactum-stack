variable "name_prefix" {
  description = "Short IAM resource name prefix, without a trailing hyphen. Defaults to the first 24 characters of cluster_name."
  type        = string
  default     = null
  validation {
    condition     = var.name_prefix == null || can(regex("^[A-Za-z0-9+=,.@_-]{1,24}$", var.name_prefix))
    error_message = "name_prefix must be 1-24 IAM-compatible characters so generated role and profile names fit AWS limits."
  }
}

variable "cluster_name" {
  description = "Name of the existing self-managed Talos Kubernetes cluster"
  type        = string
  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", var.cluster_name))
    error_message = "cluster_name must be 1-100 letters, digits, dots, underscores or hyphens, beginning with a letter or digit."
  }
}

variable "ecr_cache_prefixes" {
  description = "First-import/create access to existing account/region pull-through cache prefixes. Defaults to all five prefixes; pass [] for read-only pulls."
  type        = set(string)
  default     = ["github", "docker-hub", "quay", "kubernetes", "ecr-public"]
  validation {
    condition     = alltrue([for prefix in var.ecr_cache_prefixes : contains(["github", "docker-hub", "quay", "kubernetes", "ecr-public"], prefix)])
    error_message = "Only the five established pull-through cache prefixes are allowed."
  }
}

variable "controller_instance_profile_enabled" {
  description = "Create the ECR-only controller instance profile. aws_kube_talos sets it on each controller through controller_instance_profile."
  type        = bool
  default     = false
}

variable "controller_additional_ecr_repositories" {
  description = "Opt-in read-only access for the controller to these exact same-account/region repository names. Does not grant cache import, repository creation or image push."
  type        = set(string)
  default     = []
  validation {
    condition = alltrue([for name in var.controller_additional_ecr_repositories :
      length(name) >= 2 && length(name) <= 256 && can(regex("^[a-z0-9]+([._/-][a-z0-9]+)*$", name))
    ])
    error_message = "Use exact lowercase ECR repository names without wildcards or ARNs."
  }
}
