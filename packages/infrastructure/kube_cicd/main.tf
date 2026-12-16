terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.5.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "3.0.1"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
    pf = {
      source  = "panfactum/pf"
      version = "0.0.7"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "5.13.0"
    }
  }
}

module "namespace" {
  source = "../kube_namespace"

  namespace = var.namespace
}

module "ecr_repos" {
  source = "../aws_ecr_repos"

  ecr_repositories = {
    for key, project in var.projects : project.build.image_repo => {
      is_immutable                = project.ecr.is_immutable
      additional_push_account_ids = project.ecr.additional_push_account_ids
      additional_pull_account_ids = project.ecr.additional_pull_account_ids
      lifecycle_policy_json = project.ecr.pull_based_expiration == null ? null : jsonencode({
        rules = [
          {
            rulePriority = 1
            description  = "Keep last 3 untagged images"
            selection = {
              tagStatus   = "untagged"
              countType   = "imageCountMoreThan"
              countNumber = 3
            }
            action = { type = "expire" }
          },
          {
            rulePriority = 2
            description  = "Archive images not pulled in ${project.ecr.pull_based_expiration.days_until_archive} days"
            selection = {
              tagStatus   = "any"
              countType   = "sinceImagePulled"
              countUnit   = "days"
              countNumber = project.ecr.pull_based_expiration.days_until_archive
            }
            action = {
              type               = "transition"
              targetStorageClass = "archive"
            }
          },
          {
            rulePriority = 3
            description  = "Delete archived images after ${project.ecr.pull_based_expiration.days_in_archive} days"
            selection = {
              tagStatus    = "any"
              storageClass = "archive"
              countType    = "sinceImageTransitioned"
              countUnit    = "days"
              countNumber  = project.ecr.pull_based_expiration.days_in_archive
            }
            action = { type = "expire" }
          }
        ]
      })
    }
  }
}

module "build" {
  source   = "../wf_dockerfile_build"
  for_each = var.projects

  name                       = "build-${each.key}"
  namespace                  = module.namespace.namespace
  pull_through_cache_enabled = var.pull_through_cache_enabled

  code_repo              = local.code_repos[each.key]
  github_app_secret_name = local.github_app_secret_name
  main_guard_script      = file("${path.module}/scripts/on-main.sh")
  oidc_provider          = local.oidc_provider
  pod_spec_patch         = local.executor_pod_spec_patch
  dockerfile_path        = each.value.build.dockerfile_path
  build_context          = each.value.build.build_context
  args                   = each.value.build.args
  secrets                = each.value.build.secrets

  # The ECR repo must exist before the build role's push policy is useful.
  image_repo         = module.ecr_repos.repos[each.value.build.image_repo].name
  push_image_enabled = each.value.build.push_image_enabled

  cpu_millicores = each.value.build.cpu_millicores
  memory_mb      = each.value.build.memory_mb

  arm_builder_enabled = var.arm_builder_enabled
  amd_builder_enabled = var.amd_builder_enabled
}

locals {
  github_app_secret_name = "github-app"
  oidc_provider = {
    arn        = var.oidc_provider_arn
    issuer_url = var.oidc_issuer_url
  }
}

removed {
  from = kubernetes_secret.github_app

  lifecycle {
    destroy = false
  }
}
