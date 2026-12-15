mock_provider "kubernetes" {
  mock_data "kubernetes_config_map" {
    defaults = { data = { s3 = "s3:\n  bucket: bucket\n", bucket = "bucket", region = "us-east-2" } }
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
}
mock_provider "pf" {}
mock_provider "helm" {}
mock_provider "random" {
  mock_resource "random_id" {
    defaults = { hex = "0123456789abcdef", b64_url = "abcdefghijklmnop" }
  }
}
mock_provider "vault" {}

variables {
  kube_api_server     = "https://kube.example"
  kube_config_context = "test"
  terraform_applier   = "aws:arn:aws:iam::123456789012:root"
  oidc_provider = {
    arn        = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
    issuer_url = "https://oidc.example"
  }
  github_app = {
    app_id          = "1"
    installation_id = "2"
    private_key     = "key"
    webhook_secret  = "secret"
  }
  checks = {
    repositories = ["owner/infra"]
    argo_url     = "https://argo.example"
  }
  repo_url  = "git::https://github.com/owner/infra.git"
  code_repo = "github.com/owner/manual"
  projects = {
    manual = {
      build = { image_repo = "manual" }
    }
    build-only = {
      code_repo_override = "github.com/owner/build-only"
      build              = { image_repo = "build-only" }
      on_event           = { enabled = true, paths = ["src/**"] }
    }
    deployed = {
      code_repo_override = "github.com/owner/deployed"
      build              = { image_repo = "deployed" }
      on_event           = { enabled = true }
      rollout = {
        target_namespace = "deployed"
        deployments      = [{ name = "web", container = "web" }]
      }
    }
  }
}

run "push_sensor_only_with_on_event_enabled" {
  command = plan

  variables {
    projects = {
      manual   = { build = { image_repo = "manual" } }
      disabled = { build = { image_repo = "disabled" }, on_event = { enabled = false } }
      enabled  = { build = { image_repo = "enabled" }, on_event = { enabled = true } }
    }
  }

  assert {
    condition     = keys(module.push_sensor) == ["enabled"]
    error_message = "Only projects with on_event.enabled get a push Sensor"
  }
}

run "push_sensor_filters_use_on_event" {
  command = plan

  assert {
    condition     = alltrue([for dependency in values(output.push_sensor_dependencies) : one([for filter in dependency.filters.data : filter.value if filter.path == "body.ref"]) == ["^refs/heads/main$"]])
    error_message = "Every push Sensor must accept only pushes to main"
  }

  assert {
    condition     = strcontains(output.push_sensor_dependencies["build-only"].filters.script, jsonencode(["src/**"]))
    error_message = "The path script must carry on_event.paths"
  }

  assert {
    condition     = output.push_sensor_dependencies["deployed"].filters.script == null
    error_message = "Empty on_event.paths must add no path script"
  }
}

run "github_sensor_repository_filter_escaped" {
  command = plan

  variables {
    checks = {
      repositories = ["owner/infra.v2"]
      argo_url     = "https://argo.example"
    }
  }

  assert {
    condition     = alltrue([for dependency in output.github_sensor_dependencies : jsonencode(one([for filter in dependency.filters.data : filter.value if filter.path == "body.repository.full_name"])) == jsonencode(["^owner/infra\\.v2$"])])
    error_message = "The github Sensor must accept only the escaped, anchored repository name"
  }
}

run "terraform_templates_use_digest_pinned_images" {
  command = plan

  variables {
    deploys = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition = alltrue([for image in concat(
      [yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].container.image],
      flatten([for template in yamldecode(kubectl_manifest.tf_apply["example"].yaml_body).spec.templates : concat(
        [for container in try([template.container], []) : container.image],
        [for container in try(template.initContainers, []) : container.image],
      )]),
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

  assert {
    condition     = alltrue([for dependency in output.github_sensor_dependencies : contains([for filter in dependency.filters.data : jsonencode([filter.path, filter.value])], jsonencode(["headers.X-Github-Delivery.0", ["^[0-9a-fA-F-]{36}$"]]))])
    error_message = "Every github Sensor dependency must accept only a UUID delivery ID"
  }
}

run "github_sensor_encodes_branch_refs" {
  command = plan

  assert {
    condition = alltrue(flatten([for trigger in output.github_sensor_triggers : [
      for parameter in trigger.template.argoWorkflow.parameters :
      !contains(["body.ref", "body.pull_request.head.ref", "body.pull_request.base.ref"], try(parameter.src.dataKey, ""))
    ]]))
    error_message = "A webhook ref must not reach cicd-dispatch arguments as plain text, because Argo evaluates template tags there"
  }

  assert {
    condition = alltrue(flatten([for trigger in output.github_sensor_triggers : [
      for parameter in trigger.template.argoWorkflow.parameters :
      endswith(parameter.src.dataTemplate, "| b64enc }}") if can(parameter.src.dataTemplate)
    ]])) && length(flatten([for trigger in output.github_sensor_triggers : [for parameter in trigger.template.argoWorkflow.parameters : 1 if can(parameter.src.dataTemplate)]])) == 3
    error_message = "The push ref and the pull request head and base refs must be base64 encoded in the Sensor"
  }
}

run "trusted_build_starts_only_from_its_push_sensor" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app   = { repository = "owner/app.v2", context = "apps/app", dockerfile = "apps/app/Dockerfile", platforms = ["linux/arm64"], paths = ["apps/app/**"] }
        other = { repository = "owner/other", context = ".", dockerfile = "Dockerfile", platforms = ["linux/amd64", "linux/arm64"] }
      }
    }
  }

  assert {
    condition     = length(module.trusted_build_sensor) == 1 && toset(keys(output.trusted_build_sensor_dependencies)) == toset(["app", "other"])
    error_message = "Each image must get a dependency of the module-owned trusted-build Sensor"
  }

  assert {
    condition = alltrue([for key, repository in { app = "^owner/app\\.v2$", other = "^owner/other$" } : jsonencode({
      for filter in output.trusted_build_sensor_dependencies[key].filters.data : filter.path => filter.value
      }) == jsonencode({
      "headers.X-Github-Event.0"  = ["^push$"]
      "body.repository.full_name" = [repository]
      "body.ref"                  = ["^refs/heads/main$"]
    })])
    error_message = "A trusted build must start only for a push to main of its own repository"
  }

  assert {
    condition     = strcontains(output.trusted_build_sensor_dependencies["app"].filters.script, jsonencode(["apps/app/**"])) && output.trusted_build_sensor_dependencies["other"].filters.script == null
    error_message = "The path script must carry the image paths, and no paths must add no script"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.trusted_build["app"].yaml_body).spec.serviceAccountName == kubernetes_service_account.build_coordinator[0].metadata[0].name
    error_message = "The trusted-build template must run as the build coordinator"
  }

  assert {
    condition = alltrue([for e in yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].container.env :
    !strcontains(jsonencode(e), kubernetes_service_account.build_coordinator[0].metadata[0].name)])
    error_message = "The checks dispatcher must not reference the build coordinator"
  }

  assert {
    condition = (
      yamldecode(kubectl_manifest.trusted_build["app"].yaml_body).spec.templates[0].retryStrategy.retryPolicy == "OnError" &&
      yamldecode(kubectl_manifest.trusted_build["app"].yaml_body).spec.podMetadata.annotations["karpenter.sh/do-not-disrupt"] == "true" &&
      can(regex("@sha256:[0-9a-f]{64}$", yamldecode(kubectl_manifest.trusted_build["app"].yaml_body).spec.templates[0].container.image))
    )
    error_message = "The trusted build must retry infrastructure errors, resist disruption and run a digest-pinned image"
  }
}

