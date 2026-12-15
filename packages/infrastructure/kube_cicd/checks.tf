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
  dispatch_parameters = ["repo", "event", "action", "ref_b64", "base_ref_b64", "head_sha", "before_sha", "pr_number", "check_run_id", "check_suite_id", "sender", "sender_type", "delivery"]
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

resource "kubernetes_service_account" "job" {
  metadata {
    name      = "cicd-job"
    namespace = module.namespace.namespace
  }
  automount_service_account_token = false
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
  # NOTE: list and patch stop superseded PR runs; policy dispatch-updates limits patch to spec.shutdown of job Workflows.
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflows"]
    verbs      = ["create", "get", "list", "patch"]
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

# NOTE: Workflows have no status subresource, so a patch could also resume a suspended node through status.
# The dispatcher may only set spec.shutdown to Stop on the PR job Workflows it creates.
resource "kubectl_manifest" "dispatch_update_admission" {
  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "${var.namespace}-dispatch-updates" }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        resourceRules = [
          { apiGroups = ["argoproj.io"], apiVersions = ["v1alpha1"], operations = ["UPDATE", "DELETE"], resources = ["workflows"] },
        ]
      }
      matchConditions = [{
        name       = "dispatcher"
        expression = "request.userInfo.username == 'system:serviceaccount:${module.namespace.namespace}:${kubernetes_service_account.dispatch.metadata[0].name}'"
      }]
      validations = [
        {
          expression = <<-CEL
            request.operation == 'UPDATE' &&
            ['cicd.homelab/repo', 'cicd.homelab/pr', 'cicd.homelab/file-hash', 'cicd.homelab/sha'].all(l, l in oldObject.metadata.?labels.orValue({})) &&
            !('workflowTemplateRef' in dyn(oldObject.spec)) &&
            dyn(oldObject.spec).?serviceAccountName.orValue('') == '${kubernetes_service_account.job.metadata[0].name}'
          CEL
          message    = "dispatch update rule: cicd-dispatch may only update pull request job Workflows (job labels, no workflowTemplateRef, service account ${kubernetes_service_account.job.metadata[0].name})"
        },
        {
          expression = <<-CEL
            dyn(object.spec).?shutdown.orValue('') == 'Stop' &&
            dyn(object.spec).all(k, k == 'shutdown' || (k in dyn(oldObject.spec) && dyn(object.spec)[k] == dyn(oldObject.spec)[k])) &&
            dyn(oldObject.spec).all(k, k == 'shutdown' || k in dyn(object.spec)) &&
            dyn(object).?status.orValue({}) == dyn(oldObject).?status.orValue({}) &&
            object.metadata.?labels.orValue({}) == oldObject.metadata.?labels.orValue({}) &&
            object.metadata.?annotations.orValue({}) == oldObject.metadata.?annotations.orValue({}) &&
            object.metadata.?finalizers.orValue([]) == oldObject.metadata.?finalizers.orValue([]) &&
            object.metadata.?ownerReferences.orValue([]) == oldObject.metadata.?ownerReferences.orValue([])
          CEL
          message    = "dispatch update rule: cicd-dispatch may only set spec.shutdown to Stop and change nothing else"
        },
      ]
    }
  })
}

