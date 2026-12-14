resource "kubernetes_service_account" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name      = "tf-runner"
    namespace = module.namespace.namespace
  }
}

data "aws_iam_policy_document" "tf_runner_admin" {
  count = length(var.deploys) > 0 ? 1 : 0

  # NOTE: operator decision, one shared admin runner for every tf-apply workflow. This is equivalent to AdministratorAccess.
  statement {
    actions   = ["*"]
    resources = ["*"]
  }
}

module "tf_runner_workflow_identity" {
  count  = length(var.deploys) > 0 ? 1 : 0
  source = "../kube_sa_auth_workflow"

  service_account           = kubernetes_service_account.tf_runner[0].metadata[0].name
  service_account_namespace = kubernetes_service_account.tf_runner[0].metadata[0].namespace
  oidc_provider             = var.oidc_provider
  extra_aws_permissions     = data.aws_iam_policy_document.tf_runner_admin[0].json
}

resource "kubernetes_cluster_role_binding" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name = "${var.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.tf_runner[0].metadata[0].name
    namespace = kubernetes_service_account.tf_runner[0].metadata[0].namespace
  }
}

# NOTE: kube_sa_auth_vault always creates its own policy, so the role is declared directly to attach the existing superuser policy.
resource "vault_kubernetes_auth_backend_role" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  role_name                        = "${var.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
  bound_service_account_names      = [kubernetes_service_account.tf_runner[0].metadata[0].name]
  bound_service_account_namespaces = [kubernetes_service_account.tf_runner[0].metadata[0].namespace]
  token_policies                   = ["superuser"]
  token_ttl                        = 60 * 60
  token_max_ttl                    = 60 * 60
  token_bound_cidrs                = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
}

# NOTE: Workflow spec fields accept {{...}} parameters and nested inline templates, so a Workflow scan alone can miss
# tf-runner. The pod rule is the backstop: only the Argo controller may create a tf-runner pod, for a tf-apply-* Workflow.
resource "kubectl_manifest" "workflow_identity_admission" {
  count = length(var.deploys) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "${var.namespace}-workflow-identities" }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        resourceRules = [
          { apiGroups = ["argoproj.io"], apiVersions = ["v1alpha1"], operations = ["CREATE", "UPDATE"], resources = ["workflows"] },
          { apiGroups = [""], apiVersions = ["v1"], operations = ["CREATE"], resources = ["pods"] },
          { apiGroups = [""], apiVersions = ["v1"], operations = ["UPDATE"], resources = ["pods/ephemeralcontainers"] },
        ]
      }
      variables = [
        {
          name       = "pairs"
          expression = jsonencode([{ serviceAccount = kubernetes_service_account.tf_runner[0].metadata[0].name, templatePrefix = "tf-apply-" }])
        },
        {
          name       = "controller"
          expression = "'system:serviceaccount:${var.argo_controller_service_account.namespace}:${var.argo_controller_service_account.name}'"
        },
        {
          name       = "workflowScopes"
          expression = "request.resource.resource != 'workflows' ? [] : [object.spec, object.spec.?templateDefaults.orValue({})] + object.spec.?templates.orValue([])"
        },
      ]
      validations = [
        {
          expression        = <<-CEL
            request.resource.resource != 'workflows' ||
            (request.operation == 'UPDATE' && (object.spec == oldObject.spec || request.userInfo.username == variables.controller)) ||
            variables.pairs.all(p,
              !(
                object.spec.?workflowTemplateRef.?name.orValue('').startsWith(p.templatePrefix) ||
                object.metadata.?name.orValue('').startsWith(p.templatePrefix) ||
                object.metadata.?generateName.orValue('').startsWith(p.templatePrefix) ||
                variables.workflowScopes.exists(s, [
                  s.?serviceAccountName.orValue(''), s.?executor.?serviceAccountName.orValue(''), s.?podSpecPatch.orValue('')
                ].exists(v, v.contains(p.serviceAccount)))
              ) || (
                object.spec.?workflowTemplateRef.?name.orValue('').startsWith(p.templatePrefix) &&
                !object.spec.?workflowTemplateRef.?clusterScope.orValue(false) &&
                object.spec.all(k, k in ['workflowTemplateRef', 'arguments', 'shutdown', 'suspend'])
              )
            )
          CEL
          messageExpression = "'workflow identity rule: ' + variables.pairs.map(p, 'service account ' + p.serviceAccount + ' and Workflow names starting ' + p.templatePrefix + ' are only for a Workflow that references WorkflowTemplate ' + p.templatePrefix + '<key> with arguments and no other spec fields').join('; ')"
          message           = "workflow identity rule: an identity service account is only for a Workflow that references its WorkflowTemplate with arguments and no other spec fields"
        },
        {
          expression        = <<-CEL
            request.resource.resource != 'pods' ||
            variables.pairs.all(p,
              !(object.spec.?serviceAccountName.orValue('') == p.serviceAccount || object.spec.?serviceAccount.orValue('') == p.serviceAccount) || (
                request.?subResource.orValue('') == '' &&
                request.userInfo.username == variables.controller &&
                object.metadata.?ownerReferences.orValue([]).exists(o,
                  o.apiVersion == 'argoproj.io/v1alpha1' && o.kind == 'Workflow' && o.?controller.orValue(false) && o.name.startsWith(p.templatePrefix)
                )
              )
            )
          CEL
          messageExpression = "'workflow identity rule: ' + variables.pairs.map(p, 'pods running as ' + p.serviceAccount + ' are created only by the Argo controller for a ' + p.templatePrefix + '* Workflow').join('; ')"
          message           = "workflow identity rule: identity pods are created only by the Argo controller for their WorkflowTemplate"
        },
      ]
    }
  })
}

resource "kubectl_manifest" "workflow_identity_admission_binding" {
  count = length(var.deploys) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "${var.namespace}-workflow-identities" }
    spec = {
      policyName        = kubectl_manifest.workflow_identity_admission[0].name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = module.namespace.namespace } }
      }
    }
  })
}
