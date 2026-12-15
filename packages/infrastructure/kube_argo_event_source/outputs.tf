output "service_account_name" {
  value = kubernetes_service_account.service_account.metadata[0].name
}

output "spec" {
  description = "The rendered EventSource spec"
  value       = local.event_source_spec
}
