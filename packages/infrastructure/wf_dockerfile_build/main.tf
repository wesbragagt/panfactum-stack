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
  }
}

locals {
  entrypoint = "entry"
  args = {

  }
}

module "constants" {
  source = "../kube_constants"
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

#############################################################
# Kubernetes Permissions
#
# Binding to the 'buildkit-user` role in the 'buildkit'
# namespace gives the Workflow's ServiceAccount permissions
# to scale BuildKit, select a BuildKit instance, and record
# builds
#############################################################

resource "kubernetes_role_binding" "image_builder" {
  metadata {
    generate_name = var.name
    namespace     = "buildkit"
    labels        = module.image_builder_workflow.labels
  }
  subject {
    kind      = "ServiceAccount"
    name      = module.image_builder_workflow.service_account_name
    namespace = var.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = "buildkit-user"
  }
}

resource "kubernetes_role" "buildkit_port_forward" {
  metadata {
    generate_name = "${var.name}-port-forward-"
    namespace     = "buildkit"
    labels        = module.image_builder_workflow.labels
  }
  rule {
    api_groups     = [""]
    resources      = ["pods/portforward"]
    resource_names = [for arch, enabled in { arm64 = var.arm_builder_enabled, amd64 = var.amd_builder_enabled } : "buildkit-${arch}-0" if enabled]
    verbs          = ["get", "create"]
  }
}

resource "kubernetes_role_binding" "buildkit_port_forward" {
  metadata {
    generate_name = "${var.name}-port-forward-"
    namespace     = "buildkit"
    labels        = module.image_builder_workflow.labels
  }
  subject {
    kind      = "ServiceAccount"
    name      = module.image_builder_workflow.service_account_name
    namespace = var.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.buildkit_port_forward.metadata[0].name
  }
}

#############################################################
# AWS Permissions
#
# This policy gives the Workflow the ability to upload
# and download images from the repository
#############################################################

data "aws_iam_policy_document" "image_builder" {
  statement {
    sid    = "PrivateECR"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:ListImages",
      "ecr:PutImage",
      "ecr:UploadLayerPart"
    ]
    resources = [
      "arn:aws:ecr:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:repository/${var.image_repo}"
    ]
  }
  dynamic "statement" {
    for_each = length(var.extra_ecr_repo_arns_for_pull_access) > 0 ? toset(["enabled"]) : toset([])
    content {
      sid    = "ExtraPrivateECR"
      effect = "Allow"
      actions = [
        "ecr:BatchCheckLayerAvailability",
        "ecr:BatchGetImage",
        "ecr:CompleteLayerUpload",
        "ecr:DescribeImages",
        "ecr:DescribeRepositories",
        "ecr:GetDownloadUrlForLayer",
        "ecr:ListImages"
      ]
      resources = var.extra_ecr_repo_arns_for_pull_access
    }
  }
  statement {
    sid       = "PrivateECRAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
}

#############################################################
# Workflow
#############################################################

data "kubernetes_config_map" "buildkit_bucket" {
  metadata {
    name      = "buildkit-cache-bucket-config"
    namespace = "buildkit"
  }
}

# These define our workflow scripts
resource "kubernetes_config_map" "scripts" {
  metadata {
    name      = "${var.name}-scripts"
    labels    = module.image_builder_workflow.labels
    namespace = var.namespace
  }
  data = merge({
    "build.sh"           = file("${path.module}/scripts/build.sh")
    "clone.sh"           = file("${path.module}/scripts/clone.sh")
    "merge-manifests.sh" = file("${path.module}/scripts/merge-manifests.sh")
    "setup.sh"           = file("${path.module}/scripts/setup.sh")
    "scale-buildkit.sh"  = file("${path.module}/scripts/scale-buildkit.sh")
    "github-token.mjs"   = file("${path.module}/scripts/github-token.mjs")
  }, var.main_guard_script == null ? {} : { "main-guard.sh" = var.main_guard_script })
}

module "image_builder_workflow" {
  source = "../wf_spec"

  name                    = var.name
  namespace               = var.namespace
  burstable_nodes_enabled = true
  active_deadline_seconds = var.build_timeout
  workflow_parallelism    = 10
  retry_max_attempts      = 1

