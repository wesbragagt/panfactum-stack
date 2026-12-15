variable "repositories" {
  description = "GitHub repositories Renovate scans, as owner/name. All must belong to the GitHub App installation's account."
  type        = list(string)

  validation {
    condition     = length(var.repositories) > 0 && alltrue([for repo in var.repositories : can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", repo))])
    error_message = "repositories must be a non-empty list of owner/name values."
  }

  validation {
    condition     = length(distinct([for repo in var.repositories : split("/", repo)[0]])) <= 1
    error_message = "repositories must share one owner because one installation token covers one account."
  }
}

variable "preset" {
  description = "Update policy: conservative (weekly PRs, no automerge), security (patch updates and vulnerability fixes only, no automerge), balanced (automerge minor and patch after 3 days and passing checks) or aggressive (one grouped non-major PR, automerged on passing checks)"
  type        = string
  default     = "conservative"

  validation {
    condition     = contains(["conservative", "security", "balanced", "aggressive"], var.preset)
    error_message = "preset must be conservative, security, balanced or aggressive."
  }
}

variable "namespace" {
  description = "Namespace that holds the operator-synced github-app Secret (see kube_cicd scripts/sync-github-app-secret.sh)"
  type        = string
  default     = "cicd"
}

variable "cron_schedule" {
  description = "Cron schedule for Renovate runs"
  type        = string
  default     = "0 * * * *"
}

variable "pull_through_cache_enabled" {
  description = "Whether to pull the Renovate image through the ECR pull through cache"
  type        = bool
  default     = false
}
