locals {
  machine_secrets = var.secrets_bundle == null ? var.machine_secrets : {
    certs = {
      etcd               = { cert = var.secrets_bundle.certs.etcd.crt, key = var.secrets_bundle.certs.etcd.key }
      k8s                = { cert = var.secrets_bundle.certs.k8s.crt, key = var.secrets_bundle.certs.k8s.key }
      k8s_aggregator     = { cert = var.secrets_bundle.certs.k8saggregator.crt, key = var.secrets_bundle.certs.k8saggregator.key }
      k8s_serviceaccount = { key = var.secrets_bundle.certs.k8sserviceaccount.key }
      os                 = { cert = var.secrets_bundle.certs.os.crt, key = var.secrets_bundle.certs.os.key }
    }
    cluster = var.secrets_bundle.cluster
    secrets = {
      bootstrap_token             = var.secrets_bundle.secrets.bootstraptoken
      secretbox_encryption_secret = var.secrets_bundle.secrets.secretboxencryptionsecret
    }
    trustdinfo = var.secrets_bundle.trustdinfo
  }
  client_configuration = {
    ca_certificate     = local.machine_secrets.certs.os.cert
    client_certificate = base64encode(tls_locally_signed_cert.admin.cert_pem)
    client_key         = base64encode(tls_private_key.admin.private_key_pem)
  }
}

resource "tls_private_key" "admin" {
  algorithm = "ED25519"
}

resource "tls_cert_request" "admin" {
  private_key_pem = tls_private_key.admin.private_key_pem

  subject {
    organization = "os:admin"
  }
}

# NOTE: Talos writes the os CA key as PKCS#8 under an "ED25519 PRIVATE KEY" header, which the tls provider rejects.
resource "tls_locally_signed_cert" "admin" {
  cert_request_pem      = tls_cert_request.admin.cert_request_pem
  ca_private_key_pem    = replace(base64decode(local.machine_secrets.certs.os.key), "ED25519 PRIVATE KEY", "PRIVATE KEY")
  ca_cert_pem           = base64decode(local.machine_secrets.certs.os.cert)
  validity_period_hours = 8760
  early_renewal_hours   = 720
  allowed_uses          = ["digital_signature", "client_auth"]
}

# NOTE: The threshold is early_renewal_hours plus 360h. At early_renewal_hours the plan replaces the certificate and validity_end_time is unknown, so a threshold there could never warn.
check "admin_certificate_expiry" {
  assert {
    condition     = timecmp(tls_locally_signed_cert.admin.validity_end_time, timeadd(plantimestamp(), "${tls_locally_signed_cert.admin.early_renewal_hours + 360}h")) > 0
    error_message = "The Terraform os:admin certificate expires in under 45 days. The next apply within the last 30 days renews it. After expiry, terragrunt output -raw talosconfig stops working. See the README section Recover from an expired admin certificate."
  }
}
