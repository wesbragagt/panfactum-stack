module "constants" {
  source = "../kube_constants"
}

locals {
  # NOTE: plans read this prefix of the state bucket, and only tf-apply runs write it.
  provider_cache_prefix = "cicd-provider-cache"
  deploy_timeouts = { for key, deploy in var.deploys : key => sum(concat([0], [
    for part in regexall("([0-9]+)([hm])", deploy.timeout) : tonumber(part[0]) * (part[1] == "h" ? 3600 : 60)
  ])) }
  github_app_env = [for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
    name      = env
    valueFrom = { secretKeyRef = { name = local.github_app_secret_name, key = key } }
  }]
  github_token_container = {
    name  = "github-token"
    image = local.node_image
    command = ["node", "--input-type=module", "-e", join("", [
      "import { writeFileSync } from 'node:fs'; import { repoToken } from '/cicd-scripts/github.mjs';",
      "writeFileSync('/github/token', await repoToken(process.env.GITHUB_REPOSITORY, { contents: 'read' }), { mode: 0o600 });",
    ])]
    env          = concat([{ name = "GITHUB_REPOSITORY", value = var.repository }], local.github_app_env)
    volumeMounts = [{ name = "github", mountPath = "/github" }, { name = "cicd-scripts", mountPath = "/cicd-scripts" }]
    resources = {
      requests = { cpu = "50m", memory = "64Mi" }
      limits   = { memory = "128Mi" }
    }
  }
  tf_runner_container = {
    image   = local.dev_shell_image
    command = ["bash", "/scripts/tf-apply.sh"]
    env = [for name, value in {
      CI                  = "true"
      VAULT_ADDR          = "http://vault-active.vault.svc.cluster.local:8200"
      VAULT_ROLE          = one(vault_kubernetes_auth_backend_role.tf_runner[*].role_name)
      RUNNER_IDENTITY     = one(kubernetes_service_account.tf_runner[*].metadata[0].name)
      HOME                = "/home/runner"
      AWS_CONFIG_FILE     = "/home/runner/.aws/config"
      KUBECONFIG          = "/home/runner/.kube/config"
      TF_PLUGIN_CACHE_DIR = "/work/plugin-cache"
      XDG_CACHE_HOME      = "/work/cache"
      TF_IN_AUTOMATION    = "true"
      REPO_URL            = "https://github.com/${var.repository}.git"
      GIT_SHA             = "{{workflow.parameters.git_sha}}"
      PROVIDER_CACHE      = "s3://${var.tf_state_bucket}/${local.provider_cache_prefix}"
      # NOTE: tofu output reaches the log without Terragrunt's prefixes, so the plan text can be cut from it.
      TERRAGRUNT_FORWARD_TF_STDOUT = "true"
    } : { name = name, value = value }]
    volumeMounts = [
      { name = "work", mountPath = "/work" },
      { name = "home", mountPath = "/home/runner" },
      { name = "tmp", mountPath = "/tmp" },
      { name = "tf-apply-scripts", mountPath = "/scripts" },
    ]
    resources = {
      requests = { cpu = "500m", memory = "1Gi" }
      limits   = { memory = "3Gi" }
    }
  }
}

resource "kubernetes_config_map" "tf_apply_scripts" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name      = "tf-apply-scripts"
    namespace = module.namespace.namespace
  }
  data = { "tf-apply.sh" = file("${path.module}/scripts/tf-apply.sh") }
}

resource "kubectl_manifest" "tf_apply" {
  for_each = var.deploys

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = "tf-apply-${each.key}"
      namespace = module.namespace.namespace
    }
    spec = {
      entrypoint            = "main"
      serviceAccountName    = kubernetes_service_account.tf_runner[0].metadata[0].name
      activeDeadlineSeconds = local.deploy_timeouts[each.key]
      synchronization       = { mutex = { name = "tf-apply-${trim(replace(lower(each.value.dir), "/[^a-z0-9]+/", "-"), "-")}" } }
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
          { name = "git_sha", description = "Full 40-character commit SHA on main to apply" },
          { name = "before_sha", value = "", description = "Commit before the push; the run applies only if the change since it affects this deploy. Empty always applies." },
        ]
      }
      volumeClaimTemplates = [{
        metadata = { name = "work" }
        spec = {
          accessModes      = ["ReadWriteOnce"]
          storageClassName = "ebs-standard"
          resources        = { requests = { storage = "10Gi" } }
        }
      }]
      volumeClaimGC = { strategy = "OnWorkflowCompletion" }
      volumes = [
        { name = "home", emptyDir = { sizeLimit = "256Mi" } },
        { name = "tmp", emptyDir = { sizeLimit = "256Mi" } },
        { name = "github", emptyDir = { medium = "Memory", sizeLimit = "1Mi" } },
        { name = "tf-apply-scripts", configMap = { name = kubernetes_config_map.tf_apply_scripts[0].metadata[0].name } },
        { name = "cicd-scripts", configMap = { name = kubernetes_config_map.scripts.metadata[0].name } },
      ]
      templates = [
        {
          name = "main"
          steps = [
            [{ name = "select", template = "select" }],
            [{ name = "clone", template = "clone", when = "{{steps.select.outputs.parameters.affected}} == true" }],
            [{ name = "apply", template = "apply", when = "{{steps.select.outputs.parameters.affected}} == true" }],
          ]
        },
        {
          name = "select"
          # NOTE: the step only reads GitHub, so its pod gets no tf-runner token; the executor reports with its own account.
          automountServiceAccountToken = false
          executor                     = { serviceAccountName = kubernetes_service_account.executor.metadata[0].name }
          container = {
            image   = local.node_image
            command = ["node", "/cicd-scripts/select.mjs"]
            env = concat([for name, value in {
              GITHUB_REPOSITORY = var.repository
              GIT_SHA           = "{{workflow.parameters.git_sha}}"
              BEFORE_SHA        = "{{workflow.parameters.before_sha}}"
              DEPLOY            = jsonencode({ (each.key) = { dir = each.value.dir, paths = each.value.paths } })
              STACK_PATH        = local.pr_plan_stack_path
            } : { name = name, value = value }], local.github_app_env)
            volumeMounts = [{ name = "cicd-scripts", mountPath = "/cicd-scripts" }]
            resources = {
              requests = { cpu = "50m", memory = "64Mi" }
              limits   = { memory = "128Mi" }
            }
          }
          outputs = { parameters = [{ name = "affected", valueFrom = { path = "/tmp/affected" } }] }
        },
        {
          name           = "clone"
          initContainers = [local.github_token_container]
          container = merge(local.tf_runner_container, {
            args         = ["clone"]
            workingDir   = "/work"
            volumeMounts = concat(local.tf_runner_container.volumeMounts, [{ name = "github", mountPath = "/github" }, { name = "cicd-scripts", mountPath = "/cicd-scripts" }])
          })
        },
        {
          name = "apply"
          container = merge(local.tf_runner_container, {
            args       = ["apply"]
            workingDir = "/work/repo/${each.value.dir}"
            env = concat(local.tf_runner_container.env, [for name, value in {
              DEPLOY_KEY    = each.key
              APPLY_TIMEOUT = "${local.deploy_timeouts[each.key] - 300}s"
            } : { name = name, value = value }])
          })
        },
      ]
    }
  })

  server_side_apply = true
  force_conflicts   = true
}
