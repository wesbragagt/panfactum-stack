variable "name" {
  description = "Prefix for AWS resources and Tailscale hostnames."
  type        = string
  default     = "tailscale-subnet-router"
}

variable "vpc_id" {
  description = "VPC the routers run in."
  type        = string
}

variable "subnets" {
  description = "Names (tag Name) of subnets for routers, each in a different AZ. The first is used alone; HA uses the first two. Subnets must assign routable public IPs or have a NAT route."
  type        = list(string)
  default     = ["PUBLIC_A", "PUBLIC_B"]
}

variable "ha_enabled" {
  description = "Run two routers advertising the same routes. The first two subnets must be in distinct availability zones."
  type        = bool
  default     = false
}

variable "public_ip_enabled" {
  description = "Give routers a public IPv4 so peers connect directly over UDP 41641 instead of relaying through DERP."
  type        = bool
  default     = true
}

variable "instance_type" {
  description = "arm64 EC2 instance type for the routers."
  type        = string
  default     = "t4g.nano"
}

variable "advertised_routes" {
  description = "CIDRs the routers advertise to the tailnet. The VPC resolver /32 is added when any split DNS domain is set or discovered."
  type        = list(string)
}

variable "split_dns_domains" {
  description = "Extra domains that tailnet clients resolve through the VPC resolver. The module also adds every Route 53 zone tagged panfactum.com/split-dns-vpc with this VPC ID, using its panfactum.com/split-dns-domain tag; aws_kube_talos tags its private API zone this way."
  type        = list(string)
  default     = []
}

variable "tailscale_tag" {
  description = "Tag the routers advertise. The OAuth client must own it, and tailnet autoApprovers should approve the routes for it."
  type        = string
  default     = "tag:aws-subnet-router"
}

variable "tailscale_oauth_client_secret" {
  description = "OAuth client secret (tskey-client-...) with the auth_keys scope. The module encrypts it with a per-router KMS key and routers decrypt it at boot to mint their own ephemeral keys."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = length(trimspace(var.tailscale_oauth_client_secret)) > 0
    error_message = "The OAuth client secret must not be empty."
  }
}
