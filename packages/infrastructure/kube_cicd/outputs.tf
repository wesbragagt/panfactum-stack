output "registry" {
  value = module.ecr_repos.registry
}

output "build_workflow_templates" {
  description = "WorkflowTemplate name per project; submit with `argo submit -n <namespace> --from workflowtemplate/<name>`"
  value       = { for key, build in module.build : key => build.name }
}

output "trusted_build" {
  description = "Operator-controlled ECR publishing identity and configured image destination"
  value = var.trusted_build == null ? null : {
    namespace       = module.trusted_build_namespace[0].namespace
    service_account = kubernetes_service_account.ecr_publisher[0].metadata[0].name
    role_arn        = module.ecr_publisher_identity[0].role_arn
    repository_url  = var.trusted_build.repository_url
    image           = local.dev_shell_image
  }
}

output "push_workflow_templates" {
  description = "WorkflowTemplate that each project's push Sensor submits"
  value       = local.push_workflow_templates
}

output "push_sensor_dependencies" {
  description = "Event dependency (data filters and path script) of each project's push Sensor"
  value       = local.push_dependencies
}

output "trusted_build_sensor_dependencies" {
  description = "Event dependency (data filters and path script) per trusted_build.images key of the trusted-build Sensor"
  value       = local.trusted_build_dependencies
}

output "github_sensor_dependencies" {
  description = "Event dependency (anchored data filters) of the github Sensor that receives pull request, push and check events"
  value       = local.github_sensor_dependencies
}

output "github_sensor_triggers" {
  description = "Workflow submit triggers of the github Sensor; refs reach cicd-dispatch base64 encoded"
  value       = local.github_sensor_triggers
}

output "webhook_repositories" {
  description = "Repositories (owner/name) whose GitHub webhook deliveries the EventSource accepts"
  value       = local.webhook_repositories
}

output "tf_runner" {
  description = "Shared admin runner identity for tf-apply workflows; null without deploys"
  value = length(var.deploys) == 0 ? null : {
    service_account = kubernetes_service_account.tf_runner[0].metadata[0].name
    namespace       = kubernetes_service_account.tf_runner[0].metadata[0].namespace
    vault_role      = vault_kubernetes_auth_backend_role.tf_runner[0].role_name
    role_arn        = module.tf_runner_workflow_identity[0].role_arn
  }
}

output "tf_planner" {
  description = "Read-only runner identity for pull request plans; null unless a deploy sets pr_plan"
  value = !local.tf_planner_enabled ? null : {
    service_account = kubernetes_service_account.tf_planner[0].metadata[0].name
    namespace       = kubernetes_service_account.tf_planner[0].metadata[0].namespace
    vault_role      = vault_kubernetes_auth_backend_role.tf_planner[0].role_name
    role_arn        = module.tf_planner_workflow_identity[0].role_arn
  }
}

output "slack" {
  description = "Slack approval wiring: the EventSource spec behind the /slack HTTPRoute, the Sensor dependency (filters and approver allowlist) per deploy, and the Secret it reads; null when no deploy sets slack"
  value = length(local.slack_deploys) == 0 ? null : {
    event_source        = local.slack_event_source_spec
    sensor_dependencies = local.slack_sensor_dependencies
    secret              = local.slack_app_secret_name
  }
}
