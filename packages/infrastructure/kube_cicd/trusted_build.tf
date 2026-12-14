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

locals {
  build_dispatch = local.builder == null || length(try(var.trusted_build.trusted_refs, {})) == 0 ? [] : [{
    account   = data.aws_caller_identity.trusted_build[0].account_id
    namespace = module.trusted_build_namespace[0].namespace
    builder   = local.builder
    client    = kubernetes_service_account.buildkit_client[0].metadata[0].name
    publisher = kubernetes_service_account.ecr_publisher[0].metadata[0].name
    role      = module.ecr_publisher_identity[0].role_arn
    image     = local.dev_shell_image
    # NOTE: the devShell image has Node.js only in its Nix store, not on PATH; this path belongs to the pinned digest.
    path    = "/nix/store/cv3yxgf7zp70wk8d8lg5zi84lg35nyxs-nodejs-22.22.0/bin:/usr/local/bin:/usr/bin:/bin"
    scripts = kubernetes_config_map.build_scripts[0].metadata[0].name
    projects = {
      for repository, refs in var.trusted_build.trusted_refs : repository => {
        refs           = refs
        repository_url = var.trusted_build.repository_url
      }
    }
  }]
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
