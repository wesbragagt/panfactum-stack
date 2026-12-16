mock_provider "kubernetes" {
  mock_data "kubernetes_config_map" {
    defaults = { data = { s3 = "s3:\n  bucket: bucket\n", bucket = "bucket", region = "us-east-2" } }
  }
  mock_data "kubernetes_resources" {
    defaults = { objects = [] }
  }
}
mock_provider "kubectl" {}
mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/test" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/test" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-2", region = "us-east-2" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_ecr_repositories" {
    defaults = { names = [] }
  }
}
mock_provider "pf" {}
mock_provider "helm" {}
mock_provider "random" {
  mock_resource "random_id" {
    defaults = { hex = "0123456789abcdef", b64_url = "abcdefghijklmnop" }
  }
}
mock_provider "vault" {}
mock_provider "github" {}

variables {
  repository          = "owner/infra"
  webhook_domain      = "cicd-webhook.example.com"
  argo_url            = "https://argo.example"
  terraform_applier   = "aws:arn:aws:iam::123456789012:root"
  tf_state_bucket     = "tf-state"
  kube_api_server     = "https://kube.example"
  kube_config_context = "test"
  oidc_provider_arn   = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
  oidc_issuer_url     = "https://oidc.example"
  github_app = {
    app_id          = "1"
    installation_id = "2"
    private_key     = "key"
    webhook_secret  = "secret"
  }
}

run "github_sensor_plans_every_author_of_a_pull_request_to_main" {
  command = plan

  variables {
    repository = "owner/infra.v2"
  }

  assert {
    condition = jsonencode({ for filter in one(output.github_sensor_dependencies).filters.data : filter.path => filter.value }) == jsonencode({
      "headers.X-Github-Event.0"  = ["^pull_request$"]
      "body.repository.full_name" = ["^owner/infra\\.v2$"]
      "body.action"               = ["^opened$", "^synchronize$", "^reopened$"]
      "body.pull_request.base.ref" = ["^main$"]
      "headers.X-Github-Delivery.0" = ["^[0-9a-fA-F-]{36}$"]
    })
    error_message = "The github Sensor must accept pull requests to main of the escaped, anchored repository with a UUID delivery, from any author"
  }
}

run "terraform_templates_use_digest_pinned_images" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition = alltrue([for image in concat(
      [yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].container.image],
      flatten([for manifest in [kubectl_manifest.tf_apply["example"], kubectl_manifest.tf_plan["example"]] : [
        for template in yamldecode(manifest.yaml_body).spec.templates : concat(
          [for container in try([template.container], []) : container.image],
          [for container in try(template.initContainers, []) : container.image],
        )
      ]]),
    ) : can(regex("@sha256:[0-9a-f]{64}$", image))])
    error_message = "Images the module runs in cicd must be pinned by digest"
  }
}

run "dispatch_retry_gate_interpolates_no_parameter" {
  command = plan

  assert {
    condition     = try(yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].retryStrategy.expression, "") == "lastRetry.exitCode != '64'"
    error_message = "The dispatch retry gate must test the exit code only, never interpolated parameters"
  }
}

run "build_starts_only_from_its_push_sensor" {
  command = plan

  variables {
    build = {
      app   = { context = "apps/app", dockerfile = "apps/app/Dockerfile", platforms = ["linux/amd64", "linux/arm64"], paths = ["apps/app/**"] }
      other = { context = ".", dockerfile = "Dockerfile", platforms = ["linux/amd64"] }
    }
  }

  assert {
    condition     = length(module.trusted_build_sensor) == 1 && toset(keys(output.trusted_build_sensor_dependencies)) == toset(["app", "other"])
    error_message = "Each build key must get a dependency of the module-owned trusted-build Sensor"
  }

  assert {
    condition = alltrue([for key in ["app", "other"] : jsonencode({
      for filter in output.trusted_build_sensor_dependencies[key].filters.data : filter.path => filter.value
      }) == jsonencode({
      "headers.X-Github-Event.0"  = ["^push$"]
      "body.repository.full_name" = ["^owner/infra$"]
      "body.ref"                  = ["^refs/heads/main$"]
    })])
    error_message = "A build must start only for a push to main of the repository"
  }

  assert {
    condition     = strcontains(output.trusted_build_sensor_dependencies["app"].filters.script, jsonencode(["apps/app/**"])) && output.trusted_build_sensor_dependencies["other"].filters.script == null
    error_message = "The path script must carry the build paths, and no paths must add no script"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.trusted_build["app"].yaml_body).spec.serviceAccountName == kubernetes_service_account.build_coordinator[0].metadata[0].name
    error_message = "The build template must run as the build coordinator"
  }

  assert {
    condition = { for key in ["app", "other"] : key => jsondecode(one([
      for e in yamldecode(kubectl_manifest.trusted_build[key].yaml_body).spec.templates[0].container.env : e.value if e.name == "BUILD_CONFIG"
    ])).builder.statefulset } == { app = "buildkit-arm64", other = "buildkit-amd64" }
    error_message = "An image with an arm64 platform must build on buildkit-arm64, and an amd64-only image on buildkit-amd64"
  }

  assert {
    condition     = toset(kubernetes_role_v1.buildkit_client[0].rule[0].resource_names) == toset(["buildkit-arm64", "buildkit-amd64"]) && toset(kubernetes_role_v1.buildkit_client[0].rule[2].resource_names) == toset(["buildkit-arm64-0", "buildkit-amd64-0"])
    error_message = "The BuildKit client may reach only the builders the images use"
  }

  assert {
    condition = alltrue([for e in yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].container.env :
    !strcontains(jsonencode(e), kubernetes_service_account.build_coordinator[0].metadata[0].name)])
    error_message = "The pull request dispatcher must not reference the build coordinator"
  }
}

