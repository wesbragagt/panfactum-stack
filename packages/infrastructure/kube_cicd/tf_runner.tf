resource "kubernetes_service_account" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name      = "tf-runner"
    namespace = module.namespace.namespace
  }
}

data "aws_iam_policy_document" "tf_runner_admin" {
  count = length(var.deploys) > 0 ? 1 : 0

  # NOTE: operator decision, one shared admin runner for every tf-apply workflow. This is equivalent to AdministratorAccess.
  statement {
    actions   = ["*"]
    resources = ["*"]
  }
}

module "tf_runner_workflow_identity" {
  count  = length(var.deploys) > 0 ? 1 : 0
  source = "../kube_sa_auth_workflow"

  service_account           = kubernetes_service_account.tf_runner[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.tf_runner[0].metadata[0].namespace
  oidc_provider             = var.oidc_provider
  extra_aws_permissions     = data.aws_iam_policy_document.tf_runner_admin[0].json
}

resource "kubernetes_cluster_role_binding" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name = "${var.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.tf_runner[0].metadata[0].name
    namespace = kubernetes_service_account.tf_runner[0].metadata[0].namespace
  }
}

# NOTE: kube_sa_auth_vault always creates its own policy, so the role is declared directly to attach the existing superuser policy.
resource "vault_kubernetes_auth_backend_role" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  role_name                        = "${var.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
  bound_service_account_names      = [kubernetes_service_account.tf_runner[0].metadata[0].name]
  bound_service_account_namespaces = [kubernetes_service_account.tf_runner[0].metadata[0].namespace]
  token_policies                   = ["superuser"]
  token_ttl                        = 60 * 60
  token_max_ttl                    = 60 * 60
  token_bound_cidrs                = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
}