run "trusted_build_identity_admission_without_deploys" {
  command = plan

  variables {
    projects = {}
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app   = { repository = "owner/app.v2", context = "apps/app", dockerfile = "apps/app/Dockerfile", platforms = ["linux/arm64"], paths = ["apps/app/**"] }
        other = { repository = "owner/other", context = ".", dockerfile = "Dockerfile", platforms = ["linux/amd64", "linux/arm64"] }
      }
    }
  }

  assert {
    condition = jsondecode(one([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ])) == [{ serviceAccount = kubernetes_service_account.build_coordinator[0].metadata[0].name, templatePrefix = "trusted-build-" }]
    error_message = "The build coordinator must be restricted to trusted-build-<key> WorkflowTemplates even without deploys"
  }

  assert {
    condition = length(setsubtract(
      ["system:serviceaccount:${var.namespace}:${kubernetes_service_account.dispatch.metadata[0].name}", "system:serviceaccount:${var.namespace}:${module.sensor.service_account_name}"],
      jsondecode(one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "checkIdentities"])),
    )) == 0
    error_message = "The checks dispatcher and the checks Sensor must not create identity Workflows"
  }

  assert {
    condition     = strcontains(yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.validations[0].expression, "!(request.userInfo.username in variables.checkIdentities)")
    error_message = "The workflow rule must deny identity Workflows to the check identities"
  }

  assert {
    condition     = length(kubectl_manifest.identity_input_admission) == 1
    error_message = "The identity input policy must guard the trusted-build templates without deploys"
  }
}

