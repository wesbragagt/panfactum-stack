module "trusted_build_namespace" {
  count  = length(var.build) > 0 ? 1 : 0
  source = "../kube_namespace"

  namespace      = "${module.namespace.namespace}-build"
  linkerd_inject = false
  extra_labels   = { "pod-security.kubernetes.io/enforce" = "baseline" }
}

resource "kubernetes_service_account" "ecr_publisher" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "ecr-publisher"
    namespace = module.trusted_build_namespace[0].namespace
  }
  automount_service_account_token = false
}

data "aws_iam_policy_document" "ecr_publisher" {
  count = length(var.build) > 0 ? 1 : 0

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
    resources = ["arn:${data.aws_partition.current.partition}:ecr:*:${data.aws_caller_identity.current.account_id}:repository/*"]
  }
}

module "ecr_publisher_identity" {
  count  = length(var.build) > 0 ? 1 : 0
  source = "../kube_sa_auth_aws"

  service_account           = kubernetes_service_account.ecr_publisher[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.ecr_publisher[0].metadata[0].namespace
  oidc_provider_arn         = var.oidc_provider_arn
  oidc_issuer_url           = var.oidc_issuer_url
  iam_policy_json           = data.aws_iam_policy_document.ecr_publisher[0].json

  # NOTE: The cluster's AWS VPC endpoints change how IAM sees the source IP.
  ip_restrictions_enabled = false
}

resource "kubernetes_config_map" "build_scripts" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "image-build-scripts"
    namespace = module.trusted_build_namespace[0].namespace
  }
  data = {
    for script in ["build-source.mjs", "build-kubeconfig.mjs", "build-paths.mjs", "run-buildkit.sh", "reconcile-image.sh"] :
    script => file("${path.module}/scripts/${script}")
  }
}

resource "kubernetes_service_account" "build_coordinator" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "cicd-build-coordinator"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role" "build_coordinator" {
  count = length(var.build) > 0 ? 1 : 0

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
  count = length(var.build) > 0 ? 1 : 0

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
  count = length(var.build) > 0 ? 1 : 0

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
  for_each = var.build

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
        parameters = [{ name = "git_sha", description = "Full 40-character commit SHA on main of ${var.repository} to publish" }]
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
              DETAILS_URL   = "${var.argo_url}/workflows/${module.namespace.namespace}/{{workflow.name}}"
              BUILD_REQUEST = jsonencode({
                name       = each.key
                repo       = var.repository
                repository = aws_ecr_repository.repo[each.key].repository_url
                context    = each.value.context
                dockerfile = each.value.dockerfile
                platforms  = each.value.platforms
              })
              BUILD_CONFIG = jsonencode({
                namespace = module.trusted_build_namespace[0].namespace
                builder   = { namespace = local.buildkit_namespace, statefulset = local.builders[each.key] }
                client    = kubernetes_service_account.buildkit_client[0].metadata[0].name
                publisher = kubernetes_service_account.ecr_publisher[0].metadata[0].name
                role      = module.ecr_publisher_identity[0].role_arn
                image     = local.dev_shell_image
                scripts   = kubernetes_config_map.build_scripts[0].metadata[0].name
              })
            } : { name = name, value = value }],
            local.github_app_env,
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