run "build_identity_admission_without_deploys" {
  command = plan

  variables {
    build = { app = { context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm64"] } }
  }

  assert {
    condition = jsondecode(one([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ])) == [{ serviceAccount = kubernetes_service_account.build_coordinator[0].metadata[0].name, templatePrefix = "trusted-build-" }]
    error_message = "The build coordinator must be restricted to trusted-build-<key> WorkflowTemplates even without deploys"
  }

  assert {
    condition     = length(kubectl_manifest.identity_input_admission) == 1
    error_message = "The identity input policy must guard the build templates without deploys"
  }
}

run "rejects_build_path_outside_repository" {
  command = plan

  variables {
    build = { app = { context = "apps/../..", dockerfile = "Dockerfile", platforms = ["linux/arm64"] } }
  }

  expect_failures = [var.build]
}

run "rejects_build_unknown_platform" {
  command = plan

  variables {
    build = { app = { context = ".", dockerfile = "Dockerfile", platforms = ["linux/s390x"] } }
  }

  expect_failures = [var.build]
}

run "tf_runner_absent_without_deploys" {
  command = plan

  assert {
    condition     = length(kubernetes_service_account.tf_runner) + length(kubernetes_service_account.tf_planner) + length(module.tf_runner_workflow_identity) + length(module.tf_planner_aws_identity) + length(kubectl_manifest.workflow_identity_admission) + length(kubectl_manifest.identity_input_admission) + length(module.deploy_sensor) == 0
    error_message = "The tf-runner and tf-planner identities and the deploy Sensor must not exist without deploys"
  }
}

run "tf_runner_with_deploys" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = vault_kubernetes_auth_backend_role.tf_runner[0].token_policies == toset(["superuser"]) && kubernetes_cluster_role_binding.tf_runner[0].role_ref[0].name == "cluster-admin"
    error_message = "The runner must bind cluster-admin and carry only the Vault superuser policy"
  }
}

run "tf_planner_is_read_only" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = aws_iam_role_policy_attachment.tf_planner_read_only[0].policy_arn == "arn:aws:iam::aws:policy/ReadOnlyAccess"
    error_message = "The planner role must attach AWS ReadOnlyAccess"
  }

  assert {
    condition     = kubernetes_cluster_role_binding.tf_planner[0].role_ref[0].name == "view"
    error_message = "The planner must bind only the built-in view role, which excludes Secrets and nodes/proxy"
  }

  assert {
    condition     = !contains([for b in values(kubernetes_role_binding.checks) : b.subject[0].name], kubernetes_service_account.tf_planner[0].metadata[0].name)
    error_message = "The planner must not get the executor's workflowtaskresults write"
  }

  assert {
    condition = alltrue([for a in ["ec2:DescribeInstanceAttribute", "ec2:DescribeLaunchTemplateVersions", "ec2:GetLaunchTemplateData", "ec2:DescribeSpotFleetRequests", "sqs:ReceiveMessage"] :
    contains(flatten([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : s.actions if s.effect == "Deny"]), a)])
    error_message = "The planner must be denied EC2 user data, spot fleet requests and sqs:ReceiveMessage"
  }

  assert {
    condition     = !can(regex("\"(create|delete|sudo)\"", vault_policy.tf_planner[0].policy)) && length(regexall("update", vault_policy.tf_planner[0].policy)) == 1
    error_message = "The planner Vault policy may only update auth/token/create"
  }

  assert {
    condition     = vault_kubernetes_auth_backend_role.tf_planner[0].token_policies == toset([vault_policy.tf_planner[0].name])
    error_message = "The planner Vault role must carry only its own read-only policy"
  }
}