  entrypoint = local.entrypoint
  passthrough_parameters = [
    {
      name        = "git_ref"
      description = "Which commit to check out and build in the ${var.code_repo} repository"
      default     = var.git_ref
    }
  ]
  common_env = {
    GIT_REF                = "{{inputs.parameters.git_ref}}"
    GIT_USERNAME           = var.git_username
    CODE_REPO              = var.code_repo
    IMAGE_REPO             = var.image_repo
    IMAGE_REGISTRY         = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com"
    IMAGE_REGION           = data.aws_region.current.region
    PUSH_IMAGE             = tostring(var.push_image_enabled)
    BUILD_CONTEXT          = var.build_context
    DOCKERFILE_PATH        = var.dockerfile_path
    BUILDKIT_BUCKET_NAME   = data.kubernetes_config_map.buildkit_bucket.data.bucket
    BUILDKIT_BUCKET_REGION = data.aws_region.current.region
    SECRET_ARGS            = join(" ", [for id, val in var.secrets : "--secret id=${id},env=${id}"])
    BUILD_ARGS             = join(" ", [for arg, val in var.args : "--opt build-arg:${arg}=${val}"])
    IMAGE_TAG_PREFIX       = var.image_tag_prefix
  }
  common_secrets = merge(
    var.secrets,
    {
      GIT_PASSWORD = var.git_password
    }
  )
  extra_aws_permissions = data.aws_iam_policy_document.image_builder.json
  oidc_provider         = var.oidc_provider
  default_resources = {
    requests = {
      memory = "${var.memory_mb}Mi"
      cpu    = "${var.cpu_millicores}m"
    }
    limits = {
      memory = "${var.memory_mb}Mi"
    }
  }
  default_container_image = "${module.constants.images.devShell.registry}/${module.constants.images.devShell.repository}:${module.constants.images.devShell.tag}"
  templates = [
    {
      name    = local.entrypoint
      volumes = module.image_builder_workflow.volumes
      containerSet = {
        retry_strategy = {
          duration = "60s"
          retries  = var.retry_max_attempts
        }
        containers = concat(
          var.github_app_secret_name == null ? [] : [
            {
              # NOTE: the devShell image has no openssl, so node signs the App JWT. Only this container reads the private key.
              name    = "github-token"
              image   = "node:22-alpine"
              command = ["node", "/scripts/github-token.mjs"]
              env = concat(
                module.image_builder_workflow.env,
                [for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
                  name                           = env
                  valueFrom                      = { secretKeyRef = { name = var.github_app_secret_name, key = key } }
                }]
              )
            }
          ],
          [
            merge(
              { name = "setup", command = ["/scripts/setup.sh"] },
              var.github_app_secret_name == null ? {} : { dependencies = ["github-token"] }
            ),
            {
              name = "scale-buildkit"
              command = [for arg in [
                "/scripts/scale-buildkit.sh",
                var.amd_builder_enabled ? null : "--only=arm64",
                var.arm_builder_enabled ? null : "--only=amd64",
                "--wait"
              ] : arg if arg != null]
              dependencies = ["setup"]
            },
            {
              name         = "clone"
              command      = ["/scripts/clone.sh"]
              dependencies = ["setup"]
            }
          ],
          var.amd_builder_enabled ? [
            {
              name    = "build-amd64"
              command = ["/scripts/build.sh"]
              env = concat(
                module.image_builder_workflow.env,
                [
                  { name = "ARCH", value = "amd64" },
                  { name = "USE_ARCH_SUFFIX", value = var.arm_builder_enabled ? "1" : "0" },
                ]
              )
              dependencies = ["scale-buildkit", "clone"]
          }] : [],
          var.arm_builder_enabled ? [
            {
              name    = "build-arm64"
              command = ["/scripts/build.sh"]
              env = concat(
                module.image_builder_workflow.env,
                [
                  { name = "ARCH", value = "arm64" },
                  { name = "USE_ARCH_SUFFIX", value = var.amd_builder_enabled ? "1" : "0" },
                ]
              )
              dependencies = ["scale-buildkit", "clone"]
          }] : [],
          var.arm_builder_enabled && var.amd_builder_enabled ? [
            {
              name         = "merge-manifests"
              command      = ["/scripts/merge-manifests.sh"]
              dependencies = ["build-arm64", "build-amd64"]
            }
          ] : []
        )
      }
    }
  ]
  tmp_directories = {
    code = {
      mount_path = "/code"
      size_mb    = var.code_storage_gb * 1024
    }
    creds = {
      mount_path = "/.docker"
      size_mb    = 10
      node_local = true
    }
    aws = {
      mount_path = "/.aws"
      size_mb    = 10
      node_local = true
    }
    tmp = {
      mount_path = "/tmp"
      size_mb    = 1
      node_local = true
    }
  }
  config_map_mounts = {
    "${kubernetes_config_map.scripts.metadata[0].name}" = {
      mount_path = "/scripts"
    }
  }
}

resource "kubectl_manifest" "workflow_template" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = var.name
      namespace = var.namespace
      labels    = module.image_builder_workflow.labels
    }
    spec = merge(module.image_builder_workflow.workflow_spec, var.pod_spec_patch == null ? {} : { podSpecPatch = var.pod_spec_patch })
  })

  server_side_apply = true
  force_conflicts   = true

  lifecycle {
    precondition {
      condition     = var.arm_builder_enabled || var.amd_builder_enabled
      error_message = "At least one of arm_builder_enabled or amd_builder_enabled must be true."
    }
  }
}

