locals {
  # NOTE: GitHub owner, repo and branch names contain "." and other regex metacharacters that must match literally.
  filter_metachars = "/([.+*?()|\\[\\]{}^$\\\\])/"

  # NOTE: the trigger runs `argo submit`, which gets the referenced WorkflowTemplate, then lists the Workflow it created.
  sensor_rbac_rules = [
    { api_groups = ["argoproj.io"], resources = ["workflows"], verbs = ["create", "list"] },
    { api_groups = ["argoproj.io"], resources = ["workflowtemplates"], verbs = ["get"] },
  ]

  push_filters = [for filter in [
    { path = "headers.X-Github-Event.0", value = "push" },
    { path = "body.repository.full_name", value = var.repository },
    { path = "body.ref", value = "refs/heads/main" },
  ] : { path = filter.path, type = "string", value = ["^${replace(filter.value, local.filter_metachars, "\\$1")}$"] }]

  trusted_build_dependencies = { for key, image in var.build : key => {
    name            = key
    eventSourceName = local.event_source_name
    filters = {
      data = local.push_filters
      script = length(var.build[key].paths) > 0 ? join("\n", [
        file("${path.module}/is_modified.lua"),
        "local json = [=[${jsonencode(var.build[key].paths)}]=]",
        "return is_modified(event.body, json)",
      ]) : null
    }
  } }

  # NOTE: a superset of what the select step in tf-apply-<key> matches, because the Sensor cannot read the local module calls.
  deploy_dependencies = { for key, deploy in var.deploys : key => {
    name            = key
    eventSourceName = local.event_source_name
    filters = {
      data = local.push_filters
      # NOTE: Argo Events exposes the webhook payload as event.body; the script filter ANDs with the data filters.
      script = join("\n", [
        file("${path.module}/is_modified.lua"),
        "local json = [=[${jsonencode(concat(
          ["${var.deploys[key].dir}/**", "environments/panfactum.hcl", "environments/providers/**", "*.yaml", "infrastructure/**", "${local.pr_plan_stack_path}/packages/infrastructure/**"],
          [for i in range(1, length(split("/", var.deploys[key].dir))) : "${join("/", slice(split("/", var.deploys[key].dir), 0, i))}/*.yaml"],
          var.deploys[key].paths,
        ))}]=]",
        "return is_modified(event.body, json)",
      ])
    }
  } }
}

# NOTE: deploys start only from these module-owned Sensors; the pull request dispatcher cannot start them.
module "trusted_build_sensor" {
  source = "../kube_argo_sensor"
  count  = length(local.trusted_build_dependencies) > 0 ? 1 : 0

  name                     = "trusted-build"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  rbac_rules               = local.sensor_rbac_rules

  dependencies = values(local.trusted_build_dependencies)

  triggers = [for key, dependency in local.trusted_build_dependencies : {
    template = {
      name       = dependency.name
      conditions = dependency.name
      argoWorkflow = {
        operation = "submit"
        source = {
          resource = {
            apiVersion = "argoproj.io/v1alpha1"
            kind       = "Workflow"
            metadata   = { name = "${kubectl_manifest.trusted_build[key].name}-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = kubectl_manifest.trusted_build[key].name }
              arguments           = { parameters = [{ name = "git_sha", value = "" }] }
            }
          }
        }
        # NOTE: the name derives from the pushed SHA, so a redelivered push cannot start a second build of the same tag.
        parameters = [
          { dest = "metadata.name", operation = "append", src = { dependencyName = dependency.name, dataTemplate = "{{ .Input.body.after | trunc 12 }}" } },
          { dest = "spec.arguments.parameters.0.value", src = { dependencyName = dependency.name, dataKey = "body.after" } },
        ]
      }
    }
    retryStrategy = { steps = 1 }
  }]

  depends_on = [module.event_bus, kubectl_manifest.trusted_build]
}

module "deploy_sensor" {
  source = "../kube_argo_sensor"
  count  = length(local.deploy_dependencies) > 0 ? 1 : 0

  name                     = "deploy"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  rbac_rules               = local.sensor_rbac_rules

  dependencies = values(local.deploy_dependencies)

  triggers = [for key, dependency in local.deploy_dependencies : {
    template = {
      name       = dependency.name
      conditions = dependency.name
      argoWorkflow = {
        operation = "submit"
        source = {
          resource = {
            apiVersion = "argoproj.io/v1alpha1"
            kind       = "Workflow"
            metadata   = { name = "${kubectl_manifest.tf_apply[key].name}-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = kubectl_manifest.tf_apply[key].name }
              arguments           = { parameters = [{ name = "git_sha", value = "" }, { name = "before_sha", value = "" }] }
            }
          }
        }
        # NOTE: the name derives from the pushed SHA, so a redelivered push cannot apply the same commit twice.
        parameters = [
          { dest = "metadata.name", operation = "append", src = { dependencyName = dependency.name, dataTemplate = "{{ .Input.body.after | trunc 12 }}" } },
          { dest = "spec.arguments.parameters.0.value", src = { dependencyName = dependency.name, dataKey = "body.after" } },
          { dest = "spec.arguments.parameters.1.value", src = { dependencyName = dependency.name, dataKey = "body.before" } },
        ]
      }
    }
    retryStrategy = { steps = 1 }
  }]

  depends_on = [module.event_bus, kubectl_manifest.tf_apply]
}
