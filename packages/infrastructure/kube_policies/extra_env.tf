locals {

  // These are injected in REVERSE order
  common_env = concat(
    [for k, v in var.common_env : { name = k, value = v }],
    [for k, v in var.common_secrets : { name = k, valueFrom = {
      secretKeyRef = {
        key      = k
        name     = "common-secrets-from-kube-policies"
        optional = false
      }
    } }],
    [
      {
        name       = "CONTAINER_IMAGE"
        expression = "c.image"
      },
      {
        name       = "CONTAINER_IMAGE_TAG"
        expression = "c.image.split(':')[size(c.image.split(':')) - 1]"
      },
      {
        name       = "CONTAINER_IMAGE_REPO"
        expression = "c.image.split('/').slice(1, size(c.image.split('/'))).join('/')"
      },
      {
        name       = "CONTAINER_IMAGE_REGISTRY"
        expression = "c.image.split('/')[0]"
      },
      {
        name       = "POD_TERMINATION_GRACE_PERIOD_SECONDS"
        expression = "string(object.spec.?terminationGracePeriodSeconds.orValue(30))"
      },
      {
        name = "POD_IP"
        valueFrom = {
          fieldRef = {
            apiVersion = "v1"
            fieldPath  = "status.podIP"
          }
        }
      },
      {
        name = "POD_NAME"
        valueFrom = {
          fieldRef = {
            apiVersion = "v1"
            fieldPath  = "metadata.name"
          }
        }
      },
      {
        name       = "POD_NAMESPACE"
        expression = "request.namespace"
      },
      {
        name       = "NAMESPACE"
        expression = "request.namespace"
      },
      {
        name = "POD_SERVICE_ACCOUNT"
        valueFrom = {
          fieldRef = {
            apiVersion = "v1"
            fieldPath  = "spec.serviceAccountName"
          }
        }
      },
      {
        name = "NODE_NAME"
        valueFrom = {
          fieldRef = {
            apiVersion = "v1"
            fieldPath  = "spec.nodeName"
          }
        }
      },
      {
        name = "NODE_IP"
        valueFrom = {
          fieldRef = {
            apiVersion = "v1"
            fieldPath  = "status.hostIP"
          }
        }
      },
      {
        name = "CONTAINER_CPU_REQUEST"
        valueFrom = {
          resourceFieldRef = {
            resource = "requests.cpu"
          }
        }
      },
      {
        name = "CONTAINER_MEMORY_REQUEST"
        valueFrom = {
          resourceFieldRef = {
            resource = "requests.memory"
          }
        }
      },
      {
        name = "CONTAINER_MEMORY_LIMIT"
        valueFrom = {
          resourceFieldRef = {
            resource = "limits.memory"
          }
        }
      },
      {
        name = "GOMEMLIMIT"
        valueFrom = {
          resourceFieldRef = {
            resource = "requests.memory"
          }
        }
      },
      {
        name = "CONTAINER_EPHEMERAL_STORAGE_REQUEST"
        valueFrom = {
          resourceFieldRef = {
            resource = "requests.ephemeral-storage"
          }
        }
      },
      {
        name = "CONTAINER_EPHEMERAL_STORAGE_LIMIT"
        valueFrom = {
          resourceFieldRef = {
            resource = "limits.ephemeral-storage"
          }
        }
      }
    ]
  )
}

resource "kubernetes_secret" "common" {
  metadata {
    name      = "common-secrets-from-kube-policies"
    namespace = "kyverno"
    labels    = data.pf_kube_labels.labels.labels
  }
  data = var.common_secrets

  # Kyverno adds this label when it clones the secret, so drop it from the diff.
  lifecycle {
    ignore_changes = [metadata[0].labels["generate.kyverno.io/clone-source"]]
  }
}

module "secret_sync" {
  source                       = "../kube_sync_secret"
  secret_name                  = kubernetes_secret.common.metadata[0].name
  secret_namespace             = kubernetes_secret.common.metadata[0].namespace
  kyverno_cel_policies_enabled = var.kyverno_cel_policies_enabled
}
