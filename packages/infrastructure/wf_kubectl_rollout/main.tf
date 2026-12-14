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
    pf = {
      source  = "panfactum/pf"
      version = "0.0.7"
    }
  }
}

locals {
  entrypoint = "entry"

  deployments_csv = join(",", [for d in var.deployments : "${d.name}:${d.container}"])

  has_init = length(var.init_jobs) > 0

  init_jobs_json = jsonencode([
    for j in var.init_jobs : {
      name               = j.name
      inherit_deployment = j.inherit_from.deployment
      inherit_container  = j.inherit_from.container
      command            = j.command
      args               = j.args
      timeout_seconds    = j.timeout_seconds
    }
  ])

  init_timeout_total = local.has_init ? sum([for j in var.init_jobs : j.timeout_seconds]) : 0
}

module "pull_through" {
  source                     = "../aws_ecr_pull_through_cache_addresses"
  pull_through_cache_enabled = var.pull_through_cache_enabled
}

module "constants" {
  source = "../kube_constants"
}


# NOTE: wf_spec creates a random ServiceAccount per workflow, so the Role binds to the cicd namespace's ServiceAccount group.
resource "kubernetes_role" "rollout" {
  metadata {
    name      = var.name
    namespace = var.target_namespace
  }

  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = [for d in var.deployments : d.name]
    verbs          = ["get", "patch", "watch"]
  }

  # NOTE: kubectl rollout status lists deployments and cannot scope the list to one name.
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["list"]
  }

  rule {
    api_groups     = ["apps"]
    resources      = ["deployments/status"]
    resource_names = [for d in var.deployments : d.name]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding" "rollout" {
  metadata {
    name      = var.name
    namespace = var.target_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.rollout.metadata[0].name
  }

  subject {
    kind      = "Group"
    name      = "system:serviceaccounts:${var.workflow_service_account_namespace}"
    api_group = "rbac.authorization.k8s.io"
  }
}

resource "kubernetes_role" "rollout_init" {
  count = local.has_init ? 1 : 0

  metadata {
    name      = "${var.name}-init"
    namespace = var.target_namespace
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "get", "list", "watch", "patch", "delete"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "pods/log"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "rollout_init" {
  count = local.has_init ? 1 : 0

  metadata {
    name      = "${var.name}-init"
    namespace = var.target_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.rollout_init[0].metadata[0].name
  }

  subject {
    kind      = "Group"
    name      = "system:serviceaccounts:${var.workflow_service_account_namespace}"
    api_group = "rbac.authorization.k8s.io"
  }
}

resource "kubernetes_config_map" "rollout_scripts" {
  metadata {
    name      = "${var.name}-scripts"
    namespace = var.namespace
    labels    = module.rollout_workflow.labels
  }
  data = merge({
    "rollout.sh" = file("${path.module}/scripts/rollout.sh")
    "init.sh"    = file("${path.module}/scripts/init.sh")
    }, var.main_guard == null ? {} : {
    "main-guard.sh"    = var.main_guard.script
    "github-token.mjs" = file("${path.module}/../wf_dockerfile_build/scripts/github-token.mjs")
  })
}

module "rollout_workflow" {
  source = "../wf_spec"

  name                    = var.name
  namespace               = var.namespace
  burstable_nodes_enabled = true
  active_deadline_seconds = var.rollout_timeout_seconds * length(var.deployments) + local.init_timeout_total + 120
  retry_max_attempts      = 0
  oidc_provider           = var.oidc_provider

  entrypoint = local.entrypoint

  common_env = merge(
    {
      TARGET_NAMESPACE        = var.target_namespace
      DEPLOYMENTS             = local.deployments_csv
      ROLLOUT_TIMEOUT_SECONDS = tostring(var.rollout_timeout_seconds)
      IMAGE_REPOSITORY        = var.image_repository
      GIT_SHA                 = "{{inputs.parameters.git_sha}}"
    },
    local.has_init ? {
      INIT_JOBS = local.init_jobs_json
    } : {},
    var.main_guard == null ? {} : {
      CODE_REPO = var.main_guard.code_repo
    }
  )

  default_resources = {
    requests = {
      memory = "${var.memory_mb}Mi"
      cpu    = "${var.cpu_millicores}m"
    }
    limits = {
      memory = "${var.memory_mb}Mi"
    }
  }
  default_container_image = "${module.pull_through.ecr_public_registry}/${module.constants.panfactum_image_repository}:${module.constants.panfactum_image_tag}"

  passthrough_parameters = [
    {
      name        = "git_sha"
      description = "The commit SHA to deploy (also used as the image tag)"
      default     = ""
    },
  ]

  templates = [
    {
      name    = local.entrypoint
      volumes = module.rollout_workflow.volumes
      containerSet = {
        containers = concat(flatten([for guard in [var.main_guard] : [
          {
            name    = "github-token"
            image   = guard.node_image
            command = ["node", "/scripts/github-token.mjs"]
            env = concat(module.rollout_workflow.env, [
              for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
                name                          = env
                valueFrom                     = { secretKeyRef = { name = guard.github_app_secret_name, key = key } }
            }])
          },
          {
            name         = "main-guard"
            command      = ["bash", "-c", "GIT_PASSWORD=$(cat /tmp/github_token) exec sh /scripts/main-guard.sh \"https://$CODE_REPO\" \"$GIT_SHA\""]
            dependencies = ["github-token"]
          },
          ] if guard != null]), [
          merge({
            name    = "pre-rollout"
            command = ["/scripts/init.sh"]
          }, var.main_guard == null ? {} : { dependencies = ["main-guard"] }),
          {
            name         = "rollout"
            command      = ["/scripts/rollout.sh"]
            dependencies = ["pre-rollout"]
          },
        ])
      }
    },
  ]

  tmp_directories = var.main_guard == null ? {} : {
    tmp = {
      mount_path = "/tmp"
      size_mb    = 1
      node_local = true
    }
  }

  config_map_mounts = {
    "${kubernetes_config_map.rollout_scripts.metadata[0].name}" = {
      mount_path = "/scripts"
    }
  }
}

resource "kubectl_manifest" "rollout_workflow_template" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = var.name
      namespace = var.namespace
      labels    = module.rollout_workflow.labels
    }
    spec = module.rollout_workflow.workflow_spec
  })

  server_side_apply = true
  force_conflicts   = true
}
