locals {
  tf_planner_enabled = anytrue([for deploy in values(var.deploys) : deploy.pr_plan])

  # NOTE: Terragrunt keys state as <repo_name>/<module path below environments/>/terraform.tfstate (environments/panfactum.hcl remote_state).
  tf_planner_state_keys = !local.tf_planner_enabled ? [] : distinct(flatten([
    for deploy in values(var.deploys) : [
      for dir in concat([deploy.tf_apply_dir], deploy.pr_plan_state_deps) : "${var.tf_state.repo_name}/${trimprefix(dir, "environments/")}/terraform.tfstate"
    ] if deploy.pr_plan
  ]))
}

resource "kubernetes_service_account" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  metadata {
    name      = "tf-planner"
    namespace = module.namespace.namespace
  }
}

# NOTE: ReadOnlyAccess also returns credential data and consumes queue messages. EC2 user data holds Talos machine secrets,
# S3 objects include Velero and database backups, and sqs:ReceiveMessage hides Karpenter interruption events.
# Only the state keys of pr_plan deploys and their pr_plan_state_deps stay readable, because other states such as the Talos cluster hold machine secrets.
data "aws_iam_policy_document" "tf_planner_deny" {
  count = local.tf_planner_enabled ? 1 : 0

  statement {
    effect = "Deny"
    actions = [
      "autoscaling:DescribeLaunchConfigurations",
      "ec2:DescribeInstanceAttribute",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:DescribeSpotFleetRequests",
      "ec2:GetLaunchTemplateData",
      "sqs:ReceiveMessage",
    ]
    resources = ["*"]
  }
  statement {
    effect        = "Deny"
    actions       = ["s3:GetObject", "s3:GetObjectVersion"]
    not_resources = [for key in local.tf_planner_state_keys : "arn:aws:s3:::${var.tf_state.bucket}/${key}"]
  }
  # NOTE: a no-prefix list stays allowed because Terragrunt checks the bucket with it. Only prefixed lists of other keys are denied.
  statement {
    effect    = "Deny"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${var.tf_state.bucket}"]
    condition {
      test     = "Null"
      variable = "s3:prefix"
      values   = ["false"]
    }
    condition {
      test     = "StringNotLike"
      variable = "s3:prefix"
      values   = local.tf_planner_state_keys
    }
  }
}

# NOTE: kube_sa_auth_workflow would bind a workflowtaskresults writer Role and s3:* on the Argo bucket to this account.
# The plan template must run its executor as cicd-executor, so PR code cannot forge step results.
module "tf_planner_aws_identity" {
  count  = local.tf_planner_enabled ? 1 : 0
  source = "../kube_sa_auth_aws"

  service_account           = kubernetes_service_account.tf_planner[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.tf_planner[0].metadata[0].namespace
  iam_policy_json           = data.aws_iam_policy_document.tf_planner_deny[0].json
  custom_oidc_enabled       = var.oidc_provider != null
  oidc_provider_arn         = try(var.oidc_provider.arn, null)
  oidc_issuer_url           = try(var.oidc_provider.issuer_url, null)
  # NOTE: IP restrictions discover EKS-tagged subnets, and self-managed nodes egress from changing public IPs.
  ip_restrictions_enabled = var.oidc_provider == null
}

# NOTE: aws_iam_policy_attachment is exclusive per policy and would detach ReadOnlyAccess from every other role.
resource "aws_iam_role_policy_attachment" "tf_planner_read_only" {
  count = local.tf_planner_enabled ? 1 : 0

  role       = module.tf_planner_aws_identity[0].role_name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# NOTE: view excludes Secrets, nodes/proxy and pods/exec. Plans that refresh Secrets, RBAC or cluster-scoped objects fail.
resource "kubernetes_cluster_role_binding" "tf_planner" {
  count = local.tf_planner_enabled ? 1 : 0

  metadata {
    name = "${var.namespace}-${kubernetes_service_account.tf_planner[0].metadata[0].name}"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "view"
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
