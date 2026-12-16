variable "namespace" {
  description = "Namespace for the build WorkflowTemplates"
  type        = string
  default     = "cicd"
}

variable "pull_through_cache_enabled" {
  description = "Whether to use the ECR pull through cache for the build and NATS images"
  type        = bool
  default     = false
}

variable "kube_api_server" {
  description = "The Kubernetes API server used by the event bus Helm provider"
  type        = string
}

variable "kube_config_context" {
  description = "The kubeconfig context used by the event bus Helm provider"
  type        = string
}

# NOTE: the AMD builder is off by default because the cluster nodes are ARM64.
variable "arm_builder_enabled" {
  description = "Whether to build ARM64 images"
  type        = bool
  default     = true
}

variable "amd_builder_enabled" {
  description = "Whether to build AMD64 images"
  type        = bool
  default     = false
}

variable "oidc_provider_arn" {
  description = "Cluster OIDC provider ARN for the workflow and trusted-build IAM roles"
  type        = string
}

variable "oidc_issuer_url" {
  description = "Cluster OIDC issuer URL for the workflow and trusted-build IAM roles"
  type        = string
}

variable "checks" {
  description = "Pull request checks: repositories (owner/name) that may trigger them and the Argo UI URL used for check run links"
  type = object({
    repositories = list(string)
    argo_url     = string
  })

  validation {
    condition     = alltrue([for repo in var.checks.repositories : can(regex("^[^/]+/[^/]+$", repo))])
    error_message = "Each repository must be owner/name."
  }
}

variable "code_repo" {
  description = "Repository projects build from by default, github.com/<owner>/<name> with no protocol prefix. A project builds another repository through code_repo_override."
  type        = string
  default     = null

  validation {
    condition     = var.code_repo == null || can(regex("^github\\.com/[^/]+/[^/]+$", var.code_repo))
    error_message = "code_repo must be github.com/<owner>/<name>."
  }
}

variable "projects" {
  description = "Projects to build. Each project owns its ECR repository and a BuildKit build WorkflowTemplate. on_event.enabled adds a push Sensor, and rollout adds a build then kubectl rollout WorkflowTemplate."
  default     = {}
  type = map(object({
    code_repo_override = optional(string) # github.com/<owner>/<name>; builds this repository instead of code_repo
    build = object({
      image_repo         = string # ECR repository name created for this project
      dockerfile_path    = optional(string, "./Dockerfile")
      build_context      = optional(string, ".")
      args               = optional(map(string), {})
      secrets            = optional(map(string), {})
      push_image_enabled = optional(bool, true)
      cpu_millicores     = optional(number, 25)
      memory_mb          = optional(number, 150)
    })
    ecr = optional(object({
      is_immutable = optional(bool, true)
      # NOTE: ECR cannot keep a minimum image count alongside an age rule, so images expire by last pull;
      # every pod start on a fresh Spot node pulls the image and keeps it out of archive.
      pull_based_expiration = optional(object({
        days_until_archive = optional(number, 90)
        days_in_archive    = optional(number, 90) # AWS minimum
      }), {})
      additional_push_account_ids = optional(list(string), [])
      additional_pull_account_ids = optional(list(string), [])
    }), {})
    on_event = optional(object({
      enabled = optional(bool, false)      # Pushes to main build the pushed SHA; false means manual builds only, no push Sensor
      paths   = optional(list(string), []) # Globs matched against changed files; empty means every push triggers
    }), {})
    rollout = optional(object({
      target_namespace = string
      deployments = list(object({
        name      = string
        container = string
      }))
      rollout_timeout_seconds = optional(number, 600)
      init_jobs = optional(list(object({
        name = string
        inherit_from = object({
          deployment = string
          container  = string
        })
        command         = list(string)
        args            = optional(list(string), [])
        timeout_seconds = optional(number, 600)
      })), [])
    }))
  }))

  validation {
    condition     = alltrue([for project in values(var.projects) : project.code_repo_override == null || can(regex("^github\\.com/[^/]+/[^/]+$", project.code_repo_override))])
    error_message = "Each code_repo_override must be github.com/<owner>/<name>."
  }

  validation {
    condition     = alltrue([for project in values(var.projects) : project.code_repo_override != null || var.code_repo != null])
    error_message = "Set code_repo, or code_repo_override on every project that lacks it."
  }
}