run "rejects_trusted_build_repository_with_ref" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app = { repository = "owner/app/refs/heads/release", context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm64"] }
      }
    }
  }

  expect_failures = [var.trusted_build]
}

run "rejects_trusted_build_path_outside_repository" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app = { repository = "owner/app", context = "../other", dockerfile = "Dockerfile", platforms = ["linux/arm64"] }
      }
    }
  }

  expect_failures = [var.trusted_build]
}

run "rejects_trusted_build_unknown_platform" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app = { repository = "owner/app", context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm"] }
      }
    }
  }

  expect_failures = [var.trusted_build]
}

run "rejects_trusted_build_images_without_builder" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      images            = { app = { repository = "owner/app", context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm64"] } }
    }
  }

  expect_failures = [var.trusted_build]
}

run "build_deploy_template_only_with_rollout" {
  command = plan

  assert {
    condition     = toset(keys(kubectl_manifest.build_deploy)) == toset(["deployed"])
    error_message = "Only projects with rollout get a build-deploy WorkflowTemplate"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.build_deploy["deployed"].yaml_body).spec.synchronization.mutex.name == "build-deploy-deployed"
    error_message = "Rollouts of one project must share a mutex"
  }
}

run "sensor_targets_build_or_build_deploy" {
  command = plan

  assert {
    condition     = output.push_workflow_templates == { build-only = "build-build-only", deployed = "build-deploy-deployed" }
    error_message = "Build-only projects trigger the build template, rollout projects the build-deploy template"
  }
}

run "webhook_repositories_union" {
  command = plan

  assert {
    condition     = toset(output.webhook_repositories) == toset(["owner/build-only", "owner/deployed", "owner/infra", "owner/manual"])
    error_message = "The EventSource must accept the check repositories and every project repository"
  }
}

run "webhook_repositories_deduplicated" {
  command = plan

  variables {
    checks = {
      repositories = ["owner/manual"]
      argo_url     = "https://argo.example"
    }
  }

  assert {
    condition     = length([for repo in output.webhook_repositories : repo if repo == "owner/manual"]) == 1
    error_message = "A repository that is both checked and built must appear once"
  }
}

run "override_wins_over_global_code_repo" {
  command = plan

  variables {
    code_repo = "github.com/owner/shared"
    projects = {
      shared = { build = { image_repo = "shared" } }
      other = {
        code_repo_override = "github.com/owner/other"
        build              = { image_repo = "other" }
      }
    }
  }

  assert {
    condition     = toset(output.webhook_repositories) == toset(["owner/infra", "owner/shared", "owner/other"])
    error_message = "A project uses code_repo_override when set and the global code_repo otherwise"
  }
}

