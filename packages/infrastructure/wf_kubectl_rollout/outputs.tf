output "name" {
  description = "The name of the WorkflowTemplate"
  value       = var.name
}

output "entrypoint" {
  description = "The name of the first template in the Workflow"
  value       = local.entrypoint
}

output "arguments" {
  description = "The arguments to the WorkflowTemplate"
  value       = module.rollout_workflow.arguments
}

output "service_account_name" {
  description = "The ServiceAccount that runs the rollout pods; the only subject of the target namespace Roles"
  value       = module.rollout_workflow.service_account_name
}

output "scripts_config_map_name" {
  description = "The ConfigMap of scripts mounted into the rollout pods"
  value       = kubernetes_config_map.rollout_scripts.metadata[0].name
}
