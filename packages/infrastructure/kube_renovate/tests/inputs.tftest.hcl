mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {
  mock_resource "random_id" {
    defaults = { hex = "0123456789abcdef" }
  }
}
mock_provider "pf" {}

run "rejects_repository_without_owner" {
  command = plan
  variables {
    repositories = ["homelab"]
  }
  expect_failures = [var.repositories]
}

run "rejects_repositories_from_two_owners" {
  command = plan
  variables {
    repositories = ["wesbragagt/homelab", "other/repo"]
  }
  expect_failures = [var.repositories]
}

run "rejects_unknown_preset" {
  command = plan
  variables {
    repositories = ["wesbragagt/homelab"]
    preset       = "yolo"
  }
  expect_failures = [var.preset]
}

run "balanced_automerges_after_release_age" {
  command = plan
  variables {
    repositories = ["wesbragagt/homelab"]
    preset       = "balanced"
  }
  assert {
    condition     = jsondecode(kubernetes_config_map.renovate.data["config.json"]).packageRules[0].automerge && jsondecode(kubernetes_config_map.renovate.data["config.json"]).minimumReleaseAge != null
    error_message = "balanced must automerge non-major updates after a release age"
  }
}

run "aggressive_groups_non_major" {
  command = plan
  variables {
    repositories = ["wesbragagt/homelab"]
    preset       = "aggressive"
  }
  assert {
    condition     = contains(jsondecode(kubernetes_config_map.renovate.data["config.json"]).extends, "group:allNonMajor")
    error_message = "aggressive must group non-major updates"
  }
}

run "security_disables_every_update_type_but_patch" {
  command = plan
  variables {
    repositories = ["wesbragagt/homelab"]
    preset       = "security"
  }
  assert {
    condition     = !contains(jsondecode(kubernetes_config_map.renovate.data["config.json"]).packageRules[0].matchUpdateTypes, "patch") && !jsondecode(kubernetes_config_map.renovate.data["config.json"]).packageRules[0].enabled && jsondecode(kubernetes_config_map.renovate.data["config.json"]).osvVulnerabilityAlerts && jsondecode(kubernetes_config_map.renovate.data["config.json"]).separateMinorPatch
    error_message = "security must disable non-patch update types, keep separate patch updates and enable OSV alerts"
  }
}
