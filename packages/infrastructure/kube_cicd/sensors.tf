locals {
  # NOTE: GitHub owner, repo and branch names contain "." and other regex metacharacters that must match literally.
  filter_metachars = "/([.+*?()|\\[\\]{}^$\\\\])/"

  # NOTE: the trigger runs `argo submit`, which gets the referenced WorkflowTemplate, then lists the Workflow it created.
  sensor_rbac_rules = [
    { api_groups = ["argoproj.io"], resources = ["workflows"], verbs = ["create", "list"] },
    { api_groups = ["argoproj.io"], resources = ["workflowtemplates"], verbs = ["get"] },
  ]

  code_repos = { for key, project in var.projects : key => coalesce(project.code_repo_override, var.code_repo) }

  push_projects = { for key, project in var.projects : key => project if project.on_event.enabled }

  push_dependencies = { for key, project in local.push_projects : key => {
    name            = "push"
    eventSourceName = local.event_source_name
    filters = {
      data = [for filter in [
        { path = "headers.X-Github-Event.0", type = "string", value = ["push"] },
        { path = "body.repository.full_name", type = "string", value = [trimprefix(local.code_repos[key], "github.com/")] },
        { path = "body.ref", type = "string", value = ["refs/heads/main"] },
      ] : filter.type != "string" ? filter : merge(filter, { value = [for v in filter.value : "^${replace(v, local.filter_metachars, "\\$1")}$"] })]
      # NOTE: Argo Events exposes the webhook payload as event.body; the script filter ANDs with the data filters.
      script = length(project.on_event.paths) > 0 ? join("\n", [
        file("${path.module}/is_modified.lua"),
        "local json = [=[${jsonencode(project.on_event.paths)}]=]",
        "return is_modified(event.body, json)",
      ]) : null
    }
  } }

  # NOTE: a rollout project builds and deploys in one workflow; a build-only project runs its build template directly.
  push_workflow_templates = {
    for key, project in local.push_projects :
    key => project.rollout != null ? module.build_deploy[key].name : module.build[key].name
  }

  trusted_build_dependencies = { for key, image in kubectl_manifest.trusted_build : key => {
    name            = key
    eventSourceName = local.event_source_name
    filters = {
      data = [for filter in [
        { path = "headers.X-Github-Event.0", value = "push" },
        { path = "body.repository.full_name", value = var.trusted_build.images[key].repository },
        { path = "body.ref", value = "refs/heads/main" },
      ] : { path = filter.path, type = "string", value = ["^${replace(filter.value, local.filter_metachars, "\\$1")}$"] }]
      script = length(var.trusted_build.images[key].paths) > 0 ? join("\n", [
        file("${path.module}/is_modified.lua"),
        "local json = [=[${jsonencode(var.trusted_build.images[key].paths)}]=]",
        "return is_modified(event.body, json)",
      ]) : null
    }
  } }

  webhook_repositories = distinct(concat(
    var.checks.repositories,
    [for repo in values(local.code_repos) : trimprefix(repo, "github.com/")],
    [for image in values(try(var.trusted_build.images, {})) : image.repository],
  ))
}

module "push_sensor" {
  source   = "../kube_argo_sensor"
  for_each = local.push_projects

  name                     = "push-${each.key}"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false
  rbac_rules               = local.sensor_rbac_rules

  dependencies = [local.push_dependencies[each.key]]

  triggers = [{
    template = {
      name       = "push-${each.key}"
      conditions = "push"
      argoWorkflow = {
        operation = "submit"
        source = {
          resource = {
            apiVersion = "argoproj.io/v1alpha1"
            kind       = "Workflow"
            # NOTE: the workflow identity rule admits a project identity Workflow only when its name and template share a prefix
            # and its spec holds only the template reference and arguments.
            metadata = { generateName = "${local.push_workflow_templates[each.key]}-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = local.push_workflow_templates[each.key] }
              arguments           = each.value.rollout != null ? module.build_deploy[each.key].arguments : module.build[each.key].arguments
            }
          }
        }
        # NOTE: the pushed SHA, never the branch, so the build and the rollout use the same commit. Parameter 0 is
        # git_ref in both templates, and parameter 1 is git_sha in the build-deploy template.
        parameters = [for i in range(each.value.rollout != null ? 2 : 1) : {
          dest = "spec.arguments.parameters.${i}.value"
          src  = { dependencyName = "push", dataKey = "body.after" }
        }]
      }
    }
    retryStrategy = { steps = 1 }
  }]

  depends_on = [module.event_bus]
}

# NOTE: deploys start only from this module-owned Sensor; the checks dispatcher cannot start a trusted build.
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

  depends_on = [module.event_bus]
}
