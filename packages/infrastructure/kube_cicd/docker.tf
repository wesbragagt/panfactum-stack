data "aws_caller_identity" "docker" {}

data "aws_region" "docker" {}

locals {
  docker_registry     = "${data.aws_caller_identity.docker.account_id}.dkr.ecr.${data.aws_region.docker.region}.amazonaws.com/docker-hub/library"
  docker_namespace    = "${var.namespace}-docker"
  docker_cli_image    = "${local.docker_registry}/docker:28-cli@sha256:625d9431a9f54c5a2bc90f24f0e1c3d55b1349fd857dd85035f98c2c9acbdd4d"
  docker_daemon_image = "${local.docker_registry}/docker:28-dind@sha256:2a232a42256f70d78e3cc5d2b5d6b3276710a0de0596c145f627ecfae90282ac"

  # NOTE: Panfactum injects downward-API metadata after Job creation.
  docker_metadata_env_source = <<-CEL
    (has(e.valueFrom.fieldRef) && e.name in variables.podFields &&
      e.valueFrom.fieldRef.fieldPath == variables.podFields[e.name]) ||
    (has(e.valueFrom.resourceFieldRef) && e.name in variables.resourceFields &&
      e.valueFrom.resourceFieldRef.resource == variables.resourceFields[e.name] &&
      !has(e.valueFrom.resourceFieldRef.containerName))
  CEL
}

