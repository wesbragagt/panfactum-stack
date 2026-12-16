output "build" {
  description = "ECR repository URL per build key; pushes to main publish <repository_url>:<sha>"
  value       = { for key, repo in aws_ecr_repository.repo : key => repo.repository_url }
}

output "github_sensor_dependencies" {
  description = "Event dependency (anchored data filters) of the github Sensor that receives pull request events"
  value       = local.github_sensor_dependencies
}

output "github_sensor_triggers" {
  description = "Workflow submit triggers of the github Sensor"
  value       = local.github_sensor_triggers
}

output "deploy_sensor_dependencies" {
  description = "Event dependency (data filters and path script) per deploys key of the deploy Sensor"
  value       = local.deploy_dependencies
}

output "trusted_build_sensor_dependencies" {
  description = "Event dependency (data filters and path script) per build key of the trusted-build Sensor"
  value       = local.trusted_build_dependencies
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
  description = "Read-only runner identity for pull request plans; null without deploys"
  value = !local.tf_planner_enabled ? null : {
    service_account = kubernetes_service_account.tf_planner[0].metadata[0].name
    namespace       = kubernetes_service_account.tf_planner[0].metadata[0].namespace
    vault_role      = vault_kubernetes_auth_backend_role.tf_planner[0].role_name
    role_arn        = module.tf_planner_aws_identity[0].role_arn
  }
}
