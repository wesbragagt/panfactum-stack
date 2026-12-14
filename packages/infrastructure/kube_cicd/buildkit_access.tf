locals {
  builder = try(var.trusted_build.builder, null)
}

resource "kubernetes_service_account" "buildkit_client" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = "buildkit-client"
    namespace = module.trusted_build_namespace[0].namespace
  }
}

# NOTE: BuildKit's TCP listener has no TLS. API port-forward uses Kubernetes authentication.
resource "kubernetes_network_policy_v1" "buildkit_ingress" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = "buildkit-api-port-forward-only"
    namespace = local.builder.namespace
  }
  spec {
    pod_selector {
      match_labels = { "panfactum.com/workload" = local.builder.statefulset }
    }
    policy_types = ["Ingress"]
  }
}

resource "kubernetes_role_v1" "buildkit_client" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = "cicd-buildkit-client"
    namespace = local.builder.namespace
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["statefulsets"]
    resource_names = [local.builder.statefulset]
    verbs          = ["get", "patch"]
  }
  rule {
    api_groups     = [""]
    resources      = ["pods"]
    resource_names = ["${local.builder.statefulset}-0"]
    verbs          = ["get"]
  }
  rule {
    api_groups     = [""]
    resources      = ["pods/portforward"]
    resource_names = ["${local.builder.statefulset}-0"]
    verbs          = ["get", "create"]
  }
}

resource "kubernetes_role_binding_v1" "buildkit_client" {
  count = local.builder == null ? 0 : 1

  metadata {
    name      = kubernetes_role_v1.buildkit_client[0].metadata[0].name
    namespace = local.builder.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.buildkit_client[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.buildkit_client[0].metadata[0].name
    namespace = module.trusted_build_namespace[0].namespace
  }
}
