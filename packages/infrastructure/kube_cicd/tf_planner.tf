locals {
  tf_planner_enabled = anytrue([for deploy in values(var.deploys) : deploy.pr_plan])
}

resource "kubernetes_service_account" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  metadata {
    name      = "tf-planner"
    namespace = module.namespace.namespace
  }
}

module "tf_planner_workflow_identity" {
  count  = local.tf_planner_enabled ? 1 : 0
  source = "../kube_sa_auth_workflow"

  service_account           = kubernetes_service_account.tf_planner[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.tf_planner[0].metadata[0].namespace
  oidc_provider             = var.oidc_provider
}

# NOTE: aws_iam_policy_attachment is exclusive per policy and would detach ReadOnlyAccess from every other role.
resource "aws_iam_role_policy_attachment" "tf_planner_read_only" {
  count = local.tf_planner_enabled ? 1 : 0

  role       = module.tf_planner_workflow_identity[0].role_name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# NOTE: view excludes Secrets, roles and cluster-scoped objects such as CRDs, and a plan refreshes all of them.
resource "kubernetes_cluster_role" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  metadata {
    name = "${var.namespace}-${kubernetes_service_account.tf_planner[0].metadata[0].name}"
  }
  rule {
    api_groups = ["*"]
    resources  = ["*"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  metadata {
    name = kubernetes_cluster_role.tf_planner[0].metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.tf_planner[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.tf_planner[0].metadata[0].name
    namespace = kubernetes_service_account.tf_planner[0].metadata[0].namespace
  }
}

# NOTE: the Vault provider creates a child token on startup, so auth/token/create needs update. Everything else is read and list.
resource "vault_policy" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  name   = "${var.namespace}-${kubernetes_service_account.tf_planner[0].metadata[0].name}"
  policy = <<-EOT
    path "auth/token/create" {
      capabilities = ["update"]
    }
    path "sys/policy/*" {
      capabilities = ["read", "list"]
    }
    path "sys/policies/*" {
      capabilities = ["read", "list"]
    }
    path "sys/mounts*" {
      capabilities = ["read", "list"]
    }
    path "sys/auth*" {
      capabilities = ["read", "list"]
    }
    path "auth/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  role_name                        = "${var.namespace}-${kubernetes_service_account.tf_planner[0].metadata[0].name}"
  bound_service_account_names      = [kubernetes_service_account.tf_planner[0].metadata[0].name]
  bound_service_account_namespaces = [kubernetes_service_account.tf_planner[0].metadata[0].namespace]
  token_policies                   = [vault_policy.tf_planner[0].name]
  token_ttl                        = 60 * 60
  token_max_ttl                    = 60 * 60
  token_bound_cidrs                = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
}