run "rejects_project_without_any_code_repo" {
  command = plan

  variables {
    code_repo = null
    projects = {
      orphan = { build = { image_repo = "orphan" } }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_non_github_code_repo_override" {
  command = plan

  variables {
    projects = {
      bad = {
        code_repo_override = "gitlab.com/owner/bad"
        build              = { image_repo = "bad" }
      }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_non_github_global_code_repo" {
  command = plan

  variables {
    code_repo = "gitlab.com/owner/bad"
  }

  expect_failures = [var.code_repo]
}

run "tf_runner_absent_without_deploys" {
  command = plan

  variables {
    projects = {}
  }

  assert {
    condition     = length(kubernetes_service_account.tf_runner) + length(kubernetes_cluster_role_binding.tf_runner) + length(vault_kubernetes_auth_backend_role.tf_runner) + length(module.tf_runner_workflow_identity) + length(kubectl_manifest.workflow_identity_admission) + length(kubectl_manifest.workflow_identity_admission_binding) + length(kubectl_manifest.identity_input_admission) + length(kubectl_manifest.identity_input_admission_binding) == 0
    error_message = "The tf-runner identity must not exist without deploys"
  }
}

run "tf_runner_with_deploys" {
  command = plan

  variables {
    deploys = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = length(kubernetes_service_account.tf_runner) + length(kubernetes_cluster_role_binding.tf_runner) + length(vault_kubernetes_auth_backend_role.tf_runner) + length(module.tf_runner_workflow_identity) == 4
    error_message = "Deploys must create the tf-runner identity"
  }

  assert {
    condition     = vault_kubernetes_auth_backend_role.tf_runner[0].token_policies == toset(["superuser"])
    error_message = "The runner Vault role must carry only the superuser policy"
  }

  assert {
    condition     = kubernetes_cluster_role_binding.tf_runner[0].role_ref[0].name == "cluster-admin"
    error_message = "The runner must bind cluster-admin"
  }
}

run "tf_planner_only_with_pr_plan" {
  command = plan

  variables {
    deploys = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = length(kubernetes_service_account.tf_planner) + length(module.tf_planner_aws_identity) + length(aws_iam_role_policy_attachment.tf_planner_read_only) + length(kubernetes_cluster_role_binding.tf_planner) + length(vault_policy.tf_planner) + length(vault_kubernetes_auth_backend_role.tf_planner) == 0
    error_message = "The tf-planner identity must not exist unless a deploy sets pr_plan"
  }

  assert {
    condition     = !contains(jsondecode(one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"])), { serviceAccount = "tf-planner", templatePrefix = "tf-plan-" })
    error_message = "The admission pairs must not name tf-planner without pr_plan"
  }
}

run "tf_planner_is_read_only" {
  command = plan

  variables {
    deploys = {
      example = { tf_apply_dir = "environments/prod/us-east-2/example" }
      other   = { tf_apply_dir = "environments/prod/us-east-2/other", pr_plan = true }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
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
    condition = alltrue([for a in ["ec2:DescribeInstanceAttribute", "ec2:DescribeLaunchTemplateVersions", "ec2:GetLaunchTemplateData"] :
    contains(flatten([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : s.actions if s.effect == "Deny"]), a)])
    error_message = "The planner must be denied EC2 user data, which holds Talos machine secrets"
  }

  assert {
    condition     = contains(flatten([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : s.actions if s.effect == "Deny"]), "sqs:ReceiveMessage")
    error_message = "The planner must be denied sqs:ReceiveMessage, which consumes Karpenter interruption events"
  }

  assert {
    condition     = contains(jsondecode(one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"])), { serviceAccount = "tf-planner", templatePrefix = "tf-plan-" })
    error_message = "The policy must restrict tf-planner to tf-plan-<key> WorkflowTemplates"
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

run "tf_planner_reads_only_listed_state" {
  command = plan

  variables {
    deploys = {
      example = { tf_apply_dir = "environments/prod/us-east-2/example", pr_plan_state_deps = ["environments/prod/us-east-2/ignored"] }
      other   = { tf_apply_dir = "environments/prod/us-east-2/other", pr_plan = true, pr_plan_state_deps = ["environments/prod/us-east-2/network"] }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  assert {
    condition = one([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : s.not_resources if s.effect == "Deny" && contains(s.actions, "s3:GetObject")]) == toset([
      "arn:aws:s3:::tf-state/repo/prod/us-east-2/other/terraform.tfstate",
      "arn:aws:s3:::tf-state/repo/prod/us-east-2/network/terraform.tfstate",
    ])
    error_message = "The planner may read only the state keys of pr_plan deploys and their pr_plan_state_deps"
  }

  assert {
    condition     = toset(one([for s in data.aws_iam_policy_document.tf_planner_deny[0].statement : one([for c in s.condition : c.values if c.test == "StringNotLike"]) if contains(s.actions, "s3:ListBucket")])) == toset(["repo/prod/us-east-2/other/terraform.tfstate", "repo/prod/us-east-2/network/terraform.tfstate"])
    error_message = "Prefixed bucket lists must be denied outside the readable state keys"
  }
}

run "rejects_pr_plan_key_changed" {
  command = plan

  variables {
    deploys  = { changed = { tf_apply_dir = "environments/prod/changed", pr_plan = true } }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  expect_failures = [var.deploys]
}

run "tf_planner_state_dirs_are_validated" {
  command = plan

  variables {
    deploys = {
      other = { tf_apply_dir = "environments/prod/other", pr_plan = true, pr_plan_state_deps = ["environments/prod/../talos"] }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  expect_failures = [var.deploys]
}

run "tf_planner_state_dirs_reject_wildcards" {
  command = plan

  variables {
    deploys = {
      other = { tf_apply_dir = "environments/prod/other", pr_plan = true, pr_plan_state_deps = ["environments/prod/*"] }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  expect_failures = [var.deploys]
}

run "tf_planner_requires_tf_state" {
  command = plan

  variables {
    deploys = { other = { tf_apply_dir = "environments/prod/other", pr_plan = true } }
  }

  expect_failures = [var.tf_state]
}

run "tf_plan_template_runs_pr_code_only_as_planner" {
  command = plan

  variables {
    deploys  = { other = { tf_apply_dir = "environments/prod/us-east-2/other", pr_plan = true } }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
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

run "tf_plan_template_per_pr_plan_deploy" {
  command = plan

  variables {
    deploys = {
      example = { tf_apply_dir = "environments/prod/us-east-2/example" }
      other   = { tf_apply_dir = "environments/prod/us-east-2/Other_Dir", pr_plan = true }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  assert {
    condition     = keys(kubectl_manifest.tf_plan) == ["other"]
    error_message = "Only deploys with pr_plan may get a tf-plan-<key> WorkflowTemplate"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.synchronization.mutex.name == "tf-plan-environments-prod-us-east-2-other-dir"
    error_message = "Plans must use a mutex per directory that differs from the tf-apply mutex"
  }

  assert {
    condition = [for p in [jsondecode(one([for e in yamldecode(kubectl_manifest.dispatch_template.yaml_body).spec.templates[0].container.env : e.value if e.name == "PR_PLANS"]))] : [p.repository, p.deploys]][0] == [
      "owner/infra", { other = "environments/prod/us-east-2/Other_Dir" },
    ]
    error_message = "Dispatch may accept and select plan jobs only for pr_plan deploys of the repository that tf-plan templates clone"
  }

  assert {
    condition     = one([for p in yamldecode(kubectl_manifest.tf_plan["other"].yaml_body).spec.arguments.parameters : p.enum if p.name == "local_source"]) == ["true", "false"]
    error_message = "local_source must stay an enum so a submitted Workflow cannot pass free text into the plan pod"
  }
}

run "dispatch_exemption_admits_only_tf_plan_templates" {
  command = plan

  variables {
    deploys = {
      example = { tf_apply_dir = "environments/prod/us-east-2/example" }
      other   = { tf_apply_dir = "environments/prod/us-east-2/other", pr_plan = true }
    }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images            = { app = { repository = "owner/app", context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm64"] } }
    }
  }

  assert {
    condition     = strcontains(yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.validations[0].expression, "request.operation == 'CREATE' && request.userInfo.username == variables.dispatcher &&\n      object.spec.?workflowTemplateRef.?name.orValue('') in variables.dispatchTemplates")
    error_message = "The workflow rule must let cicd-dispatch create Workflows that reference a listed template, by exact name"
  }

  assert {
    condition = one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "dispatcher"]) == (
      "'system:serviceaccount:${var.namespace}:${kubernetes_service_account.dispatch.metadata[0].name}'"
    )
    error_message = "Only cicd-dispatch may use the exemption"
  }

  assert {
    condition     = jsondecode(one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "dispatchTemplates"])) == ["tf-plan-other"]
    error_message = "The exemption must list only tf-plan-<key> templates, never tf-apply-* or trusted-build-*"
  }
}

run "rejects_long_pr_plan_deploy_key" {
  command = plan

  variables {
    deploys  = { a-deploy-key-that-has-35-characters = { tf_apply_dir = "environments/prod/other", pr_plan = true } }
    tf_state = { bucket = "tf-state", repo_name = "repo" }
  }

  expect_failures = [var.deploys]
}

run "workflow_identity_admission_pairs" {
  command = plan

  variables {
    deploys = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.workflow_identity_admission_binding[0].yaml_body).spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == var.namespace
    error_message = "The workflow identity policy must bind to the module namespace"
  }

  assert {
    condition = contains(jsondecode(one([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ])), { serviceAccount = "tf-runner", templatePrefix = "tf-apply-" })
    error_message = "The policy must restrict tf-runner to tf-apply-<key> WorkflowTemplates"
  }
}

run "identity_input_admission_rules" {
  command = plan

  variables {
    projects = {}
    deploys  = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.identity_input_admission_binding[0].yaml_body).spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == var.namespace
    error_message = "The identity input policy must bind to the module namespace"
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
    condition = alltrue([for res in ["workflowtemplates", "sensors", "configmaps", "secrets"] : length([
      for v in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.validations : v if strcontains(v.expression, "request.resource.resource != '${res}'")
    ]) == 1])
    error_message = "Each guarded kind must have its own validation"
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

run "project_identity_admission_pairs" {
  command = plan

  override_resource {
    target = module.build["manual"].module.image_builder_workflow.random_id.workflow_id
    values = { hex = "build-manual-sa" }
  }
  override_resource {
    target = module.build["build-only"].module.image_builder_workflow.random_id.workflow_id
    values = { hex = "build-build-only-sa" }
  }
  override_resource {
    target = module.build["deployed"].module.image_builder_workflow.random_id.workflow_id
    values = { hex = "build-deployed-sa" }
  }
  override_resource {
    target = module.rollout["deployed"].module.rollout_workflow.random_id.workflow_id
    values = { hex = "rollout-deployed-sa" }
  }
  override_resource {
    target = module.build_deploy["deployed"].random_id.workflow_id
    values = { hex = "build-deploy-deployed-sa" }
  }

  assert {
    condition = length(setsubtract([
      { serviceAccount = "build-manual-sa", templatePrefix = "build-manual" },
      { serviceAccount = "build-build-only-sa", templatePrefix = "build-build-only" },
      { serviceAccount = "build-deployed-sa", templatePrefix = "build-deployed" },
      { serviceAccount = "rollout-deployed-sa", templatePrefix = "rollout-deployed" },
      { serviceAccount = "build-deployed-sa", templatePrefix = "build-deploy-deployed" },
      { serviceAccount = "rollout-deployed-sa", templatePrefix = "build-deploy-deployed" },
      { serviceAccount = "build-deploy-deployed-sa", templatePrefix = "build-deploy-deployed" },
      ], jsondecode(one([
        for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "pairs"
    ])))) == 0
    error_message = "Each project build, rollout and build-deploy ServiceAccount must be restricted to its own WorkflowTemplates, and build-deploy Workflows must be able to run the build and rollout pods"
  }

  assert {
    condition     = strcontains(yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.validations[1].expression, "variables.pairs.exists(p, p.serviceAccount == a && o.name.startsWith(p.templatePrefix))")
    error_message = "A pod of a ServiceAccount with several pairs must be admitted under a Workflow of any of its pairs"
  }

  assert {
    condition = length(setsubtract(
      concat([for build in module.build : build.scripts_config_map_name], [for rollout in module.rollout : rollout.scripts_config_map_name]),
      flatten([for r in yamldecode(kubectl_manifest.identity_input_admission[0].yaml_body).spec.matchConstraints.resourceRules : r.resourceNames if contains(r.resources, "configmaps")]),
    )) == 0
    error_message = "Only the Terraform applier may change the script ConfigMaps mounted into project build and rollout pods"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.build_deploy["deployed"].yaml_body).spec.podSpecPatch == local.executor_pod_spec_patch
    error_message = "Push Workflows may set no podSpecPatch, so the build-deploy template must carry the executor patch"
  }
}

run "deploy_sensors_start_only_their_templates" {
  command = plan

  variables {
    trusted_build = {
      oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.example"
      oidc_issuer_url   = "https://oidc.example"
      repository_url    = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
      builder           = { namespace = "buildkit", statefulset = "buildkit" }
      images = {
        app = { repository = "owner/app", context = ".", dockerfile = "Dockerfile", platforms = ["linux/arm64"] }
      }
    }
  }

  assert {
    condition = length(setsubtract(
      concat(
        [for key, sensor in module.push_sensor : { creator = "system:serviceaccount:${var.namespace}:${sensor.service_account_name}", template = output.push_workflow_templates[key] }],
        [for t in kubectl_manifest.trusted_build : { creator = "system:serviceaccount:${var.namespace}:${module.trusted_build_sensor[0].service_account_name}", template = t.name }],
      ),
      jsondecode(one([for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.variables : v.expression if v.name == "deploySensors"])),
    )) == 0
    error_message = "Each push Sensor and the trusted-build Sensor must be limited to their own WorkflowTemplates"
  }

  assert {
    condition = length([
      for v in yamldecode(kubectl_manifest.workflow_identity_admission[0].yaml_body).spec.validations : v
      if strcontains(v.expression, "s.creator == request.userInfo.username && s.template == object.spec.?workflowTemplateRef.?name.orValue('')")
    ]) == 1
    error_message = "The workflow identity policy must deny a deploy Sensor any other WorkflowTemplate"
  }
}

run "identity_input_admission_requires_applier" {
  command = plan

  variables {
    deploys           = { example = { tf_apply_dir = "environments/prod/us-east-2/example" } }
    terraform_applier = null
  }

  expect_failures = [kubectl_manifest.identity_input_admission]
}

run "dispatch_may_only_stop_job_workflows" {
  command = plan

  variables {
    projects = {}
  }

  assert {
    condition     = toset(flatten([for r in kubernetes_role.dispatch.rule : r.verbs if contains(r.resources, "workflows")])) == toset(["create", "get", "list", "patch"])
    error_message = "cicd-dispatch must not get update, delete or any Workflow verb beyond create, get, list and patch"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.dispatch_update_admission_binding.yaml_body).spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == var.namespace
    error_message = "The dispatch update policy must bind to the module namespace"
  }

  assert {
    condition = alltrue([
      for r in yamldecode(kubectl_manifest.dispatch_update_admission.yaml_body).spec.matchConstraints.resourceRules :
      toset(r.operations) == toset(["UPDATE", "DELETE"]) && r.resources == ["workflows"]
    ])
    error_message = "The dispatch update policy must match every Workflow update and delete"
  }

  assert {
    condition     = one(yamldecode(kubectl_manifest.dispatch_update_admission.yaml_body).spec.matchConditions).expression == "request.userInfo.username == 'system:serviceaccount:${var.namespace}:${kubernetes_service_account.dispatch.metadata[0].name}'"
    error_message = "The dispatch update policy must apply to the cicd-dispatch ServiceAccount"
  }

  assert {
    condition = length([
      for v in yamldecode(kubectl_manifest.dispatch_update_admission.yaml_body).spec.validations : v
      if strcontains(v.expression, "== '${kubernetes_service_account.job.metadata[0].name}'") && strcontains(v.expression, "!('workflowTemplateRef' in dyn(oldObject.spec))")
    ]) == 1
    error_message = "The dispatch update policy must admit only job Workflows, which run as the job ServiceAccount and reference no WorkflowTemplate"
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

run "tf_apply_template_per_deploy" {
  command = plan

  variables {
    deploys = {
      ecr = { tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos" }
      vault = {
        tf_apply_dir    = "environments/prod/us-east-2/Kube_Vault/"
        timeout_seconds = 600
      }
    }
  }

  assert {
    condition     = [for key in sort(keys(kubectl_manifest.tf_apply)) : yamldecode(kubectl_manifest.tf_apply[key].yaml_body).metadata.name] == ["tf-apply-ecr", "tf-apply-vault"]
    error_message = "Each deploy must create one tf-apply-<key> WorkflowTemplate"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_apply["vault"].yaml_body).spec.synchronization.mutex.name == "tf-apply-environments-prod-us-east-2-kube-vault"
    error_message = "The mutex name must derive from tf_apply_dir as a lowercase dash-separated name"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.tf_apply["vault"].yaml_body).spec.activeDeadlineSeconds == 600
    error_message = "activeDeadlineSeconds must come from timeout_seconds"
  }

  assert {
    condition = alltrue([for key in keys(kubectl_manifest.tf_apply) : length([
      for template in yamldecode(kubectl_manifest.tf_apply[key].yaml_body).spec.templates : template
      if can(template.suspend) && try(template.suspend.duration, null) == null
    ]) == 1])
    error_message = "Each template must suspend exactly once, with no suspend.duration that would auto-approve"
  }

  assert {
    condition     = one([for env in one(yamldecode(kubectl_manifest.tf_apply["ecr"].yaml_body).spec.templates[1].initContainers).env : env.value if env.name == "GITHUB_REPOSITORY"]) == "owner/infra"
    error_message = "The token must be minted for the owner/name parsed from repo_url"
  }
}

run "rejects_non_kebab_deploy_key" {
  command = plan

  variables {
    deploys = { ecr_repos = { tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos" } }
  }

  expect_failures = [var.deploys]
}

run "slack_absent_without_slack" {
  command = plan

  variables {
    deploys = { ecr = { tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos" } }
  }

  assert {
    condition     = length(module.slack_event_source) + length(module.slack_sensor) + length(kubectl_manifest.slack_approver) + length(kubernetes_service_account.slack_approver) + length(kubernetes_role.slack_approver) + length(kubernetes_role_binding.slack_approver) == 0
    error_message = "No Slack resources may exist when no deploy sets slack"
  }

  assert {
    condition     = toset(keys(kubernetes_config_map.tf_apply_scripts[0].data)) == toset(["tf-apply.sh"])
    error_message = "The Slack script must not be added to the ConfigMap when no deploy sets slack"
  }
}

run "slack_notify_only_for_deploys_with_slack" {
  command = plan

  variables {
    deploys = {
      ecr = {
        tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos"
        slack        = { channel = "C0123ABCD", approver_user_ids = ["U0123ABCD"] }
      }
      vault = { tf_apply_dir = "environments/prod/us-east-2/kube_vault" }
    }
  }

  assert {
    condition = { for key, manifest in kubectl_manifest.tf_apply : key => [
      for template in yamldecode(manifest.yaml_body).spec.templates : template.name if template.name == "notify"
    ] } == { ecr = ["notify"], vault = [] }
    error_message = "Only deploys with slack get the notify template"
  }

  assert {
    condition = { for key, manifest in kubectl_manifest.tf_apply : key => [
      for step in flatten(yamldecode(manifest.yaml_body).spec.templates[0].steps) : step.name
    ] } == { ecr = ["clone", "plan", "notify", "approve", "apply"], vault = ["clone", "plan", "approve", "apply"] }
    error_message = "The notify step must run between plan and approve only for deploys with slack"
  }

  assert {
    condition     = length(module.slack_event_source) + length(module.slack_sensor) + length(kubectl_manifest.slack_approver) == 3
    error_message = "A deploy with slack must create the EventSource, the Sensor and the approver WorkflowTemplate"
  }
}

run "slack_sensor_allowlist" {
  command = plan

  variables {
    deploys = {
      ecr = {
        tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos"
        slack        = { channel = "C0123ABCD", approver_user_ids = ["U0123ABCD", "W0456EFGH"] }
      }
      vault = { tf_apply_dir = "environments/prod/us-east-2/kube_vault" }
    }
  }

  assert {
    condition     = keys(output.slack.sensor_dependencies) == ["ecr"]
    error_message = "Only deploys with slack get a Sensor dependency"
  }

  assert {
    condition     = one([for filter in output.slack.sensor_dependencies["ecr"].filters.data : filter.value if filter.path == "user.id"]) == ["^U0123ABCD$", "^W0456EFGH$"]
    error_message = "The Sensor must accept only the deploy's approver user IDs, anchored"
  }

  assert {
    condition = alltrue([for value in one([for filter in output.slack.sensor_dependencies["ecr"].filters.data : filter.value if filter.path == "actions.0.value"]) :
    startswith(value, "^tf-apply-ecr-") && endswith(value, "$")])
    error_message = "The Sensor must accept only anchored ^tf-apply-<key>- workflow names"
  }
}

run "slack_event_source_requires_signature" {
  command = plan

  variables {
    deploys = {
      ecr = {
        tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos"
        slack        = { channel = "C0123ABCD", approver_user_ids = ["U0123ABCD"] }
      }
    }
  }

  assert {
    condition     = output.slack.event_source.slack.default.signingSecret.name == output.slack.secret && output.slack.event_source.slack.default.signingSecret.key != ""
    error_message = "The Slack EventSource must verify request signatures with the signing secret"
  }
}

run "rejects_unanchorable_slack_user_id" {
  command = plan

  variables {
    deploys = {
      ecr = {
        tf_apply_dir = "environments/prod/us-east-2/aws_ecr_repos"
        slack        = { channel = "C0123ABCD", approver_user_ids = [".*"] }
      }
    }
  }

  expect_failures = [var.deploys]
}

run "pr_job_egress_excludes_internal_ranges" {
  command = plan

  assert {
    condition = alltrue([
      for cidr in ["10.0.0.0/8", "169.254.0.0/16", "100.64.0.0/10"] :
      contains(one([for rule in yamldecode(kubectl_manifest.isolate_pr_jobs.yaml_body).spec.egress : rule.toCIDRSet[0].except if try(rule.toCIDRSet, null) != null]), cidr)
    ])
    error_message = "PR job egress must exclude private, metadata and CGNAT ranges"
  }

  assert {
    condition     = length([for rule in yamldecode(kubectl_manifest.isolate_pr_jobs.yaml_body).spec.egress : rule if try(rule.toCIDRSet, null) != null && [for p in rule.toPorts : p.ports[0].port] != ["443"]]) == 0
    error_message = "Only TCP 443 may be allowed to public addresses"
  }
}

run "github_event_source_runs_two_replicas_on_separate_hosts" {
  command = plan

  assert {
    condition     = module.event_source.spec.replicas == 2
    error_message = "The github EventSource must run 2 replicas so one restart drops no webhooks"
  }

  assert {
    condition     = length(module.event_source.spec.template.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution) > 0
    error_message = "The replicas must not share a host"
  }
}
