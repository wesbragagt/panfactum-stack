mock_provider "kubernetes" {
  mock_data "kubernetes_config_map" {
    defaults = { data = { s3 = "s3:\n  bucket: bucket\n", bucket = "bucket" } }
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
    defaults = { region = "us-east-2" }
  }
}
mock_provider "pf" {}

variables {
  name                   = "build-app"
  namespace              = "cicd"
  code_repo              = "github.com/owner/app"
  image_repo             = "app"
  amd_builder_enabled    = false
  github_app_secret_name = "github-app"
}

run "app_private_key_only_reaches_token_container" {
  command = apply

  assert {
    condition = toset([
      for c in yamldecode(kubectl_manifest.workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.name
      if anytrue([for e in c.env : e.name == "GITHUB_APP_PRIVATE_KEY"])
    ]) == toset(["github-token"])
    error_message = "Only the github-token container may read the GitHub App private key"
  }

  assert {
    condition = [
      for c in yamldecode(kubectl_manifest.workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.dependencies
      if c.name == "setup"
    ][0] == ["github-token"]
    error_message = "setup resolves the commit with the token, so it must wait for github-token"
  }
}

run "static_credentials_without_app" {
  command = apply

  variables {
    github_app_secret_name = null
  }

  assert {
    condition = !contains([
      for c in yamldecode(kubectl_manifest.workflow_template.yaml_body).spec.templates[0].containerSet.containers : c.name
    ], "github-token")
    error_message = "Without a GitHub App the build must not mint a token"
  }
}

run "port_forward_only_to_enabled_builders" {
  command = apply

  assert {
    condition     = kubernetes_role.buildkit_port_forward.rule[0].resource_names == toset(["buildkit-arm64-0"])
    error_message = "The build may port-forward only to the BuildKit pods of enabled architectures"
  }
}

run "main_guard_runs_only_when_set" {
  command = apply

  variables {
    main_guard_script = "exit 1"
  }

  assert {
    condition     = kubernetes_config_map.scripts.data["main-guard.sh"] == var.main_guard_script
    error_message = "setup runs /scripts/main-guard.sh, so the ConfigMap must carry main_guard_script"
  }
}
