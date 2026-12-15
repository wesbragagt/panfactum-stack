locals {
  tf_planner_enabled = anytrue([for deploy in values(var.deploys) : deploy.pr_plan])
  # NOTE: the repository path of the Panfactum fork whose packages/infrastructure modules a source-change plan uses.
  pr_plan_stack_path = "forks/panfactum"
  tf_planner_container = merge(local.tf_runner_container, {
    env = [for e in local.tf_runner_container.env : merge(e, lookup({
      VAULT_ROLE      = { value = one(vault_kubernetes_auth_backend_role.tf_planner[*].role_name) }
      RUNNER_IDENTITY = { value = one(kubernetes_service_account.tf_planner[*].metadata[0].name) }
    }, e.name, {}))]
  })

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

# NOTE: the plan container runs pull request code as tf-planner. The GitHub token stays in the init containers' memory
# volume, and cicd-report pods report the check run that cicd-dispatch created.
resource "kubectl_manifest" "tf_plan" {
  for_each = { for key, deploy in var.deploys : key => deploy if deploy.pr_plan }

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = "tf-plan-${each.key}"
      namespace = module.namespace.namespace
    }
    spec = {
      entrypoint         = "main"
      onExit             = "finish"
      serviceAccountName = kubernetes_service_account.tf_planner[0].metadata[0].name
      executor           = { serviceAccountName = kubernetes_service_account.executor.metadata[0].name }
      # NOTE: plans run with -lock=false; the mutex only queues plans of one module and is separate from its tf-apply mutex.
      activeDeadlineSeconds = 3600
      synchronization       = { mutex = { name = "tf-plan-${trim(replace(lower(each.value.tf_apply_dir), "/[^a-z0-9]+/", "-"), "-")}" } }
      ttlStrategy           = { secondsAfterCompletion = 7 * 24 * 3600 }
      podMetadata = { annotations = {
        "linkerd.io/inject"           = "disabled"
        "karpenter.sh/do-not-disrupt" = "true"
      } }
      podSpecPatch    = local.executor_pod_spec_patch
      nodeSelector    = { "kubernetes.io/arch" = "arm64" }
      tolerations     = [for key in ["spot", "arm64", "burstable"] : { key = key, operator = "Exists", effect = "NoSchedule" }]
      securityContext = { runAsUser = 1000, runAsGroup = 1000, fsGroup = 1000, fsGroupChangePolicy = "OnRootMismatch" }
      arguments = {
        parameters = [
          { name = "git_sha", description = "Full 40-character commit SHA of the pull request head to plan" },
          { name = "check_run_id", description = "GitHub check run terraform / ${each.key} on git_sha that reports the plan" },
          { name = "local_source", value = "false", enum = ["true", "false"], description = "true plans with the Panfactum modules in ${local.pr_plan_stack_path} at git_sha instead of the pinned pf_stack_version" },
        ]
      }
      # NOTE: the saved plan holds secrets in plaintext, so it lives only on this pod's emptyDir.
      volumes = [
        { name = "work", emptyDir = { sizeLimit = "10Gi" } },
        { name = "home", emptyDir = { sizeLimit = "256Mi" } },
        { name = "tmp", emptyDir = { sizeLimit = "256Mi" } },
        { name = "github", emptyDir = { medium = "Memory", sizeLimit = "1Mi" } },
        { name = "tf-apply-scripts", configMap = { name = kubernetes_config_map.tf_apply_scripts[0].metadata[0].name } },
        { name = "cicd-scripts", configMap = { name = kubernetes_config_map.scripts.metadata[0].name } },
      ]
      templates = concat([
        {
          name = "main"
          dag = { tasks = [{
            name     = "plan"
            template = "plan"
            hooks    = { running = { expression = "tasks[\"plan\"].status == \"Running\"", template = "report-running" } }
          }] }
        },
        {
          name          = "plan"
          retryStrategy = { limit = 1, retryPolicy = "OnError" }
          initContainers = [
            local.github_token_container,
            merge(local.tf_planner_container, {
              name         = "clone"
              args         = ["clone-pr"]
              workingDir   = "/work"
              volumeMounts = concat(local.tf_planner_container.volumeMounts, [{ name = "github", mountPath = "/github" }])
            }),
          ]
          container = merge(local.tf_planner_container, {
            args       = ["plan"]
            workingDir = "/work/repo/${each.value.tf_apply_dir}"
            env = concat(local.tf_planner_container.env, [for name, value in {
              PLAN_TEXT           = "true"
              LOCAL_SOURCE        = "{{workflow.parameters.local_source}}"
              PF_STACK_LOCAL_PATH = "/work/repo/${local.pr_plan_stack_path}"
            } : { name = name, value = value }])
          })
          outputs = { parameters = [
            { name = "changes", valueFrom = { path = "/tmp/changes" } },
            { name = "summary", valueFrom = { path = "/tmp/summary" } },
          ] }
        },
        ], [for name, args in { "report-running" = ["running", "plan"], finish = ["finish", "{{workflow.status}}"] } : {
          name                                   = name
          serviceAccountName                     = kubernetes_service_account.report.metadata[0].name
          automountServiceAccountToken           = true
          container = {
            image   = local.node_image
            command = concat(["node", "/scripts/report.mjs"], args)
            env = concat([for env, value in {
              GITHUB_REPOSITORY   = local.infra_repository
              GITHUB_SHA          = "{{workflow.parameters.git_sha}}"
              DETAILS_URL         = "${var.checks.argo_url}/workflows/${module.namespace.namespace}/{{workflow.name}}"
              CHECK_RUNS          = jsonencode({ plan = "{{workflow.parameters.check_run_id}}" })
              JOB_RETRY_LIMIT     = "1"
              PLAN_KEY            = each.key
              PLAN_DIR            = join(" / ", split("/", trimprefix(each.value.tf_apply_dir, "environments/")))
              LOCAL_SOURCE        = "{{workflow.parameters.local_source}}"
              WORKFLOW_NAME       = "{{workflow.name}}"
              NAMESPACE           = module.namespace.namespace
              NODE_EXTRA_CA_CERTS = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
            } : { name = env, value = value }], local.github_app_env)
            volumeMounts = [{ name = "cicd-scripts", mountPath = "/scripts" }]
            resources = {
              requests = { cpu = "10m", memory = "64Mi" }
              limits   = { memory = "128Mi" }
            }
          }
      }])
    }
  })

  server_side_apply = true
  force_conflicts   = true
}