variable "trusted_build" {
  description = "Existing ECR destination and BuildKit builder for operator-controlled image publishing. Each images entry publishes <repository_url>:<sha> when a push to main of its repository (owner/name) changes a file under paths; omitted or empty paths match every push."
  type = object({
    repository_url = string
    builder = optional(object({
      namespace   = string
      statefulset = string
    }))
    images = optional(map(object({
      repository = string
      context    = string
      dockerfile = string
      platforms  = list(string)
      paths      = optional(list(string), [])
    })), {})
  })
  default = null

  # NOTE: the key names WorkflowTemplate trusted-build-<key> and its Workflows trusted-build-<key>-<12 SHA characters>,
  # which must fit the 63 character label value limit.
  validation {
    condition     = var.trusted_build == null ? true : alltrue([for key in keys(var.trusted_build.images) : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", key)) && length(key) <= 36])
    error_message = "Each trusted_build.images key must be kebab-case and at most 36 characters."
  }

  validation {
    condition     = var.trusted_build == null ? true : alltrue([for image in values(var.trusted_build.images) : can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", image.repository))])
    error_message = "Each trusted_build.images repository must be owner/name; only its main branch publishes."
  }

  validation {
    condition = var.trusted_build == null ? true : alltrue(flatten([for image in values(var.trusted_build.images) : [
      image.context == "." || can(regex("^([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$", image.context)),
      can(regex("^([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$", image.dockerfile)),
      [for part in concat(split("/", image.context), split("/", image.dockerfile)) : !contains(["..", ".git"], part)],
      image.context == "." || !contains(split("/", image.context), "."),
      !contains(split("/", image.dockerfile), "."),
    ]]))
    error_message = "Each trusted_build.images context and dockerfile must be a repository-relative path without '.', '..' or '.git' parts."
  }

  validation {
    condition = var.trusted_build == null ? true : alltrue([for image in values(var.trusted_build.images) :
      length(image.platforms) > 0 && length(distinct(image.platforms)) == length(image.platforms) &&
      length(setsubtract(image.platforms, ["linux/amd64", "linux/arm64"])) == 0
    ])
    error_message = "Each trusted_build.images platforms must be a unique, non-empty list of linux/amd64 and linux/arm64."
  }

  validation {
    condition     = var.trusted_build == null ? true : length(var.trusted_build.images) == 0 || var.trusted_build.builder != null
    error_message = "trusted_build.images needs trusted_build.builder."
  }
}

variable "repo_url" {
  description = "Panfactum repo_url of the infrastructure repository that deploys clone, git::https://github.com/<owner>/<name>.git"
  type        = string

  validation {
    condition     = can(regex("^git::https://github\\.com/[^/]+/[^/]+?(\\.git)?$", var.repo_url))
    error_message = "repo_url must be git::https://github.com/<owner>/<name>.git."
  }
}

variable "deploys" {
  description = "Terragrunt modules applied through approval workflows. Each key creates WorkflowTemplate tf-apply-<key> that plans tf_apply_dir (relative to the repository root), suspends for approval and applies the saved plan. A non-empty map creates the shared tf-runner identity. pr_plan = true on an entry also creates WorkflowTemplate tf-plan-<key>, which plans pull request code as the read-only tf-planner identity for a `plan: <key>` job in .argo/workflows, or for a `plan: changed` job when the pull request changes tf_apply_dir or its Panfactum module."
  default     = {}
  type = map(object({
    tf_apply_dir    = string
    timeout_seconds = optional(number, 86400) # Whole-run limit, including the wait for approval
    pr_plan         = optional(bool, false)   # Creates the read-only tf-planner identity that plans pull request code
    # Terragrunt module directories, relative to the repository root, whose state the PR plan reads through dependency blocks
    pr_plan_state_deps = optional(list(string), [])
    slack = optional(object({ # Posts the plan with Approve and Reject buttons; only these Slack users can click them
      channel           = string
      approver_user_ids = list(string)
    }))
  }))

  validation {
    condition     = alltrue([for key in keys(var.deploys) : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", key))])
    error_message = "Each deploys key must be kebab-case."
  }

  # NOTE: dispatch names plan Workflows tf-plan-<key>-<7 SHA characters>-<12 hex>, which must fit the 63 character label value limit.
  validation {
    condition     = alltrue([for key, deploy in var.deploys : length(key) <= 34 if deploy.pr_plan])
    error_message = "Each deploys key with pr_plan must be at most 34 characters."
  }

  # NOTE: a workflow file job `plan: changed` selects deploys by changed files, so no pr_plan deploy may use that key.
  validation {
    condition     = !try(var.deploys["changed"].pr_plan, false)
    error_message = "A deploys key with pr_plan must not be \"changed\", which .argo/workflows plan jobs use to plan the deploys a pull request affects."
  }

  # NOTE: the directories become IAM resource ARNs, so wildcards and ".." segments would widen what the planner can read.
  validation {
    condition = alltrue(flatten([for deploy in values(var.deploys) : [
      for dir in concat(deploy.pr_plan ? [deploy.tf_apply_dir] : [], deploy.pr_plan_state_deps) : can(regex("^environments(/[A-Za-z0-9_-]+)+$", dir))
    ]]))
    error_message = "tf_apply_dir of a pr_plan deploy and every pr_plan_state_deps entry must be a directory under environments/ made of letters, digits, '_' and '-'."
  }

  # NOTE: Sensor filters treat values as regular expressions, so IDs are restricted to Slack's ID characters.
  validation {
    condition = alltrue(flatten([for deploy in values(var.deploys) : [for slack in [deploy.slack] : [
      length(slack.approver_user_ids) > 0, length(slack.channel) > 0,
      [for id in slack.approver_user_ids : can(regex("^[UW][A-Z0-9]+$", id))],
    ] if slack != null]]))
    error_message = "slack needs a channel and at least one approver user ID such as U0123ABCD."
  }
}

variable "argo_controller_service_account" {
  description = "Argo Workflows controller ServiceAccount from kube_argo; only it may create pods that run as a tf-runner identity"
  type = object({
    namespace = optional(string, "argo")
    name      = optional(string, "argo-controller")
  })
  default = {}
}

variable "argo_events_controller_service_account" {
  description = "Argo Events controller ServiceAccount from kube_argo; besides the Terraform applier, only it may change Sensors, to write their status and finalizers"
  type = object({
    namespace = optional(string, "argo")
    name      = optional(string, "argo-events-controller-manager")
  })
  default = {}
}

variable "terraform_applier" {
  description = "Kubernetes username that applies this module, from `kubectl auth whoami`. With deploys set, only it may change the tf-apply WorkflowTemplates, the Sensors and the script ConfigMaps that tf-runner pods mount."
  type        = string
  default     = null
}

variable "tf_state" {
  description = "Terragrunt state backend: the S3 bucket and the repo_name that prefixes every state key. Required when a deploy sets pr_plan, which limits the planner to the state keys of those deploys and their pr_plan_state_deps."
  type = object({
    bucket    = string
    repo_name = string
  })
  default = null

  validation {
    condition     = var.tf_state == null || can(regex("^[a-z0-9][a-z0-9.-]+[a-z0-9]$", var.tf_state.bucket)) && can(regex("^[A-Za-z0-9_-]+$", var.tf_state.repo_name))
    error_message = "tf_state.bucket must be an S3 bucket name and tf_state.repo_name must contain only letters, digits, '_' and '-'."
  }

  validation {
    condition     = var.tf_state != null || !anytrue([for deploy in values(var.deploys) : deploy.pr_plan])
    error_message = "tf_state is required when a deploy sets pr_plan."
  }
}
