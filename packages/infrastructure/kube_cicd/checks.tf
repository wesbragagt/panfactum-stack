locals {
  node_image = "public.ecr.aws/docker/library/node:22-alpine@sha256:2dcba0c1231f6aeb65339ab6c76a46f4c1e5f697de5a48243abdcbf50edbc498"
  # NOTE: the digest is the multi-arch index of the devShell tag in module.constants; the tag is ignored once a digest is present, so update both together.
  dev_shell_image   = "${module.constants.images.devShell.image}@sha256:96409ce7242b0362cc872254791ff527bcd0b49034ae55c0c45aab99c9dcfee0"
  event_source_name = "github"

  # NOTE: the cluster default 100Mi limit OOM-kills Argo's init container.
  executor_pod_spec_patch = jsonencode({
    initContainers = [{ name = "init", resources = { requests = { memory = "128Mi" }, limits = { memory = "256Mi" } } }]
    containers     = [{ name = "wait", resources = { requests = { memory = "128Mi" }, limits = { memory = "256Mi" } } }]
  })

  dispatch_retry_limit = 2

  # NOTE: the Sensor passes only these event fields; the dispatcher reads everything else from GitHub.
  dispatch_parameters = ["repo", "head_sha", "pr_number", "delivery"]
}

resource "kubernetes_config_map" "scripts" {
  metadata {
    name      = "cicd-scripts"
    namespace = module.namespace.namespace
  }
  data = { for file in concat(tolist(fileset("${path.module}/scripts", "*.mjs")), ["on-main.sh"]) : file => file("${path.module}/scripts/${file}") }
}

# NOTE: the Argo executor (wait container) records step results; job containers get no token at all.
resource "kubernetes_service_account" "executor" {
  metadata {
    name      = "cicd-executor"
    namespace = module.namespace.namespace
  }
}