resource "kubectl_manifest" "docker_admission" {
  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = local.docker_namespace }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods", "pods/ephemeralcontainers"]
        }]
      }
      variables = [
        {
          name = "podFields"
          expression = jsonencode({
            NODE_IP             = "status.hostIP"
            NODE_NAME           = "spec.nodeName"
            POD_SERVICE_ACCOUNT = "spec.serviceAccountName"
            POD_NAME            = "metadata.name"
            POD_IP              = "status.podIP"
          })
        },
        {
          name = "resourceFields"
          expression = jsonencode({
            CONTAINER_EPHEMERAL_STORAGE_LIMIT   = "limits.ephemeral-storage"
            CONTAINER_EPHEMERAL_STORAGE_REQUEST = "requests.ephemeral-storage"
            GOMEMLIMIT                          = "requests.memory"
            CONTAINER_MEMORY_LIMIT              = "limits.memory"
            CONTAINER_MEMORY_REQUEST            = "requests.memory"
            CONTAINER_CPU_REQUEST               = "requests.cpu"
          })
        },
        {
          name       = "daemonMetadata"
          expression = <<-CEL
            {
              'NAMESPACE': request.namespace,
              'POD_NAMESPACE': request.namespace,
              'POD_TERMINATION_GRACE_PERIOD_SECONDS': string(object.spec.?terminationGracePeriodSeconds.orValue(30)),
              'CONTAINER_IMAGE': '${local.docker_daemon_image}',
              'CONTAINER_IMAGE_REGISTRY': '${split("/", local.docker_daemon_image)[0]}',
              'CONTAINER_IMAGE_REPO': '${join("/", slice(split("/", local.docker_daemon_image), 1, length(split("/", local.docker_daemon_image))))}',
              'CONTAINER_IMAGE_TAG': '${element(reverse(split(":", local.docker_daemon_image)), 0)}'
            }
          CEL
        },
      ]
      validations = [
        {
          expression = <<-CEL
            object.spec.runtimeClassName == 'kata' &&
            object.spec.nodeSelector['kubernetes.io/arch'] == 'amd64' &&
            object.spec.nodeSelector['karpenter.sh/nodepool'] == 'kata-cicd' &&
            (request.operation == 'UPDATE' ||
              (!has(object.spec.nodeName) && request.userInfo.username in
                ['system:serviceaccount:kube-system:job-controller', 'system:kube-controller-manager'])) &&
            object.spec.serviceAccountName == 'docker-job' &&
            object.spec.automountServiceAccountToken == false &&
            object.spec.restartPolicy == 'Never' &&
            has(object.metadata.ownerReferences) &&
            object.metadata.ownerReferences.exists(o, o.apiVersion == 'batch/v1' && o.kind == 'Job' && o.controller == true)
          CEL
          message    = "Docker jobs require the dedicated Kata CI pool and a tokenless service account."
        },
        {
          expression = <<-CEL
            (!has(object.spec.hostNetwork) || !object.spec.hostNetwork) &&
            (!has(object.spec.hostPID) || !object.spec.hostPID) &&
            (!has(object.spec.hostIPC) || !object.spec.hostIPC) &&
            (!has(object.spec.shareProcessNamespace) || !object.spec.shareProcessNamespace) &&
            object.spec.securityContext.seccompProfile.type == 'RuntimeDefault' &&
            !has(object.spec.securityContext.sysctls) &&
            (!has(object.spec.resourceClaims) || size(object.spec.resourceClaims) == 0) &&
            (!has(object.spec.ephemeralContainers) || size(object.spec.ephemeralContainers) == 0) &&
            size(object.spec.volumes) == 3 &&
            object.spec.volumes.all(v, has(v.emptyDir) && v.name in ['workspace', 'socket', 'storage'])
          CEL
          message    = "Docker jobs require isolated namespaces and three pod-local emptyDir volumes."
        },
        {
          expression = <<-CEL
            size(object.spec.containers) == 1 && size(object.spec.initContainers) == 2 &&
            object.spec.containers[0].name == 'main' &&
            object.spec.initContainers[0].name == 'checkout' &&
            [object.spec.containers[0]].all(c,
              c.image == '${local.docker_cli_image}' &&
              (!has(c.securityContext.privileged) || !c.securityContext.privileged) &&
              c.securityContext.allowPrivilegeEscalation == false &&
              c.securityContext.capabilities.drop == ['ALL'] &&
              (!has(c.securityContext.capabilities.add) || size(c.securityContext.capabilities.add) == 0) &&
              (!has(c.ports) || c.ports.all(p, !has(p.hostPort) || p.hostPort == 0)) &&
              (!has(c.securityContext.procMount) || c.securityContext.procMount == 'Default') &&
              !has(c.securityContext.seccompProfile) && !has(c.securityContext.appArmorProfile) &&
              !has(c.volumeDevices) && !has(c.envFrom) &&
              c.env.all(e, !has(e.valueFrom) || (${trimspace(local.docker_metadata_env_source)}))
            ) &&
            [object.spec.initContainers[0]].all(c,
              c.image == '${local.docker_cli_image}' &&
              (!has(c.securityContext.privileged) || !c.securityContext.privileged) &&
              c.securityContext.allowPrivilegeEscalation == false &&
              c.securityContext.capabilities.drop == ['ALL'] &&
              (!has(c.securityContext.capabilities.add) || size(c.securityContext.capabilities.add) == 0) &&
              (!has(c.ports) || c.ports.all(p, !has(p.hostPort) || p.hostPort == 0)) &&
              (!has(c.securityContext.procMount) || c.securityContext.procMount == 'Default') &&
              !has(c.securityContext.seccompProfile) && !has(c.securityContext.appArmorProfile) &&
              !has(c.volumeDevices) && !has(c.envFrom) &&
              c.env.all(e, !has(e.valueFrom) || (${trimspace(local.docker_metadata_env_source)}))
            )
          CEL
          message    = "Docker jobs require the pinned unprivileged checkout and client containers."
        },
        {
          expression = <<-CEL
            object.spec.initContainers[1].name == 'dockerd' &&
            object.spec.initContainers[1].image == '${local.docker_daemon_image}' &&
            object.spec.initContainers[1].restartPolicy == 'Always' &&
            object.spec.initContainers[1].securityContext.privileged == true &&
            object.spec.initContainers[1].command == ['dockerd'] &&
            object.spec.initContainers[1].args == ['--host', 'unix:///run/docker/docker.sock', '--storage-driver=overlay2'] &&
            !has(object.spec.initContainers[1].envFrom) &&
            object.spec.initContainers[1].env.all(e,
              has(e.valueFrom) ? (${trimspace(local.docker_metadata_env_source)}) :
              ((e.name in variables.daemonMetadata && e.value == variables.daemonMetadata[e.name]) ||
                (e.name == 'NODE_OPTIONS' && e.value.matches('^--max-old-space-size=[0-9]+$')))
            ) &&
            !has(object.spec.initContainers[1].ports) && !has(object.spec.initContainers[1].volumeDevices) &&
            !has(object.spec.initContainers[1].lifecycle) &&
            !has(object.spec.initContainers[1].livenessProbe) && !has(object.spec.initContainers[1].readinessProbe) &&
            object.spec.initContainers[1].startupProbe.exec.command == ['docker', '--host', 'unix:///run/docker/docker.sock', 'info'] &&
            !has(object.spec.initContainers[1].startupProbe.httpGet) &&
            !has(object.spec.initContainers[1].startupProbe.tcpSocket) &&
            !has(object.spec.initContainers[1].startupProbe.grpc) &&
            size(object.spec.initContainers[1].volumeMounts) == 3 &&
            object.spec.initContainers[1].volumeMounts.all(m,
              [m.name, m.mountPath] in [['workspace', '/workspace'], ['socket', '/run/docker'], ['storage', '/var/lib/docker']] &&
              !has(m.subPath) && !has(m.subPathExpr)
            ) &&
            object.spec.containers.all(c,
              c.volumeMounts.all(m, !has(m.mountPropagation) || m.mountPropagation == 'None') &&
              (!has(c.resources.claims) || size(c.resources.claims) == 0)
            ) &&
            object.spec.initContainers.all(c,
              c.volumeMounts.all(m, !has(m.mountPropagation) || m.mountPropagation == 'None') &&
              (!has(c.resources.claims) || size(c.resources.claims) == 0)
            )
          CEL
          message    = "Only the pinned Docker daemon may be privileged, with a private Unix socket and no extra inputs."
        },
      ]
    }
  })
}

