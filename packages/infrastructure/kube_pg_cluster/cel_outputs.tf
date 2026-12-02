locals {
  kyverno_cel_policy_documents = [
    var.vpa_enabled ? jsonencode(local.cel_vpa_adjustments) : jsonencode(local.cel_resource_policy),
    jsonencode(local.cel_backup_gc),
    jsonencode(local.cel_backup_pdb),
  ]
}

output "kyverno_cel_policy_documents" {
  description = "CEL policy manifests for migration validation."
  value       = local.kyverno_cel_policy_documents
}
