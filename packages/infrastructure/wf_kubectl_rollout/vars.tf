variable "name" {
  description = "The name of the WorkflowTemplate"
  type        = string
}

variable "namespace" {
  description = "The namespace where the WorkflowTemplate is deployed"
  type        = string
}

variable "workflow_service_account_namespace" {
  description = "The namespace whose service accounts are allowed to roll the target deployments. RoleBinding subject is system:serviceaccounts:<this>."
  type        = string
}

variable "target_namespace" {
  description = "The namespace containing the deployments to roll"
  type        = string
}

variable "deployments" {
  description = "Deployments to update via `kubectl set image`. Each entry names a deployment and the container within it."
  type = list(object({
    name      = string
    container = string
  }))
  validation {
    condition     = length(var.deployments) > 0
    error_message = "At least one deployment must be specified."
  }
}

variable "rollout_timeout_seconds" {
  description = "Per-deployment timeout for `kubectl rollout status`"
  type        = number
  default     = 600
}

variable "init_jobs" {
  description = "Jobs to run before the set-image/rollout step. Each entry clones image and env/envFrom from `inherit_from`'s container on the target deployment, swapping the tag to the pushed GIT_SHA."
  type = list(object({
    name = string
    inherit_from = object({
      deployment = string
      container  = string
    })
    command         = list(string)
    args            = optional(list(string), [])
    timeout_seconds = optional(number, 600)
  }))
  default = []
}

variable "memory_mb" {
  description = "Memory request for the rollout pod"
  type        = number
  default     = 100
}

variable "cpu_millicores" {
  description = "CPU request for the rollout pod"
  type        = number
  default     = 50
}

variable "pull_through_cache_enabled" {
  description = "Whether to use the ECR pull through cache for the rollout image"
  type        = bool
  default     = false
}

variable "image_repository" {
  description = "The image repository the deployments run, including the registry. The pushed git SHA is the tag."
  type        = string
}

variable "oidc_provider" {
  description = "Self-managed cluster OIDC provider for the workflow's IAM role. Null keeps EKS discovery."
  type = object({
    arn        = string
    issuer_url = string
  })
  default = null
}

variable "main_guard" {
  description = "Stops the workflow before any rollout unless git_sha is on main of code_repo (github.com/<owner>/<name>). Runs script as `sh <script> https://<code_repo> <git_sha>` with a read-only token minted from the GitHub App Secret in node_image. Null runs no check."
  type = object({
    script                 = string
    code_repo              = string
    github_app_secret_name = string
    node_image             = string
  })
  default = null
}
