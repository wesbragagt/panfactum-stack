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
