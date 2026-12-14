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
mock_provider "random" {
  mock_resource "random_id" {
    defaults = { hex = "0123456789abcdef", b64_url = "abcdefghijklmnop" }
  }
}

variables {
  name                               = "rollout-app"
  namespace                          = "cicd"
  workflow_service_account_namespace = "cicd"
  target_namespace                   = "app"
  image_repository                   = "123456789012.dkr.ecr.us-east-2.amazonaws.com/app"
  deployments                        = [{ name = "web", container = "web" }]
}

run "init_job_rbac_only_with_init_jobs" {
  command = plan

  assert {
    condition     = length(kubernetes_role.rollout_init) == 0 && length(kubernetes_role_binding.rollout_init) == 0
    error_message = "Job and pod log permissions must not exist without init jobs"
  }
}

run "init_job_rbac_with_init_jobs" {
  command = plan

  variables {
    init_jobs = [{
      name         = "migrate"
      inherit_from = { deployment = "web", container = "web" }
      command      = ["migrate"]
    }]
  }

  assert {
    condition     = length(kubernetes_role.rollout_init) == 1 && kubernetes_role.rollout_init[0].metadata[0].namespace == "app"
    error_message = "Init job permissions must be granted in the target namespace"
  }
}

run "rejects_empty_deployments" {
  command = plan

  variables {
    deployments = []
  }

  expect_failures = [var.deployments]
}

run "main_guard_runs_before_rollout" {
  command = apply

  variables {
    main_guard = {
      script                 = "exit 1"
      code_repo              = "github.com/owner/app"
      github_app_secret_name = "github-app"
      node_image             = "node@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    }
  }

  assert {
    condition     = one([for c in yamldecode(kubectl_manifest.rollout_workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.dependencies if c.name == "pre-rollout"]) == ["main-guard"]
    error_message = "The first rollout container must wait for the main guard"
  }

  assert {
    condition     = one([for c in yamldecode(kubectl_manifest.rollout_workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.dependencies if c.name == "main-guard"]) == ["github-token"]
    error_message = "The guard reads the minted token, so it must wait for github-token"
  }

  assert {
    condition = toset([
      for c in yamldecode(kubectl_manifest.rollout_workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.name
      if anytrue([for e in c.env : e.name == "GITHUB_APP_PRIVATE_KEY"])
    ]) == toset(["github-token"])
    error_message = "Only the github-token container may read the GitHub App private key"
  }
}
