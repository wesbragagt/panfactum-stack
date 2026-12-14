mock_provider "kubernetes" {
  mock_data "kubernetes_config_map" {
    defaults = { data = { s3 = "s3:\n  bucket: bucket\n" } }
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
}
mock_provider "pf" {}

variables {
  name       = "oom"
  namespace  = "test"
  entrypoint = "sized"
  oom_retry  = { max_retries = 2, growth_factor = 1.5 }
  templates = [
    {
      name = "sized"
      container = {
        resources = {
          requests = { cpu = "100m", memory = "512Mi" }
          limits   = { memory = "1Gi" }
        }
      }
    },
    { name = "defaulted", container = {} },
    { name = "patched", container = {}, podSpecPatch = "{}" },
  ]
}

run "memory_grows_per_retry_from_each_container_size" {
  command = apply

  assert {
    condition = yamldecode(output.workflow_spec.templates[0].podSpecPatch).containers[0].resources == {
      requests = { cpu = "100m", memory = "{{=sprig.int(retries) == 0 ? '512Mi' : sprig.int(retries) == 1 ? '768Mi' : '1152Mi'}}" }
      limits   = { memory = "{{=sprig.int(retries) == 0 ? '1024Mi' : sprig.int(retries) == 1 ? '1536Mi' : '2304Mi'}}" }
    }
    error_message = "A sized container must scale request and limit from its own memory and keep its CPU request."
  }

  assert {
    condition     = yamldecode(output.workflow_spec.templates[1].podSpecPatch).containers[0].resources.limits.memory == "{{=sprig.int(retries) == 0 ? '100Mi' : sprig.int(retries) == 1 ? '150Mi' : '225Mi'}}"
    error_message = "A container without resources must scale from default_resources."
  }

  assert {
    condition     = output.workflow_spec.templates[2].podSpecPatch == "{}"
    error_message = "A template's own podSpecPatch must win over the OOM ladder."
  }

  assert {
    condition     = output.workflow_spec.retryStrategy.limit == 2 && strcontains(output.workflow_spec.retryStrategy.expression, "OOMKilled")
    error_message = "oom_retry must set the workflow retry limit and the OOM expression."
  }
}

run "memory_outside_mi_or_gi_fails" {
  command = plan

  variables {
    templates = [{ name = "sized", container = { resources = { limits = { memory = "1G" } } } }]
  }

  expect_failures = [output.workflow_spec]
}

run "custom_retry_expression_conflicts" {
  command = plan

  variables {
    retry_expression = "true"
  }

  expect_failures = [var.oom_retry]
}

run "growth_factor_must_grow" {
  command = plan

  variables {
    oom_retry = { growth_factor = 1 }
  }

  expect_failures = [var.oom_retry]
}

run "max_retries_must_be_whole" {
  command = plan

  variables {
    oom_retry = { max_retries = 1.5 }
  }

  expect_failures = [var.oom_retry]
}
