locals {
  buildkit_namespace = "buildkit"
  # NOTE: kube_buildkit names one StatefulSet per architecture; an image with an arm64 platform builds on the arm64 one.
  builders = { for key, image in var.build : key => contains(image.platforms, "linux/arm64") ? "buildkit-arm64" : "buildkit-amd64" }
}

resource "kubernetes_service_account" "buildkit_client" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "buildkit-client"
    namespace = module.trusted_build_namespace[0].namespace
  }
}

# NOTE: BuildKit's TCP listener has no TLS. API port-forward uses Kubernetes authentication.
resource "kubernetes_network_policy_v1" "buildkit_ingress" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "buildkit-api-port-forward-only"
    namespace = local.buildkit_namespace
  }
  spec {
    pod_selector {
      match_expressions {
        key      = "panfactum.com/workload"
        operator = "In"
        values   = distinct(values(local.builders))
      }
    }
    policy_types = ["Ingress"]
  }
}

resource "kubernetes_role_v1" "buildkit_client" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = "cicd-buildkit-client"
    namespace = local.buildkit_namespace
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["statefulsets"]
    resource_names = distinct(values(local.builders))
    verbs          = ["get", "patch"]
  }
  rule {
    api_groups     = [""]
    resources      = ["pods"]
    resource_names = [for statefulset in distinct(values(local.builders)) : "${statefulset}-0"]
    verbs          = ["get"]
  }
  rule {
    api_groups     = [""]
    resources      = ["pods/portforward"]
    resource_names = [for statefulset in distinct(values(local.builders)) : "${statefulset}-0"]
    verbs          = ["get", "create"]
  }
}

resource "kubernetes_role_binding_v1" "buildkit_client" {
  count = length(var.build) > 0 ? 1 : 0

  metadata {
    name      = kubernetes_role_v1.buildkit_client[0].metadata[0].name
    namespace = local.buildkit_namespace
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
