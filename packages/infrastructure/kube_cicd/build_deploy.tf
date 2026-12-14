module "rollout" {
  source   = "../wf_kubectl_rollout"
  for_each = { for key, project in var.projects : key => project if project.rollout != null }

  name                       = "rollout-${each.key}"
  namespace                  = module.namespace.namespace
  pull_through_cache_enabled = var.pull_through_cache_enabled
  oidc_provider              = var.oidc_provider

  workflow_service_account_namespace = module.namespace.namespace
  image_repository                   = "${module.ecr_repos.registry}/${module.ecr_repos.repos[each.value.build.image_repo].name}"
  target_namespace                   = each.value.rollout.target_namespace
  deployments                        = each.value.rollout.deployments
  rollout_timeout_seconds            = each.value.rollout.rollout_timeout_seconds
  init_jobs                          = each.value.rollout.init_jobs
  main_guard = {
    script                 = file("${path.module}/scripts/on-main.sh")
    code_repo              = local.code_repos[each.key]
    github_app_secret_name = local.github_app_secret_name
    node_image             = local.node_image
  }
}

module "build_deploy" {
  source   = "../wf_spec"
  for_each = module.rollout

  name                       = "build-deploy-${each.key}"
  namespace                  = module.namespace.namespace
  pull_through_cache_enabled = var.pull_through_cache_enabled
  oidc_provider              = var.oidc_provider

  passthrough_parameters = [
    { name = "git_ref", value = "" },
    { name = "git_sha", value = "" },
  ]

  entrypoint = "entry"
  templates = [{
    name = "entry"
    dag = {
      tasks = [
        {
          name        = "build-image"
          templateRef = { name = module.build[each.key].name, template = module.build[each.key].entrypoint }
        },
        {
          name        = "kubectl-rollout"
          templateRef = { name = each.value.name, template = each.value.entrypoint }
          depends     = "build-image"
        },
      ]
    }
  }]
}

resource "kubectl_manifest" "build_deploy" {
  for_each = module.build_deploy

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "WorkflowTemplate"
    metadata = {
      name      = each.value.name
      namespace = module.namespace.namespace
      labels    = each.value.labels
    }
    spec = merge(each.value.workflow_spec, {
      # NOTE: Argo queues mutex waiters by priority then creation time, so rollouts apply in push order.
      synchronization = { mutex = { name = "build-deploy-${each.key}" } }
    })
  })

  server_side_apply = true
  force_conflicts   = true
}