# NOTE: Argo mounts this exact Secret name for the executor when a workflow disables token automount.
resource "kubernetes_secret" "executor_token" {
  metadata {
    name        = "${kubernetes_service_account.executor.metadata[0].name}.service-account-token"
    namespace   = module.namespace.namespace
    annotations = { "kubernetes.io/service-account.name" = kubernetes_service_account.executor.metadata[0].name }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

resource "kubernetes_service_account" "report" {
  metadata {
    name      = "cicd-report"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_service_account" "dispatch" {
  metadata {
    name      = "cicd-dispatch"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role" "executor" {
  metadata {
    name      = "cicd-executor"
    namespace = module.namespace.namespace
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflowtaskresults"]
    verbs      = ["create", "patch"]
  }
}

resource "kubernetes_role" "report" {
  metadata {
    name      = "cicd-report"
    namespace = module.namespace.namespace
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflows"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role" "dispatch" {
  metadata {
    name      = "cicd-dispatch"
    namespace = module.namespace.namespace
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflows"]
    verbs      = ["create", "get"]
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflowtaskresults"]
    verbs      = ["create", "patch"]
  }
}

resource "kubernetes_role_binding" "checks" {
  for_each = {
    executor = kubernetes_service_account.executor.metadata[0].name
    dispatch = kubernetes_service_account.dispatch.metadata[0].name
    report   = kubernetes_service_account.report.metadata[0].name
  }
  metadata {
    name      = "cicd-${each.key}"
    namespace = module.namespace.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = "cicd-${each.key}"
  }
  subject {
    kind      = "ServiceAccount"
    name      = each.value
    namespace = module.namespace.namespace
  }
  depends_on = [kubernetes_role.executor, kubernetes_role.dispatch, kubernetes_role.report]
}

resource "kubectl_manifest" "dispatch_template" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = "cicd-dispatch"
      namespace = module.namespace.namespace
    }
    spec = {
      entrypoint            = "dispatch"
      serviceAccountName    = kubernetes_service_account.dispatch.metadata[0].name
      activeDeadlineSeconds = 600
      ttlStrategy           = { secondsAfterCompletion = 7 * 24 * 3600 }
      podMetadata           = { annotations = { "linkerd.io/inject" = "disabled" } }
      podSpecPatch          = local.executor_pod_spec_patch
      nodeSelector          = { "kubernetes.io/arch" = "arm64" }
      tolerations           = [for key in ["spot", "arm64", "burstable"] : { key = key, operator = "Exists", effect = "NoSchedule" }]
      arguments = {
        parameters = [for name in local.dispatch_parameters : { name = name, value = "" }]
      }
      templates = [{
        name = "dispatch"
        retryStrategy = {
          limit       = local.dispatch_retry_limit
          retryPolicy = "Always"
          # NOTE: dispatch.mjs exits 64 when the delivery is empty or not a UUID, because random Workflow names make a retry create a second set. No parameter is interpolated into the expression, so a webhook header cannot inject into it.
          expression = "lastRetry.exitCode != '64'"
          backoff    = { duration = "10s", factor = 2, maxDuration = "5m" }
        }
        inputs = {
          parameters = [for name in local.dispatch_parameters : { name = name }]
        }
        container = {
          image   = local.node_image
          command = ["node", "/scripts/dispatch.mjs"]
          env = concat(
            [for name in local.dispatch_parameters : {
              name  = upper(name)
              value = "{{inputs.parameters.${name}}}"
            }],
            local.github_app_env,
            [for name, value in {
              NAMESPACE            = module.namespace.namespace
              ARGO_URL             = var.argo_url
              NODE_EXTRA_CA_CERTS  = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
              HOME                 = "/tmp"
              DISPATCH_ATTEMPT     = "{{retries}}"
              DISPATCH_RETRY_LIMIT = tostring(local.dispatch_retry_limit)
              PR_PLANS = jsonencode({
                repository = var.repository
                deploys    = { for key in keys(kubectl_manifest.tf_plan) : key => { dir = var.deploys[key].dir, paths = var.deploys[key].paths } }
                stack_path = local.pr_plan_stack_path
              })
            } : { name = name, value = value }],
          )
          volumeMounts = [{ name = "scripts", mountPath = "/scripts" }]
          resources = {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { memory = "256Mi" }
          }
        }
      }]
      volumes = [{ name = "scripts", configMap = { name = kubernetes_config_map.scripts.metadata[0].name } }]
    }
  })
  server_side_apply = true
  force_conflicts   = true
}

locals {
  # NOTE: Argo Events matches data filter values as unanchored regular expressions, so every string value is escaped and anchored.
  github_sensor_dependencies = [{
    name            = "pull_request"
    eventSourceName = local.event_source_name
    filters = {
      data = concat([for filter in [
        { path = "headers.X-Github-Event.0", value = ["pull_request"] },
        { path = "body.repository.full_name", value = [var.repository] },
        { path = "body.action", value = ["opened", "synchronize", "reopened"] },
        { path = "body.pull_request.base.ref", value = ["main"] },
        ] : { path = filter.path, type = "string", value = [for v in filter.value : "^${replace(v, local.filter_metachars, "\\$1")}$"] }], [
        # NOTE: GitHub's HMAC does not cover this header, and the value reaches Workflow names and dispatch.mjs.
        { path = "headers.X-Github-Delivery.0", type = "string", value = ["^[0-9a-fA-F-]{36}$"] },
      ])
    }
  }]

  github_sensor_triggers = [{
    template = {
      name       = "pull_request"
      conditions = "pull_request"
      argoWorkflow = {
        operation = "submit"
        source = {
          resource = {
            apiVersion = "argoproj.io/v1alpha1"
            kind       = "Workflow"
            metadata   = { generateName = "cicd-dispatch-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = "cicd-dispatch" }
              arguments           = { parameters = [for p in local.dispatch_parameters : { name = p, value = "" }] }
            }
          }
        }
        parameters = [for i, p in local.dispatch_parameters : {
          dest = "spec.arguments.parameters.${i}.value"
          src = { dependencyName = "pull_request", dataKey = {
            repo      = "body.repository.full_name"
            head_sha  = "body.pull_request.head.sha"
            pr_number = "body.pull_request.number"
            delivery  = "headers.X-Github-Delivery.0"
          }[p] }
        }]
      }
    }
  }]
}

module "sensor" {
  source = "../kube_argo_sensor"

  name                     = "github"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  rbac_rules               = local.sensor_rbac_rules

  dependencies = local.github_sensor_dependencies

  triggers = local.github_sensor_triggers

  depends_on = [kubectl_manifest.dispatch_template]
}
