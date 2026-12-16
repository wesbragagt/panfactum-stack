variable "repository" {
  description = "GitHub repository (owner/name) that holds the Terragrunt modules and image sources. Its pull requests are planned, and its pushes to main apply deploys and publish builds."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.repository))
    error_message = "repository must be owner/name."
  }
}

variable "deploys" {
  description = "Terragrunt modules to apply on pushes to main and plan on pull requests. dir is the module directory relative to the repository root. paths adds globs whose changes also select the deploy. timeout limits each apply run."
  default     = {}
  type = map(object({
    dir     = string
    paths   = optional(list(string), [])
    timeout = optional(string, "20m")
  }))

  # NOTE: dispatch names plan Workflows tf-plan-<key>-<7 SHA characters>-<12 hex>, which must fit the 63 character label value limit.
  validation {
    condition     = alltrue([for key in keys(var.deploys) : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", key)) && length(key) <= 34])
    error_message = "Each deploys key must be kebab-case and at most 34 characters."
  }

  validation {
    condition     = alltrue([for deploy in values(var.deploys) : can(regex("^environments(/[A-Za-z0-9_-]+)+$", deploy.dir))])
    error_message = "Each deploys dir must be a directory under environments/ made of letters, digits, '_' and '-'."
  }

  # NOTE: Argo evaluates {{ in WorkflowTemplate strings, and the Sensor script embeds the globs in a Lua long string.
  validation {
    condition     = alltrue(flatten([for deploy in values(var.deploys) : [for path in deploy.paths : can(regex("^[A-Za-z0-9_.*?/-]+$", path))]]))
    error_message = "Each deploys paths entry must be a glob made of letters, digits and '_.*?/-'."
  }

  # NOTE: the apply gets the timeout minus 5 minutes for clone and select, so OpenTofu can release the state lock before the deadline.
  validation {
    condition = alltrue([for deploy in values(var.deploys) :
      can(regex("^([0-9]+h)?([0-9]+m)?$", deploy.timeout)) && deploy.timeout != "" &&
      sum(concat([0], [for part in regexall("([0-9]+)([hm])", deploy.timeout) : tonumber(part[0]) * (part[1] == "h" ? 3600 : 60)])) >= 600
    ])
    error_message = "Each deploys timeout must be hours and minutes such as 20m or 1h30m, at least 10m."
  }
}

variable "build" {
  description = "Images published on pushes to main. Each key creates ECR repository <key> and publishes <repository_url>:<sha> when a push changes a file under paths; empty paths match every push."
  default     = {}
  type = map(object({
    context    = string
    dockerfile = string
    platforms  = list(string)
    paths      = optional(list(string), [])
  }))

  # NOTE: the key names WorkflowTemplate trusted-build-<key> and its Workflows trusted-build-<key>-<12 SHA characters>,
  # which must fit the 63 character label value limit.
  validation {
    condition     = alltrue([for key in keys(var.build) : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", key)) && length(key) <= 36])
    error_message = "Each build key must be kebab-case and at most 36 characters."
  }

  validation {
    condition = alltrue(flatten([for image in values(var.build) : [
      image.context == "." || can(regex("^([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$", image.context)),
      can(regex("^([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$", image.dockerfile)),
      [for part in concat(split("/", image.context), split("/", image.dockerfile)) : !contains(["..", ".git"], part)],
      image.context == "." || !contains(split("/", image.context), "."),
      !contains(split("/", image.dockerfile), "."),
    ]]))
    error_message = "Each build context and dockerfile must be a repository-relative path without '.', '..' or '.git' parts."
  }

  validation {
    condition = alltrue([for image in values(var.build) :
      length(image.platforms) > 0 && length(distinct(image.platforms)) == length(image.platforms) &&
      length(setsubtract(image.platforms, ["linux/amd64", "linux/arm64"])) == 0
    ])
    error_message = "Each build platforms must be a unique, non-empty list of linux/amd64 and linux/arm64."
  }
}

variable "webhook_domain" {
  description = "Public hostname of the GitHub webhook. The module routes POST https://<webhook_domain>/github to the EventSource and registers that URL on the repository."
  type        = string

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.webhook_domain))
    error_message = "webhook_domain must be a lowercase hostname."
  }
}

variable "github_app" {
  description = "GitHub App installed on repository: app_id, installation_id, private_key (PEM) and webhook_secret. Stored in Secret github-app and used to register the repository webhook."
  sensitive   = true
  type = object({
    app_id          = string
    installation_id = string
    private_key     = string
    webhook_secret  = string
  })
}

variable "argo_url" {
  description = "Argo Workflows UI URL used for check run links"
  type        = string
}

variable "terraform_applier" {
  description = "Kubernetes username that applies this module, from `kubectl auth whoami`. Only it may change the identity WorkflowTemplates, the Sensors and the script ConfigMaps."
  type        = string
}

variable "tf_state_bucket" {
  description = "S3 bucket of the Terragrunt state. PR plans read state under <bucket>/<repository name>/ and the provider cache."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]+[a-z0-9]$", var.tf_state_bucket))
    error_message = "tf_state_bucket must be an S3 bucket name."
  }
}

variable "oidc_provider_arn" {
  description = "Cluster OIDC provider ARN for the workflow and build IAM roles"
  type        = string
}

variable "oidc_issuer_url" {
  description = "Cluster OIDC issuer URL for the workflow and build IAM roles"
  type        = string
}

variable "kube_api_server" {
  description = "The Kubernetes API server used by the event bus Helm provider"
  type        = string
}

variable "kube_config_context" {
  description = "The kubeconfig context used by the event bus Helm provider"
  type        = string
}

variable "pull_through_cache_enabled" {
  description = "Whether to use the ECR pull through cache for the NATS images"
  type        = bool
  default     = false
}
