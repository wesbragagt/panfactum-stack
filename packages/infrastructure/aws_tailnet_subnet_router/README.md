# Tailscale subnet router on AWS

This module runs one `t4g.nano` subnet router in a public subnet. It advertises the private subnets and the VPC resolver so a tailnet client can reach private endpoints such as an internal Kubernetes API load balancer. A router instance and its AZ are single points of failure for VPN access. Set `ha_enabled = true` with subnets in two distinct AZs to run two routers.

The router uses hosted Tailscale, default source NAT, an encrypted 8 GiB root volume and IMDSv2. It selects the ACL tag set in the caller (for example `tag:subnet-router`).

## OAuth secret delivery

The caller passes `tailscale_oauth_client_secret`, read from its SOPS file. The module encrypts it with `aws_kms_ciphertext` under a dedicated KMS key and an encryption context of `router = <name>`. The launch template user data holds only the encrypted value. At boot the router runs `aws kms decrypt` with the same context and exchanges the result for an ephemeral, preauthorized key. The boot script stops with an error if decryption fails or returns an empty value, so a router never enrolls without the secret. The AL2023 AWS CLI v2 reads the base64 encrypted value directly. [aws kms decrypt](https://docs.aws.amazon.com/cli/latest/reference/kms/decrypt.html)

The router role may call `kms:Decrypt` only on that key, and only when `kms:EncryptionContext:router` equals the module name. The module sets `plaintext_wo`, so the plaintext stays out of OpenTofu state. State holds the encrypted value and a SHA-256 hash of the secret, which triggers re-encryption when the secret changes. [AWS provider documentation](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_ciphertext)

The key has a 7 day deletion window and annual rotation.

## Hosted Tailscale prerequisites

- An OAuth client with `auth_keys` and `dns` write scopes for the router tag. Routers decrypt it at boot and exchange it for an ephemeral, preauthorized key. The Tailscale provider also uses it for split DNS. Create it under [Tailscale Trust credentials](https://login.tailscale.com/admin/settings/trust-credentials).
- No other owner for each split DNS suffix, for example `my-cluster.internal`, that the module points at the VPC resolver. Inspect [Tailscale DNS](https://login.tailscale.com/admin/dns) first so the module does not take over an existing owner.
- Pod and service CIDRs are not advertised.

## Split DNS discovery

The module adds a split DNS entry for every Route 53 hosted zone tagged `panfactum.com/split-dns-vpc` with the router's VPC ID. The entry's domain is the zone's `panfactum.com/split-dns-domain` tag. `aws_kube_talos` tags its private API zone this way, so adding or removing a cluster needs only a router plan and apply, with no caller edit. `split_dns_domains` adds manual domains, and a domain in both sets gets one entry.

The plan reads tags through the Resource Groups Tagging API in `us-east-1`, because Route 53 is a global service. That API can return a deleted zone for hours, so the module keeps only zones that `ListHostedZones` still returns. The plan credentials need `tag:GetResources` and `route53:ListHostedZones`. [Tag Editor supported resources](https://docs.aws.amazon.com/ARG/latest/userguide/supported-resources.html) · [aws_route53_zones](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/route53_zones)

## Verify

Routers have no shell access path. The boot script disables and masks the preinstalled AL2023 SSM agent, so no router runs it. Check the Tailscale Machines page for the hostname, tag and approved routes. If VPN access fails, inspect route acceptance on the client, the route to the resolver, the split DNS suffix and route approval. Read a router that never joins with `aws ec2 get-console-output --latest`, then reach the VPC through another router and replace the failed instance.

The launch template ignores new AMIs, so changes reach replacement instances only. Rotate the OAuth secret by updating the SOPS file and applying. The user data changes, so replace the router instance to pick it up. Validate a fresh boot before revoking the old credential.