resource "kubectl_manifest" "docker_admission_binding" {
  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = local.docker_namespace }
    spec = {
      policyName        = kubectl_manifest.docker_admission.name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.docker_namespace } }
      }
    }
  })
}

resource "kubernetes_namespace" "docker" {
  metadata {
    name = local.docker_namespace
    labels = {
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/audit"   = "baseline"
    }
  }

  depends_on = [kubectl_manifest.docker_admission_binding]
}

resource "kubernetes_network_policy_v1" "docker" {
  metadata {
    name      = "isolate-docker-jobs"
    namespace = kubernetes_namespace.docker.metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "core-dns" }
        }
        pod_selector {
          match_labels = { "k8s-app" = "kube-dns" }
        }
      }
      ports {
        protocol = "UDP"
        port     = 53
      }
      ports {
        protocol = "TCP"
        port     = 53
      }
    }
    egress {
      to {
        ip_block {
          cidr = "0.0.0.0/0"
          except = [
            "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4",
          ]
        }
      }
      ports {
        protocol = "TCP"
        port     = 443
      }
    }
  }
}

resource "kubernetes_service_account" "docker_job" {
  metadata {
    name      = "docker-job"
    namespace = kubernetes_namespace.docker.metadata[0].name
  }
  automount_service_account_token = false
}

resource "kubernetes_service_account" "docker_coordinator" {
  metadata {
    name      = "cicd-docker-coordinator"
    namespace = module.namespace.namespace
  }
}

resource "kubernetes_role" "docker_coordinator" {
  metadata {
    name      = "cicd-docker-coordinator"
    namespace = kubernetes_namespace.docker.metadata[0].name
  }
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "get"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role_binding" "docker_coordinator" {
  metadata {
    name      = "cicd-docker-coordinator"
    namespace = kubernetes_namespace.docker.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.docker_coordinator.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.docker_coordinator.metadata[0].name
    namespace = module.namespace.namespace
  }
  depends_on = [kubernetes_network_policy_v1.docker, kubernetes_service_account.docker_job]
}
