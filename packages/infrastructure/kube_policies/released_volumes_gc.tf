// Deletes released persistentvolumes after a specified number of days
resource "kubectl_manifest" "released_pv_gc" {
  count             = var.gc_released_volumes_after_days > -1 ? 1 : 0
  yaml_body         = yamlencode(local.cel_released_pv_gc)
  force_conflicts   = true
  server_side_apply = true
}
