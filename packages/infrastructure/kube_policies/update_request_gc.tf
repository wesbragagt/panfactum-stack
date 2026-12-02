// Deletes unprocessed update requests after 24 hours
resource "kubectl_manifest" "update_request_gc" {
  yaml_body         = yamlencode(local.cel_update_request_gc)
  force_conflicts   = true
  server_side_apply = true
}
