locals {
  default_tolerations = compact([
    var.default_arm64_toleration_enabled ? "arm64" : null,
    var.default_spot_toleration_enabled ? "spot" : null,
    var.default_burstable_toleration_enabled ? "burstable" : null,
    var.default_controller_toleration_enabled ? "controller" : null
  ])

}
