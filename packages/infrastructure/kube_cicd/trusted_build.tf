data "aws_caller_identity" "trusted_build" {
  count = var.trusted_build == null ? 0 : 1
}

data "aws_partition" "trusted_build" {
  count = var.trusted_build == null ? 0 : 1
}

module "trusted_build_namespace" {
  count  = var.trusted_build == null ? 0 : 1
  source = "../kube_namespace"

  namespace      = "${var.namespace}-build"
  linkerd_inject = false
  extra_labels   = { "pod-security.kubernetes.io/enforce" = "baseline" }
}

resource "kubernetes_service_account" "ecr_publisher" {
  count = var.trusted_build == null ? 0 : 1

  metadata {
    name      = "ecr-publisher"
    namespace = module.trusted_build_namespace[0].namespace
  }
  automount_service_account_token = false
}

data "aws_iam_policy_document" "ecr_publisher" {
  count = var.trusted_build == null ? 0 : 1

  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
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
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:${data.aws_partition.trusted_build[0].partition}:ecr:*:${data.aws_caller_identity.trusted_build[0].account_id}:repository/*"]
  }
}

module "ecr_publisher_identity" {
  count  = var.trusted_build == null ? 0 : 1
  source = "../kube_sa_auth_aws"

  service_account           = kubernetes_service_account.ecr_publisher[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.ecr_publisher[0].metadata[0].namespace
  oidc_provider_arn         = var.trusted_build.oidc_provider_arn
  oidc_issuer_url           = var.trusted_build.oidc_issuer_url
  iam_policy_json           = data.aws_iam_policy_document.ecr_publisher[0].json

  # NOTE: The cluster's AWS VPC endpoints change how IAM sees the source IP.
  ip_restrictions_enabled = false
}

resource "kubernetes_config_map" "build_scripts" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = "image-build-scripts"
    namespace = module.trusted_build_namespace[0].namespace
  }
  data = {
    for script in ["build-source.mjs", "build-kubeconfig.mjs", "workflow-contract.mjs", "run-buildkit.sh", "reconcile-image.sh"] :
    script => file("${path.module}/scripts/${script}")
  }
}

resource "kubernetes_service_account" "build_coordinator" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = "cicd-build-coordinator"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role" "build_coordinator" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = kubernetes_service_account.build_coordinator[0].metadata[0].name
    namespace = module.trusted_build_namespace[0].namespace
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create", "get", "list", "watch", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create", "get"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role_binding" "build_coordinator" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = kubernetes_role.build_coordinator[0].metadata[0].name
    namespace = module.trusted_build_namespace[0].namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.build_coordinator[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.build_coordinator[0].metadata[0].name
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role_binding" "build_coordinator_executor" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = kubernetes_service_account.build_coordinator[0].metadata[0].name
    namespace = module.namespace.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.executor.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.build_coordinator[0].metadata[0].name
    namespace = module.namespace.namespace
  }
}

resource "kubectl_manifest" "trusted_build" {
  for_each = var.trusted_build == null ? {} : var.trusted_build.images

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = "trusted-build-${each.key}"
      namespace = module.namespace.namespace
    }
    spec = {
      entrypoint            = "build"
      serviceAccountName    = kubernetes_service_account.build_coordinator[0].metadata[0].name
      activeDeadlineSeconds = 3600
      ttlStrategy           = { secondsAfterCompletion = 7 * 24 * 3600 }
      podMetadata           = { annotations = { "linkerd.io/inject" = "disabled", "karpenter.sh/do-not-disrupt" = "true" } }
      podSpecPatch          = local.executor_pod_spec_patch
      nodeSelector          = { "kubernetes.io/arch" = "arm64" }
      tolerations           = [for key in ["spot", "arm64", "burstable"] : { key = key, operator = "Exists", effect = "NoSchedule" }]
      arguments = {
        parameters = [{ name = "git_sha", description = "Full 40-character commit SHA on main of ${each.value.repository} to publish" }]
      }
      volumes = [{ name = "scripts", configMap = { name = kubernetes_config_map.scripts.metadata[0].name } }]
      templates = [{
        name          = "build"
        retryStrategy = { limit = 1, retryPolicy = "OnError" }
        container = {
          image = local.dev_shell_image
          # NOTE: the devShell image has no /tmp, which build-job.mjs and git use. Its Node.js exists only in a Nix store
          # path whose hash differs per CPU architecture, and this step runs on whichever architecture Karpenter selects.
          command = ["sh", "-ec", "mkdir -p -m 1777 /tmp && for node in /nix/store/*-nodejs-22.22.0/bin/node; do exec \"$node\" /scripts/build-job.mjs; done"]
          env = concat(
            [for name, value in {
              PATH          = "/usr/local/bin:/usr/bin:/bin"
              GIT_SHA       = "{{workflow.parameters.git_sha}}"
              WORKFLOW_NAME = "{{workflow.name}}"
              DETAILS_URL   = "${var.checks.argo_url}/workflows/${module.namespace.namespace}/{{workflow.name}}"
              BUILD_REQUEST = jsonencode({
                name       = each.key
                repo       = each.value.repository
                repository = var.trusted_build.repository_url
                context    = each.value.context
                dockerfile = each.value.dockerfile
                platforms  = each.value.platforms
              })
              BUILD_CONFIG = jsonencode({
                namespace = module.trusted_build_namespace[0].namespace
                builder   = local.builder
                client    = kubernetes_service_account.buildkit_client[0].metadata[0].name
                publisher = kubernetes_service_account.ecr_publisher[0].metadata[0].name
                role      = module.ecr_publisher_identity[0].role_arn
                image     = local.dev_shell_image
                scripts   = kubernetes_config_map.build_scripts[0].metadata[0].name
              })
            } : { name = name, value = value }],
            [for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
              name                           = env
              valueFrom                      = { secretKeyRef = { name = local.github_app_secret_name, key = key } }
            }],
          )
          volumeMounts = [{ name = "scripts", mountPath = "/scripts" }]
          resources = {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }
      }]
    }
  })

  server_side_apply = true
  force_conflicts   = true
}
