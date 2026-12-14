locals {
  slack_app_secret_name = "slack-app"
  slack_deploys         = { for key, deploy in var.deploys : key => deploy.slack if deploy.slack != null }

  # NOTE: Argo Events passes the Slack interaction payload as the event data itself, without a body wrapper.
  slack_click_fields = {
    action     = "actions.0.action_id"
    channel    = "container.channel_id"
    message_ts = "container.message_ts"
    user_id    = "user.id"
    user_name  = "user.name"
    workflow   = "actions.0.value"
  }

  # NOTE: each source type in Argo Events runs its own HTTP server per port, so Slack cannot share the github
  # EventSource's port. A separate EventSource also keeps GitHub webhooks running if the Slack Secret is missing.
  slack_event_source_spec = {
    service = {
      ports = [{ name = "default", port = 12000, targetPort = 12000 }]
    }
    slack = {
      default = {
        webhook = {
          endpoint = "/slack"
          port     = "12000"
          method   = "POST"
        }
        token = {
          name = local.slack_app_secret_name
          key  = "bot_token"
        }
        # NOTE: Argo Events verifies X-Slack-Signature and its timestamp only when signingSecret is set.
        signingSecret = {
          name = local.slack_app_secret_name
          key  = "signing_secret"
        }
      }
    }
  }

  # NOTE: data filter values are unanchored regular expressions, so every value is anchored. The generated
  # five-character suffix keeps one deploy's pattern from matching another deploy's workflows.
  slack_sensor_dependencies = { for key, slack in local.slack_deploys : key => {
    name            = "deploy_${replace(key, "-", "_")}"
    eventSourceName = "slack"
    filters = {
      data = [
        { path = "type", type = "string", value = ["^block_actions$"] },
        { path = "actions.0.action_id", type = "string", value = ["^(approve|reject)$"] },
        { path = "actions.0.value", type = "string", value = ["^tf-apply-${key}-[a-z0-9]{5}$"] },
        { path = "user.id", type = "string", value = [for id in slack.approver_user_ids : "^${id}$"] },
      ]
    }
  } }
}

module "slack_event_source" {
  count  = length(local.slack_deploys) > 0 ? 1 : 0
  source = "../kube_argo_event_source"

  name                     = "slack"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  event_source_spec        = local.slack_event_source_spec

  depends_on = [module.event_bus]
}

resource "kubernetes_service_account" "slack_approver" {
  count = length(local.slack_deploys) > 0 ? 1 : 0

  metadata {
    name      = "slack-approver"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role" "slack_approver" {
  count = length(local.slack_deploys) > 0 ? 1 : 0

  metadata {
    name      = "slack-approver"
    namespace = module.namespace.namespace
  }
  # NOTE: argo node set, resume and stop read the Workflow, then update or merge-patch it.
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflows"]
    verbs      = ["get", "patch", "update"]
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["workflowtaskresults"]
    verbs      = ["create", "patch"]
  }
}

resource "kubernetes_role_binding" "slack_approver" {
  count = length(local.slack_deploys) > 0 ? 1 : 0

  metadata {
    name      = "slack-approver"
    namespace = module.namespace.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.slack_approver[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.slack_approver[0].metadata[0].name
    namespace = module.namespace.namespace
  }
}

resource "kubectl_manifest" "slack_approver" {
  count = length(local.slack_deploys) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = "slack-approver"
      namespace = module.namespace.namespace
    }
    spec = {
      entrypoint            = "decide"
      serviceAccountName    = kubernetes_service_account.slack_approver[0].metadata[0].name
      activeDeadlineSeconds = 900
      # NOTE: one click at a time, so a second click sees the first outcome and cannot stop an approved apply.
      synchronization = { mutex = { name = "slack-approver" } }
      ttlStrategy     = { secondsAfterCompletion = 7 * 24 * 3600 }
      podMetadata     = { annotations = { "linkerd.io/inject" = "disabled" } }
      podSpecPatch    = local.executor_pod_spec_patch
      nodeSelector    = { "kubernetes.io/arch" = "arm64" }
      tolerations     = [for key in ["spot", "arm64", "burstable"] : { key = key, operator = "Exists", effect = "NoSchedule" }]
      securityContext = { runAsUser = 1000, runAsGroup = 1000 }
      arguments = {
        parameters = [for name in concat(["deploy"], keys(local.slack_click_fields)) : { name = name }]
      }
      volumes = [
        { name = "tmp", emptyDir = { sizeLimit = "64Mi" } },
        { name = "tf-apply-scripts", configMap = { name = kubernetes_config_map.tf_apply_scripts[0].metadata[0].name } },
      ]
      templates = [{
        name = "decide"
        container = {
          image   = local.dev_shell_image
          command = ["bash", "/scripts/tf-apply-slack.sh", "decide"]
          env = concat(
            [for name in concat(["deploy"], keys(local.slack_click_fields)) : { name = upper(name), value = "{{workflow.parameters.${name}}}" }],
            [for name, value in { NAMESPACE = module.namespace.namespace, HOME = "/tmp", KUBECONFIG = "/tmp/kubeconfig" } : { name = name, value = value }],
            [{ name = "SLACK_BOT_TOKEN", valueFrom = { secretKeyRef = { name = local.slack_app_secret_name, key = "bot_token" } } }],
          )
          volumeMounts = [{ name = "tmp", mountPath = "/tmp" }, { name = "tf-apply-scripts", mountPath = "/scripts" }]
          resources = {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { memory = "512Mi" }
          }
        }
      }]
    }
  })

  server_side_apply = true
  force_conflicts   = true
}

module "slack_sensor" {
  count  = length(local.slack_deploys) > 0 ? 1 : 0
  source = "../kube_argo_sensor"

  name                     = "slack"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  rbac_rules               = local.sensor_rbac_rules

  dependencies = values(local.slack_sensor_dependencies)

  triggers = [for key, dependency in local.slack_sensor_dependencies : {
    template = {
      name       = dependency.name
      conditions = dependency.name
      argoWorkflow = {
        operation = "submit"
        source = {
          resource = {
            apiVersion = "argoproj.io/v1alpha1"
            kind       = "Workflow"
            metadata   = { generateName = "slack-approver-${key}-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = "slack-approver" }
              arguments = { parameters = concat(
                [{ name = "deploy", value = key }],
                [for name in keys(local.slack_click_fields) : { name = name, value = "" }],
              ) }
            }
          }
        }
        parameters = [for i, name in keys(local.slack_click_fields) : {
          dest = "spec.arguments.parameters.${i + 1}.value"
          src  = { dependencyName = dependency.name, dataKey = local.slack_click_fields[name], value = "" }
        }]
      }
    }
  }]

  depends_on = [module.slack_event_source, kubectl_manifest.slack_approver]
}
