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
  oidc_provider             = { arn = var.oidc_provider_arn, issuer_url = var.oidc_issuer_url }
  extra_aws_permissions     = data.aws_iam_policy_document.tf_runner_admin[0].json
}

resource "kubernetes_cluster_role_binding" "tf_runner" {
  count = length(var.deploys) > 0 ? 1 : 0

  metadata {
    name = "${module.namespace.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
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

  role_name                        = "${module.namespace.namespace}-${kubernetes_service_account.tf_runner[0].metadata[0].name}"
  bound_service_account_names      = [kubernetes_service_account.tf_runner[0].metadata[0].name]
  bound_service_account_namespaces = [kubernetes_service_account.tf_runner[0].metadata[0].namespace]
  token_policies                   = ["superuser"]
  token_ttl                        = 60 * 60
  token_max_ttl                    = 60 * 60
  token_bound_cidrs                = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
}

locals {
  workflow_identity_pairs = concat(
    [for sa in kubernetes_service_account.tf_runner : { serviceAccount = sa.metadata[0].name, templatePrefix = "tf-apply-" }],
    [for sa in kubernetes_service_account.tf_planner : { serviceAccount = sa.metadata[0].name, templatePrefix = "tf-plan-" }],
    [for sa in kubernetes_service_account.build_coordinator : { serviceAccount = sa.metadata[0].name, templatePrefix = "trusted-build-" }],
  )
}

# NOTE: Workflow spec fields accept {{...}} parameters and nested inline templates, so a Workflow scan alone can miss
# an identity. The pod rule is the backstop: only the Argo controller may create an identity pod, for a Workflow of its prefix.
resource "kubectl_manifest" "workflow_identity_admission" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "${module.namespace.namespace}-workflow-identities" }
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
          expression = jsonencode(local.workflow_identity_pairs)
        },
        {
          name       = "controller"
          expression = "'system:serviceaccount:argo:argo-controller'"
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
            [object.spec.?serviceAccountName.orValue(''), object.spec.?serviceAccount.orValue('')].all(a,
              !variables.pairs.exists(p, p.serviceAccount == a) || (
                request.?subResource.orValue('') == '' &&
                request.userInfo.username == variables.controller &&
                object.metadata.?ownerReferences.orValue([]).exists(o,
                  o.apiVersion == 'argoproj.io/v1alpha1' && o.kind == 'Workflow' && o.?controller.orValue(false) &&
                  variables.pairs.exists(p, p.serviceAccount == a && o.name.startsWith(p.templatePrefix))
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
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "${module.namespace.namespace}-workflow-identities" }
    spec = {
      policyName        = kubectl_manifest.workflow_identity_admission[0].name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = module.namespace.namespace } }
      }
    }
  })
}

# NOTE: tf-runner pods run code from their WorkflowTemplate and mounted ConfigMaps, and Sensors submit Workflows as
# their own ServiceAccount, so a writer of any of these could run code as tf-runner.
resource "kubectl_manifest" "identity_input_admission" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "${module.namespace.namespace}-identity-inputs" }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        resourceRules = [
          { apiGroups = ["argoproj.io"], apiVersions = ["v1alpha1"], operations = ["CREATE", "UPDATE", "DELETE"], resources = ["workflowtemplates", "sensors"] },
          {
            apiGroups   = [""]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE", "DELETE"]
            resources   = ["configmaps"]
            resourceNames = concat(
              kubernetes_config_map.tf_apply_scripts[*].metadata[0].name,
              [kubernetes_config_map.scripts.metadata[0].name],
            )
          },
          { apiGroups = [""], apiVersions = ["v1"], operations = ["CREATE", "UPDATE"], resources = ["secrets"] },
        ]
      }
      variables = [
        { name = "pairs", expression = jsonencode(local.workflow_identity_pairs) },
        { name = "applier", expression = jsonencode(var.terraform_applier) },
        { name = "eventsController", expression = jsonencode("system:serviceaccount:argo:argo-events-controller-manager") },
      ]
      validations = [
        {
          expression = <<-CEL
            request.resource.resource != 'workflowtemplates' || request.userInfo.username == variables.applier ||
            [object, oldObject].all(o, o == null || variables.pairs.all(p, !(
              o.metadata.?name.orValue('').startsWith(p.templatePrefix) ||
              o.metadata.?generateName.orValue('').startsWith(p.templatePrefix) ||
              ([o.?spec.orValue({}), o.?spec.?templateDefaults.orValue({})] + o.?spec.?templates.orValue([])).exists(s, [
                s.?serviceAccountName.orValue(''), s.?executor.?serviceAccountName.orValue(''), s.?podSpecPatch.orValue('')
              ].exists(v, v.contains(p.serviceAccount)))
            )))
          CEL
          message    = "identity template rule: only the Terraform applier may create, change or delete WorkflowTemplates named ${join(" or ", distinct([for p in local.workflow_identity_pairs : "${p.templatePrefix}*"]))} or naming ${join(" or ", distinct([for p in local.workflow_identity_pairs : p.serviceAccount]))}"
        },
        {
          expression = "request.resource.resource != 'sensors' || request.userInfo.username in [variables.applier, variables.eventsController]"
          message    = "identity sensor rule: only the Terraform applier and the Argo Events controller may create, change or delete Sensors"
        },
        {
          expression = "request.resource.resource != 'configmaps' || request.userInfo.username == variables.applier"
          message    = "identity script rule: only the Terraform applier may create, change or delete the script ConfigMaps mounted into ${join(" or ", distinct([for p in local.workflow_identity_pairs : p.serviceAccount]))} pods"
        },
        {
          expression = <<-CEL
            request.resource.resource != 'secrets' || object.?type.orValue('') != 'kubernetes.io/service-account-token' ||
            !variables.pairs.exists(p, object.metadata.?annotations[?'kubernetes.io/service-account.name'].orValue('') == p.serviceAccount)
          CEL
          message    = "identity token rule: no one may create a token Secret for ${join(" or ", distinct([for p in local.workflow_identity_pairs : p.serviceAccount]))}"
        },
      ]
    }
  })
}

resource "kubectl_manifest" "identity_input_admission_binding" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "${module.namespace.namespace}-identity-inputs" }
    spec = {
      policyName        = kubectl_manifest.identity_input_admission[0].name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = module.namespace.namespace } }
      }
    }
  })
}
