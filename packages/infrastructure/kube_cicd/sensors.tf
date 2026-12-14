locals {
  code_repos = { for key, project in var.projects : key => coalesce(project.code_repo_override, var.code_repo) }

  push_projects = { for key, project in var.projects : key => project if length(project.trigger_branches) > 0 }

  # NOTE: a rollout project builds and deploys in one workflow; a build-only project runs its build template directly.
  push_workflow_templates = {
    for key, project in local.push_projects :
    key => project.rollout != null ? module.build_deploy[key].name : module.build[key].name
  }

  webhook_repositories = distinct(concat(
    var.checks.repositories,
    [for repo in values(local.code_repos) : trimprefix(repo, "github.com/")],
  ))
}

module "push_sensor" {
  source   = "../kube_argo_sensor"
  for_each = local.push_projects

  name                     = "push-${each.key}"
  namespace                = module.namespace.namespace
  vpa_enabled              = false
  controller_nodes_enabled = false

  dependencies = [{
    name            = "push"
    eventSourceName = local.event_source_name
    filters = {
      data = [
        { path = "headers.X-Github-Event.0", type = "string", value = ["push"] },
        { path = "body.repository.full_name", type = "string", value = [trimprefix(local.code_repos[each.key], "github.com/")] },
        { path = "body.ref", type = "string", value = [for branch in each.value.trigger_branches : "refs/heads/${branch}"] },
      ]
      # NOTE: Argo Events exposes the webhook payload as event.body; the script filter ANDs with the data filters.
      script = length(each.value.trigger_paths) > 0 ? join("\n", [
        file("${path.module}/is_modified.lua"),
        "local json = [=[${jsonencode(each.value.trigger_paths)}]=]",
        "return is_modified(event.body, json)",
      ]) : null
    }
  }]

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
            metadata   = { generateName = "push-${each.key}-", namespace = module.namespace.namespace }
            spec = {
              workflowTemplateRef = { name = local.push_workflow_templates[each.key] }
              podSpecPatch        = local.executor_pod_spec_patch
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
