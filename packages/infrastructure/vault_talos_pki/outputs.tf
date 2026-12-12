output "ca_certificate" {
  description = "Public PEM of the Talos client CA, for machine.acceptedCAs."
  value       = vault_pki_secret_backend_root_cert.ca.certificate
}

output "auth_path" {
  description = "Mount path of the JWT auth method. Log in at /v1/auth/<auth_path>/login."
  value       = vault_jwt_auth_backend.sts.path
}

output "roles" {
  description = "Map of Talos role to its JWT auth role name, CSR sign path and certificate lifetime in seconds."
  value = {
    for role, r in local.roles : role => {
      auth_role = vault_jwt_auth_backend_role.talos[role].role_name
      sign_path = "${vault_mount.pki.path}/sign/${r.name}"
      ttl       = r.ttl
    }
  }
}