resource "kubectl_manifest" "dispatch_update_admission_binding" {
  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "${var.namespace}-dispatch-updates" }
    spec = {
      policyName        = kubectl_manifest.dispatch_update_admission.name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = module.namespace.namespace } }
      }
    }
  })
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
        parameters = concat(
          [for name in local.dispatch_parameters : { name = name, value = "" }],
          [{ name = "files_override", value = "" }],
        )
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
          parameters = [for name in concat(local.dispatch_parameters, ["files_override"]) : { name = name }]
        }
        container = {
          image   = local.node_image
          command = ["node", "/scripts/dispatch.mjs"]
          env = concat(
            [for name in concat(local.dispatch_parameters, ["files_override"]) : {
              name  = upper(name)
              value = "{{inputs.parameters.${name}}}"
            }],
            [for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } : {
              name                           = env
              valueFrom                      = { secretKeyRef = { name = local.github_app_secret_name, key = key } }
            }],
            [for name, value in {
              NAMESPACE                  = module.namespace.namespace
              ARGO_URL                   = var.checks.argo_url
              NODE_IMAGE                 = local.node_image
              SCRIPTS_CONFIG_MAP         = kubernetes_config_map.scripts.metadata[0].name
              JOB_SERVICE_ACCOUNT        = kubernetes_service_account.job.metadata[0].name
              EXECUTOR_SERVICE_ACCOUNT   = kubernetes_service_account.executor.metadata[0].name
              REPORT_SERVICE_ACCOUNT     = kubernetes_service_account.report.metadata[0].name
              NODE_EXTRA_CA_CERTS        = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
              HOME                       = "/tmp"
              EXECUTOR_POD_SPEC_PATCH    = local.executor_pod_spec_patch
              DOCKER_NAMESPACE           = kubernetes_role_binding.docker_coordinator.metadata[0].namespace
              DOCKER_COORDINATOR_ACCOUNT = kubernetes_service_account.docker_coordinator.metadata[0].name
              DOCKER_CLI_IMAGE           = local.docker_cli_image
              DOCKER_DAEMON_IMAGE        = local.docker_daemon_image
              DISPATCH_ATTEMPT           = "{{retries}}"
              DISPATCH_RETRY_LIMIT       = tostring(local.dispatch_retry_limit)
              PR_PLANS = jsonencode({
                repository = local.infra_repository
                deploys    = { for key in keys(kubectl_manifest.tf_plan) : key => var.deploys[key].tf_apply_dir }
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
  github_sensor_dependencies = [for name, filters in {
    pull_request = [
      { path = "body.action", type = "string", value = ["opened", "synchronize", "reopened"] },
      { path = "body.pull_request.author_association", type = "string", value = ["OWNER", "MEMBER", "COLLABORATOR"] },
    ]
    push        = [{ path = "body.deleted", type = "bool", value = ["false"] }]
    check_run   = [{ path = "body.action", type = "string", value = ["rerequested"] }]
    check_suite = [{ path = "body.action", type = "string", value = ["rerequested"] }]
    } : {
    name            = name
    eventSourceName = local.event_source_name
    filters = {
      data = concat([for filter in concat([
        { path = "headers.X-Github-Event.0", type = "string", value = [name] },
        { path = "body.repository.full_name", type = "string", value = var.checks.repositories },
        ], filters) : filter.type != "string" ? filter : merge(filter, { value = [for v in filter.value : "^${replace(v, local.filter_metachars, "\\$1")}$"] })], [
        # NOTE: GitHub's HMAC does not cover this header, and the value reaches Workflow names and dispatch.mjs.
        { path = "headers.X-Github-Delivery.0", type = "string", value = ["^[0-9a-fA-F-]{36}$"] },
      ])
    }
  }]
}

locals {
  # NOTE: Argo substitutes {{...}} in Workflow arguments inside the controller, so refs are base64 encoded here and decoded by dispatch.mjs.
  github_sensor_triggers = [for name, fields in {
    pull_request = {
      ref_b64      = "body.pull_request.head.ref"
      base_ref_b64 = "body.pull_request.base.ref"
      head_sha     = "body.pull_request.head.sha"
      pr_number    = "body.pull_request.number"
    }
    push = {
      ref_b64    = "body.ref"
      head_sha   = "body.after"
      before_sha = "body.before"
    }
    check_run = {
      head_sha     = "body.check_run.head_sha"
      check_run_id = "body.check_run.id"
      sender       = "body.sender.login"
    }
    check_suite = {
      head_sha       = "body.check_suite.head_sha"
      check_suite_id = "body.check_suite.id"
      sender         = "body.sender.login"
      sender_type    = "body.sender.type"
    }
    } : {
    template = {
      name       = name
      conditions = name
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
          src = merge(
            { dependencyName = name, value = p == "event" ? name : "" },
            { for key, path in { (endswith(p, "_b64") ? "dataTemplate" : "dataKey") = lookup(merge({ repo = "body.repository.full_name", action = "body.action", delivery = "headers.X-Github-Delivery.0" }, fields), p, "") } : key => key == "dataTemplate" ? "{{ .Input.${path} | b64enc }}" : path if path != "" },
          )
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