run "tf_planner_reads_only_repository_state_and_provider_cache" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition = [for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : sort(s.not_resources) if contains(s.actions, "s3:GetObject")] == [sort([
      "arn:aws:s3:::tf-state/infra/*", "arn:aws:s3:::tf-state/cicd-provider-cache/*",
    ])]
    error_message = "One deny must block S3 object reads outside the repository's state prefix and the provider cache"
  }

  assert {
    condition     = !contains(flatten([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : s.actions]), "s3:ListBucket")
    error_message = "Listing stays allowed so Terragrunt can check the state bucket"
  }
}

run "tf_plan_template_runs_pr_code_only_as_planner" {
  command = plan

  variables {
    deploys = { other = { dir = "environments/prod/us-east-2/other" } }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.serviceAccountName == kubernetes_service_account.tf_planner[0].metadata[0].name
    error_message = "tf-plan-<key> must run as tf-planner"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.executor.serviceAccountName == kubernetes_service_account.executor.metadata[0].name
    error_message = "The executor must report step results as cicd-executor, because tf-planner cannot write workflowtaskresults"
  }

  assert {
    condition = { for e in one([for t in yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.templates : t.container if t.name == "plan"]).env : e.name => e.value if contains(["VAULT_ROLE", "RUNNER_IDENTITY"], e.name) } == {
      VAULT_ROLE      = vault_kubernetes_auth_backend_role.tf_planner[0].role_name
      RUNNER_IDENTITY = kubernetes_service_account.tf_planner[0].metadata[0].name
    }
    error_message = "The plan container must log in to Vault and AWS as tf-planner, not tf-runner"
  }

  assert {
    condition     = !contains([for m in one([for t in yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.templates : t.container if t.name == "plan"]).volumeMounts : m.name], "github")
    error_message = "The container that runs pull request code must not mount the GitHub token volume"
  }

  assert {
    condition     = one([for c in one([for t in yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.templates : t.initContainers if t.name == "plan"]) : c.args if c.name == "clone"]) == ["clone-pr"]
    error_message = "The clone must skip only the main-branch guard, which pull request heads cannot pass"
  }

  assert {
    condition = alltrue([for t in yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.templates :
    t.serviceAccountName == kubernetes_service_account.report.metadata[0].name if can(t.container.command) && try(t.container.command[1], "") == "/scripts/report.mjs"])
    error_message = "Only cicd-report pods, never tf-planner pods, may hold the GitHub App key that reports the check run"
  }
}

run "dispatcher_cannot_change_workflows" {
  command = plan

  assert {
    condition     = kubernetes_role.dispatch.rule[0].verbs == toset(["create", "get"])
    error_message = "The dispatcher may only create and read Workflows, never patch or stop them"
  }
}

run "rejects_long_deploy_key" {
  command = plan

  variables {
    deploys = { a-deploy-key-that-has-35-characters = { dir = "environments/prod/other" } }
  }

  expect_failures = [var.deploys]
}

