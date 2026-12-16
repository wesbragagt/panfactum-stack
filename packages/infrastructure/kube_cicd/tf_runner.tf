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
  oidc_provider             = local.oidc_provider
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

locals {
  workflow_identity_pairs = concat(
    [for sa in kubernetes_service_account.tf_runner : { serviceAccount = sa.metadata[0].name, templatePrefix = "tf-apply-" }],
    [for sa in kubernetes_service_account.tf_planner : { serviceAccount = sa.metadata[0].name, templatePrefix = "tf-plan-" }],
    [for sa in kubernetes_service_account.build_coordinator : { serviceAccount = sa.metadata[0].name, templatePrefix = "trusted-build-" }],
    [for sa in kubernetes_service_account.slack_approver : { serviceAccount = sa.metadata[0].name, templatePrefix = "slack-approver" }],
    [for build in module.build : { serviceAccount = build.service_account_name, templatePrefix = build.name }],
    [for rollout in module.rollout : { serviceAccount = rollout.service_account_name, templatePrefix = rollout.name }],
    # NOTE: build-deploy runs the build and rollout templates through templateRef, so their pods also belong to
    # build-deploy Workflows. A ServiceAccount with several pairs may run under a Workflow of any of them.
    flatten([for key, build_deploy in module.build_deploy : [
      for sa in [build_deploy.service_account_name, module.build[key].service_account_name, module.rollout[key].service_account_name] :
      { serviceAccount = sa, templatePrefix = build_deploy.name }
    ]]),
  )
}

# NOTE: Workflow spec fields accept {{...}} parameters and nested inline templates, so a Workflow scan alone can miss
# an identity. The pod rule is the backstop: only the Argo controller may create an identity pod, for a Workflow of its prefix.
resource "kubectl_manifest" "workflow_identity_admission" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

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
          expression = jsonencode(local.workflow_identity_pairs)
        },
        {
          name       = "controller"
          expression = "'system:serviceaccount:${var.argo_controller_service_account.namespace}:${var.argo_controller_service_account.name}'"
        },
        {
          name = "checkIdentities"
          expression = jsonencode(concat(
            [for sa in [kubernetes_service_account.dispatch, kubernetes_service_account.job, kubernetes_service_account.report, kubernetes_service_account.executor, kubernetes_service_account.docker_coordinator, kubernetes_service_account.docker_job] :
            "system:serviceaccount:${sa.metadata[0].namespace}:${sa.metadata[0].name}"],
            ["system:serviceaccount:${module.namespace.namespace}:${module.sensor.service_account_name}"],
          ))
        },
        {
          name = "deploySensors"
          # NOTE: a CEL map literal needs one value type, so each allowed template is its own string-valued entry.
          expression = jsonencode(concat(
            [for key, sensor in module.push_sensor : { creator = "system:serviceaccount:${module.namespace.namespace}:${sensor.service_account_name}", template = local.push_workflow_templates[key] }],
            flatten([for sensor in module.trusted_build_sensor : [for t in kubectl_manifest.trusted_build : { creator = "system:serviceaccount:${module.namespace.namespace}:${sensor.service_account_name}", template = t.name }]]),
            flatten([for sensor in module.slack_sensor : [for t in kubectl_manifest.slack_approver : { creator = "system:serviceaccount:${module.namespace.namespace}:${sensor.service_account_name}", template = t.name }]]),
          ))
        },
        {
          name       = "dispatcher"
          expression = "'system:serviceaccount:${kubernetes_service_account.dispatch.metadata[0].namespace}:${kubernetes_service_account.dispatch.metadata[0].name}'"
        },
        {
          # NOTE: exact names, so the dispatcher's exemption from checkIdentities covers no tf-apply-* or trusted-build-* template.
          name       = "dispatchTemplates"
          expression = jsonencode([for t in kubectl_manifest.tf_plan : yamldecode(t.yaml_body).metadata.name])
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
                object.spec.all(k, k in ['workflowTemplateRef', 'arguments', 'shutdown', 'suspend']) &&
                (!(request.userInfo.username in variables.checkIdentities) || (
                  request.operation == 'CREATE' && request.userInfo.username == variables.dispatcher &&
                  object.spec.?workflowTemplateRef.?name.orValue('') in variables.dispatchTemplates
                ))
              )
            )
          CEL
          messageExpression = "'workflow identity rule: ' + variables.pairs.map(p, 'service account ' + p.serviceAccount + ' and Workflow names starting ' + p.templatePrefix + ' are only for a Workflow that references WorkflowTemplate ' + p.templatePrefix + '<key> with arguments and no other spec fields').join('; ') + '; check identities cannot create or change these Workflows, except that ' + variables.dispatcher + ' may create Workflows that reference ' + (variables.dispatchTemplates.size() > 0 ? variables.dispatchTemplates.join(', ') : 'no template')"
          message           = "workflow identity rule: an identity service account is only for a Workflow that references its WorkflowTemplate with arguments and no other spec fields, and check identities cannot create or change it"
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
        {
          expression        = <<-CEL
            request.resource.resource != 'workflows' ||
            !variables.deploySensors.exists(s, s.creator == request.userInfo.username) || (
              !object.spec.?workflowTemplateRef.?clusterScope.orValue(false) &&
              variables.deploySensors.exists(s, s.creator == request.userInfo.username && s.template == object.spec.?workflowTemplateRef.?name.orValue(''))
            )
          CEL
          messageExpression = "'deploy sensor rule: ' + variables.deploySensors.map(s, s.creator + ' may start WorkflowTemplate ' + s.template).join('; ') + '; no other'"
          message           = "deploy sensor rule: a deploy Sensor may only start its own WorkflowTemplates"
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

# NOTE: tf-runner pods run code from their WorkflowTemplate and mounted ConfigMaps, and Sensors submit Workflows as
# their own ServiceAccount, so a writer of any of these could run code as tf-runner.
resource "kubectl_manifest" "identity_input_admission" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "${var.namespace}-identity-inputs" }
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
              [for build in module.build : build.scripts_config_map_name],
              [for rollout in module.rollout : rollout.scripts_config_map_name],
            )
          },
          { apiGroups = [""], apiVersions = ["v1"], operations = ["CREATE", "UPDATE"], resources = ["secrets"] },
        ]
      }
      variables = [
        { name = "pairs", expression = jsonencode(local.workflow_identity_pairs) },
        { name = "applier", expression = jsonencode(var.terraform_applier) },
        { name = "eventsController", expression = jsonencode("system:serviceaccount:${var.argo_events_controller_service_account.namespace}:${var.argo_events_controller_service_account.name}") },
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

  lifecycle {
    precondition {
      condition     = var.terraform_applier != null
      error_message = "terraform_applier is required with deploys, trusted_build.builder or projects, otherwise no one could update the identity WorkflowTemplates."
    }
  }
}

resource "kubectl_manifest" "identity_input_admission_binding" {
  count = length(local.workflow_identity_pairs) > 0 ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "${var.namespace}-identity-inputs" }
    spec = {
      policyName        = kubectl_manifest.identity_input_admission[0].name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = module.namespace.namespace } }
      }
    }
  })
}
