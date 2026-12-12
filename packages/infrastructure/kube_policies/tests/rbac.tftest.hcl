mock_provider "aws" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "pf" {}

run "reader_roles_cannot_read_secrets" {
  command = plan

  assert {
    condition     = alltrue([for r in kubernetes_cluster_role.readers.rule : !contains(r.resources, "secrets")])
    error_message = "pf:readers must not have any rule on secrets."
  }

  assert {
    condition     = alltrue([for r in kubernetes_cluster_role.restricted_readers.rule : !contains(r.resources, "secrets")])
    error_message = "pf:restricted-readers must not have any rule on secrets."
  }
}