run "rejects_deploy_dir_with_wildcard" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/*" } }
  }

  expect_failures = [var.deploys]
}

run "rejects_deploy_timeout_under_10m" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example", timeout = "9m" } }
  }

  expect_failures = [var.deploys]
}

run "workflow_identity_admission_pairs" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition = jsondecode(one([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ])) == [{ serviceAccount = "tf-runner", templatePrefix = "tf-apply-" }, { serviceAccount = "tf-planner", templatePrefix = "tf-plan-" }]
    error_message = "The policy must restrict tf-runner to tf-apply-<key> and tf-planner to tf-plan-<key> WorkflowTemplates"
  }
}

run "identity_input_admission_rules" {
  command = plan

  variables {
    deploys = { example = { dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition = toset(flatten([
      for r in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.matchConstraints.resourceRules : r.resourceNames if contains(r.resources, "configmaps")
      ])) == toset([
      for v in yamldecode(kubectl_manifest.tf_apply["example"].yaml_body).spec.volumes : v.configMap.name if can(v.configMap)
    ])
    error_message = "The policy must guard exactly the ConfigMaps mounted into tf-apply pods"
  }

  assert {
    condition = length(setintersection(
      toset(flatten([
        for r in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.matchConstraints.resourceRules :
        [for res in r.resources : "${res}:${join(",", sort(r.operations))}"]
      ])),
      ["workflowtemplates:CREATE,DELETE,UPDATE", "sensors:CREATE,DELETE,UPDATE", "secrets:CREATE,UPDATE"],
    )) == 3
    error_message = "The policy must match writes of WorkflowTemplates, Sensors and Secrets"
  }

  assert {
    condition = jsondecode(one([
      for v in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
      ])) == jsondecode(one([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ]))
    error_message = "Both identity policies must protect the same identity pairs"
  }

  assert {
    condition = jsondecode(one([
      for v in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.variables : v.expression if v.name == "applier"
    ])) == var.terraform_applier
    error_message = "The policy must exempt only the Terraform applier"
  }
}

run "sensor_roles_cannot_write_workflow_templates" {
  command = plan

  assert {
    condition = alltrue([
      for r in local.sensor_rbac_rules : length(setintersection(r.resources, ["workflowtemplates", "clusterworkflowtemplates"])) == 0 || length(setsubtract(r.verbs, ["get", "list", "watch"])) == 0
    ])
    error_message = "Sensors may only read WorkflowTemplates"
  }

  assert {
    condition     = alltrue([for r in local.sensor_rbac_rules : !contains(r.verbs, "*") && !contains(r.resources, "*")])
    error_message = "Sensor roles must not use wildcards"
  }
}

run "deploy_sensor_prefilters_pushes_to_main_by_the_files_a_deploy_reads" {
  command = plan

  variables {
    deploys = { vault = { dir = "environments/prod/us-east-2/kube_vault", paths = ["apps/vault/**"] } }
  }

  assert {
    condition = jsonencode({ for filter in output.deploy_sensor_dependencies["vault"].filters.data : filter.path => filter.value }) == jsonencode({
      "headers.X-Github-Event.0"  = ["^push$"]
      "body.repository.full_name" = ["^owner/infra$"]
      "body.ref"                  = ["^refs/heads/main$"]
    })
    error_message = "A deploy must start only for a push to main of the repository"
  }

  assert {
    condition = alltrue([for glob in ["environments/prod/us-east-2/kube_vault/**", "*.yaml", "environments/*.yaml", "environments/prod/*.yaml", "environments/prod/us-east-2/*.yaml", "apps/vault/**"] :
    strcontains(output.deploy_sensor_dependencies["vault"].filters.script, "\"${glob}\"")])
    error_message = "The path script must match the deploy directory, the settings YAML of every parent directory and the deploy's paths"
  }
}

run "tf_apply_selects_then_applies_without_approval" {
  command = plan

  variables {
    deploys = {
      ecr   = { dir = "environments/prod/us-east-2/aws_ecr_repos" }
      vault = { dir = "environments/prod/us-east-2/Kube_Vault", timeout = "1h30m" }
    }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_apply["vault"].yaml_body).spec.synchronization.mutex.name == "tf-apply-environments-prod-us-east-2-kube-vault"
    error_message = "The mutex name must derive from dir as a lowercase dash-separated name"
  }

  assert {
    condition = (
      yamldecode(kubectl_manifest.tf_apply["vault"].yaml_body).spec.activeDeadlineSeconds == 5400 &&
      one([for e in one([for t in yamldecode(kubectl_manifest.tf_apply["vault"].yaml_body).spec.templates : t.container if t.name == "apply"]).env : e.value if e.name == "APPLY_TIMEOUT"]) == "5100s"
    )
    error_message = "The timeout must set activeDeadlineSeconds, and the apply must get 5 minutes less"
  }

  assert {
    condition = alltrue([for key in keys(kubectl_manifest.tf_apply) : [
      for step in yamldecode(kubectl_manifest.tf_apply[key].yaml_body).spec.templates[0].steps : [for s in step : "${s.template}:${try(s.when, "")}"]
      ] == [["select:"], ["clone:{{steps.select.outputs.parameters.affected}} == true"], ["apply:{{steps.select.outputs.parameters.affected}} == true"]]])
    error_message = "Each run must select, then clone and apply only when the push affects the deploy, with no approval step"
  }

  assert {
    condition = alltrue([for t in yamldecode(kubectl_manifest.tf_apply["ecr"].yaml_body).spec.templates : !can(t.suspend)])
    error_message = "No template may suspend for approval"
  }

  assert {
    condition = one([for t in yamldecode(kubectl_manifest.tf_apply["ecr"].yaml_body).spec.templates : t.automountServiceAccountToken if t.name == "select"]) == false
    error_message = "The select step must not mount the tf-runner token"
  }
}

run "rejects_non_kebab_deploy_key" {
  command = plan

  variables {
    deploys = { Bad_Key = { dir = "environments/prod/us-east-2/example" } }
  }

  expect_failures = [var.deploys]
}
