module "constants" {
  source = "../kube_constants"
}

locals {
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
      REPO_URL            = trimprefix(var.repo_url, "git::")
      GIT_SHA             = "{{workflow.parameters.git_sha}}"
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
  data = {
    for script in concat(["tf-apply.sh"], length(local.slack_deploys) > 0 ? ["tf-apply-slack.sh"] : []) :
    script => file("${path.module}/scripts/${script}")
  }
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
      entrypoint         = "main"
      serviceAccountName = kubernetes_service_account.tf_runner[0].metadata[0].name
      # NOTE: the deadline counts suspended time, so an unanswered approval fails the run. suspend.duration would approve it.
      activeDeadlineSeconds = each.value.timeout_seconds
      # NOTE: held across the suspend, so a second run for the same module waits until this run ends.
      synchronization = { mutex = { name = "tf-apply-${trim(replace(lower(each.value.tf_apply_dir), "/[^a-z0-9]+/", "-"), "-")}" } }
      ttlStrategy     = { secondsAfterCompletion = 7 * 24 * 3600 }
      podMetadata = { annotations = {
        "linkerd.io/inject"           = "disabled"
        "karpenter.sh/do-not-disrupt" = "true"
      } }
      podSpecPatch    = local.executor_pod_spec_patch
      nodeSelector    = { "kubernetes.io/arch" = "arm64" }
      tolerations     = [for key in ["spot", "arm64", "burstable"] : { key = key, operator = "Exists", effect = "NoSchedule" }]
      securityContext = { runAsUser = 1000, runAsGroup = 1000, fsGroup = 1000, fsGroupChangePolicy = "OnRootMismatch" }
      arguments = {
        parameters = [{ name = "git_sha", description = "Full 40-character commit SHA to plan and apply" }]
      }
      # NOTE: the saved plan holds secrets in plaintext, so it lives only on this per-run volume, deleted when the run ends.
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
      templates = concat([
        {
          name = "main"
          steps = concat([
            [{ name = "clone", template = "clone" }],
            [{ name = "plan", template = "plan" }],
            ], [for slack in [each.value.slack] : [{
              name     = "notify"
              template = "notify"
              when     = "{{steps.plan.outputs.parameters.changes}} == true"
              # NOTE: a Slack outage must not block approval through the Argo UI or CLI.
              continueOn = { failed = true }
              arguments  = { parameters = [{ name = "plan_summary", value = "{{steps.plan.outputs.parameters.summary}}" }] }
            }] if slack != null], [
            [{
              name      = "approve"
              template  = "approve"
              when      = "{{steps.plan.outputs.parameters.changes}} == true"
              arguments = { parameters = [{ name = "plan_summary", value = "{{steps.plan.outputs.parameters.summary}}" }] }
            }],
            [{ name = "apply", template = "apply", when = "{{steps.plan.outputs.parameters.changes}} == true" }],
          ])
        },
        {
          name = "clone"
          initContainers = [{
            name  = "github-token"
            image = local.node_image
            command = ["node", "--input-type=module", "-e", join("", [
              "import { writeFileSync } from 'node:fs'; import { repoToken } from '/cicd-scripts/github.mjs';",
              "writeFileSync('/github/token', await repoToken(process.env.GITHUB_REPOSITORY, { contents: 'read' }), { mode: 0o600 });",
            ])]
            env = concat(
              [{ name = "GITHUB_REPOSITORY", value = regex("github\\.com/([^/]+/[^/]+?)(?:\\.git)?$", var.repo_url)[0] }],
              [for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
                name                           = env
                valueFrom                      = { secretKeyRef = { name = local.github_app_secret_name, key = key } }
              }],
            )
            volumeMounts = [{ name = "github", mountPath = "/github" }, { name = "cicd-scripts", mountPath = "/cicd-scripts" }]
            resources = {
              requests = { cpu = "50m", memory = "64Mi" }
              limits   = { memory = "128Mi" }
            }
          }]
          container = merge(local.tf_runner_container, {
            args         = ["clone"]
            workingDir   = "/work"
            volumeMounts = concat(local.tf_runner_container.volumeMounts, [{ name = "github", mountPath = "/github" }, { name = "cicd-scripts", mountPath = "/cicd-scripts" }])
          })
        },
        {
          name      = "plan"
          container = merge(local.tf_runner_container, { args = ["plan"], workingDir = "/work/repo/${each.value.tf_apply_dir}" })
          outputs = { parameters = [
            { name = "changes", valueFrom = { path = "/tmp/changes" } },
            { name = "summary", valueFrom = { path = "/tmp/summary" } },
          ] }
        },
        {
          name    = "approve"
          inputs  = { parameters = [{ name = "plan_summary" }] }
          suspend = {}
        },
        {
          name      = "apply"
          container = merge(local.tf_runner_container, { args = ["apply"], workingDir = "/work/repo/${each.value.tf_apply_dir}" })
        },
        ], [for slack in [each.value.slack] : {
          name   = "notify"
          inputs = { parameters = [{ name = "plan_summary" }] }
          # NOTE: the step only calls Slack, so its pod gets no tf-runner token; the executor reports with its own account.
          automountServiceAccountToken = false
          executor                     = { serviceAccountName = kubernetes_service_account.executor.metadata[0].name }
          container = {
            image   = local.dev_shell_image
            command = ["bash", "/scripts/tf-apply-slack.sh", "post"]
            env = concat([for name, value in {
              CHANNEL      = slack.channel
              WORKFLOW     = "{{workflow.name}}"
              PLAN_SUMMARY = "{{inputs.parameters.plan_summary}}"
              TF_APPLY_DIR = each.value.tf_apply_dir
              ARGO_URL     = var.checks.argo_url
              NAMESPACE    = module.namespace.namespace
              } : { name = name, value = value }],
              [{ name = "SLACK_BOT_TOKEN", valueFrom = { secretKeyRef = { name = local.slack_app_secret_name, key = "bot_token" } } }],
            )
            volumeMounts = [{ name = "tf-apply-scripts", mountPath = "/scripts" }]
            resources = {
              requests = { cpu = "50m", memory = "64Mi" }
              limits   = { memory = "256Mi" }
            }
          }
      } if slack != null])
    }
  })

  server_side_apply = true
  force_conflicts   = true
}
