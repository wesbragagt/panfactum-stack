# Talos IAM login

Operators sign in to the Kubernetes API with an IAM Identity Center role. `aws_kube_talos` maps the roles to Panfactum groups the way `aws_eks` does, and `kube_policies` gives each group its permissions.

| Part | Owner | What it provides |
|---|---|---|
| API server authentication | `aws_kube_talos` | Role discovery, the issuer lookup and the `KubeAuthenticationConfig` patch. Its one optional input is `extra_principal_arns`. It is always on. |
| RBAC | `kube_policies` | The `pf:admins`, `pf:readers` and `pf:restricted-readers` ClusterRoles and bindings, and a `pf:superusers` binding to `cluster-admin`. |
| Operator metadata | `iam_login` output of `aws_kube_talos` | The public issuer, audience, region, role ARNs and principal ARNs that `scripts/iam_login.py` reads. |

## What Terraform renders

`aws_kube_talos` finds the roles named `AWSReservedSSO_Superuser`, `AWSReservedSSO_Admin`, `AWSReservedSSO_Reader` and `AWSReservedSSO_RestrictedReader` under `/aws-reserved/sso.amazonaws.com/`, using the same regexes as `aws_eks`. It reads the account issuer from outbound identity federation and sets the audience to the cluster name. It renders one `KubeAuthenticationConfig` document into `control_plane_patches`, so both the EC2 user data and the runtime machine configuration carry it.

Kubernetes verifies the token signature and expiration against AWS discovery and JWKS. The patch then requires the token `sub` claim to equal the STS `principal_id` claim and to be one of the discovered role ARNs, the account root ARN or an `extra_principal_arns` ARN. The Kubernetes username is `aws:` followed by that ARN, so for a role it identifies the role and not the individual Identity Center user. The groups expression maps every one of these ARNs to its group. A role that is not discovered, such as BillingAdmin, has no mapping and Kubernetes rejects its token. Anonymous access stays limited to `/livez`, `/readyz` and `/healthz`.

A role ARN that matches two of the four regexes fails the plan with a duplicate key instead of receiving one of the groups. The same happens when the root ARN or a discovered role ARN is also listed in `extra_principal_arns`. An extra ARN listed in two groups fails validation.

## Roles

| Role | Kubernetes group | Permissions |
|---|---|---|
| Superuser | `pf:superusers` | Full cluster admin through the built-in `cluster-admin` ClusterRole, the same access EKS gives through AmazonEKSClusterAdminPolicy. |
| Account root user with static keys | `pf:superusers` | Full cluster admin through `cluster-admin`, as on EKS. The root ARN is listed in `principal_arns` in the `iam_login` output. |
| Admin | `pf:admins` | Read and write the Panfactum resource inventory, including Secrets, `pods/exec` and `pods/attach`. Read-only access to RBAC, admission, API service, flow control, CRD and Kyverno cluster policy resources. |
| Reader | `pf:readers` | Get, list and watch the Panfactum resource inventory, except Secrets, plus pod logs and metrics. |
| RestrictedReader | `pf:restricted-readers` | The same reads as Reader. |
| BillingAdmin | No mapping | Kubernetes rejects the token. |

## Extra IAM principals

`extra_principal_arns` grants a group to IAM users or roles outside Identity Center. It takes the same four groups as `aws_eks`, each a list of ARNs: `superusers`, `admins`, `readers` and `restricted_readers`.

```hcl
extra_principal_arns = {
  readers = ["arn:aws:iam::<account_id>:user/operator-reader"]
}
```

Each IAM user needs an identity policy that allows `sts:GetWebIdentityToken` for the cluster audience and the `<cluster>/talos-pki` audience. Without it, `iam_login.py` cannot request a token for the user. AWS sets the token `sub` claim to the requesting user ARN by default, which is the value the patch requires. This policy limits the token to the cluster audience, the PKI audience `<cluster_name>/talos-pki`, the 300-second lifetime and the RS256 algorithm that the helpers request.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "sts:GetWebIdentityToken",
      "Resource": "*",
      "Condition": {
        "ForAllValues:StringEquals": { "sts:IdentityTokenAudience": ["<cluster_name>", "<cluster_name>/talos-pki"] },
        "Null": { "sts:IdentityTokenAudience": "false" },
        "NumericLessThanEquals": { "sts:DurationSeconds": 300 },
        "StringEquals": { "sts:SigningAlgorithm": "RS256" }
      }
    }
  ]
}
```

The `Null` condition is required because `ForAllValues:StringEquals` is also true when the key is absent. The AWS reference is [Controlling access with IAM policies](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_outbound_policies.html).

## Enable on a cluster

1. Enable outbound identity federation in the AWS account, and assign the four permission sets in it. The module reads roles at plan time, so a role created or recreated later needs another apply. The planning identity needs `iam:GetOutboundWebIdentityFederationInfo`.
2. Plan `aws_kube_talos` in a new tmux window, then apply it. For four roles the patch adds about 1.5 KB to the user data, and each further role ARN adds about 230 bytes. The rendered EC2 user data must stay within 16,384 bytes. Talos updates the machine configuration in place, so wait for `/readyz` after the API server reload.
3. Apply `kube_policies` with the Talos admin kubeconfig. Until it applies, tokens authenticate but no group has permissions.
4. Export the operator metadata from the module directory. It holds only public values.

   ```sh
   tofu output -json iam_login > operator.json
   ```

   A role with no matching IAM role is `null` in the file, and `iam_login.py` rejects it. If several IAM roles match one role set, the output holds the first ARN in sort order. `principal_arns` holds the account root ARN and every `extra_principal_arns` ARN, sorted.
5. Export `cluster_ca_data` and distribute it with `operator.json`. Keep the state and the admin kubeconfig restricted to recovery operators. Protect access to the controller's EC2 user data because it contains the machine PKI.

After an Identity Center role is recreated with a new ARN, apply `aws_kube_talos` again and export `operator.json` again.

A cluster that used the earlier manual flow must remove its hand-written `KubeAuthenticationConfig` from `control_plane_config_patches` before this apply. It should also delete the ClusterRoles and bindings that the removed `rbac` command created.

## Operator login

Use an AWS CLI that supports STS `get-web-identity-token` (2.33 or later). The kubeconfig helper checks the issuer, audience and caller before returning the five-minute credential. The caller must be an approved Identity Center role or an ARN listed in `principal_arns`. An extra IAM role caller matches the role name in the same account.

### Through the VPN

The API server is reachable directly, so the kubeconfig uses the cluster URL. `--server` takes any HTTPS URL with a hostname, and the port may be omitted. It rejects credentials, paths other than `/`, queries and fragments. The CA data still pins the server.

```sh
scripts="$PWD/forks/panfactum/packages/infrastructure/aws_kube_talos/scripts"
python3 "$scripts/iam_login.py" kubeconfig --config "$operator_metadata" \
  --profile "$operator_profile" --aws-cli "$aws_cli" --server "$cluster_url" \
  --ca-data "$cluster_ca_data" > "$operator_kubeconfig"
kubectl --kubeconfig "$operator_kubeconfig" auth whoami
```

### Generated context

`pf-update-kube-talos` can make this login the project kubeconfig's `<cluster>` context, and keep the Talos admin certificate as `<cluster>-breakglass`. Set `iam_profile` on the cluster's entry in the gitignored `.kube/config.talos.user.yaml`. The value is the AWS profile of the Identity Center role, IAM user or root user to sign in as. It is separate from `aws_profile`, which the `<cluster>-breakglass` context uses.

```yaml
clusters:
  - name: my-cluster
    aws_profile: my-admin-profile
    iam_profile: my-iam-profile
```

```sh
pf-update-kube-talos --build
kubectl --context my-cluster auth whoami
```

`build` copies the module's `iam_login` output into the cluster's entry in `.kube/cluster_info.talos`. `merge` writes that metadata to `.kube/<cluster>.iam.json`, only when its contents change, and writes the `<cluster>` context with the module's `kube_api_server` and `ca_data`. Its user runs `iam_login.py credential` with `--profile <iam_profile>` and `--aws-cli aws`, so it needs no Talos certificate. The Talos admin certificate user moves to `<cluster>-breakglass`. `merge` removes any stale `<cluster>-iam` context and moves a current context that pointed to it to `<cluster>`.

Only the `vpn` transport is supported. For `bootstrap_public`, `merge` prints a message and keeps the certificate `<cluster>` context. It does the same, with a message, when `cluster_info.talos` has no `iam_login` entry for the cluster. Neither case creates a `<cluster>-breakglass` context, and `merge` removes a stale one. Run `pf-update-kube-talos --build` after the module applies with the output.

For a `vpn` cluster, `iam_profile` also makes the Terragrunt Kubernetes, kubectl and Helm providers use the IAM `<cluster>` context. `cluster-access.py --direct-provider-config` checks that the `<cluster>` context runs IAM login, and it fails with a message to run `pf-bootstrap-talos merge` when the context is missing or stale. Remove the `iam_profile` line to switch `<cluster>` and the providers back to the Talos admin certificate.

## Bootstrap and recovery

IAM login cannot bootstrap itself. Until `kube_policies` is applied, and whenever IAM login is unavailable, use the Talos admin certificate. This covers the first `kube_policies` apply, an AWS outage, and a role recreated before the module applies its new ARN.

Use a Superuser profile and the protected Talos credential source over the
VPN. Pass the controller's private IP as the Talos endpoint. The helper mints a 1h `os:admin` certificate from the source and does not return the source file.

```sh
talosconfig=$(python3 "$scripts/cluster_access.py" --talos-config \
  --cluster "$cluster_name" --profile "$superuser_profile" --region us-east-2 \
  --source-talosconfig "$admin_talosconfig" --talos-endpoint "$controller_ip" \
  --role os:admin)
talosctl --talosconfig "$talosconfig" kubeconfig --merge=false "$admin_kubeconfig"
```

## Talos reader certificate from Kubernetes

The module grants Talos API access through Kubernetes RBAC. The controller runtime config renders one `KubeTalosAPIAccessConfig` document, because Talos accepts an unnamed document only once. It allows the roles `os:etcd:backup`, `os:operator` and `os:reader` in the namespaces `kube-system` and `talos-operator-access`. Any listed namespace may request any listed role.

Inline manifests create the namespace `talos-operator-access` and the `talos.dev/v1alpha1` ServiceAccount `operator-reader` with `roles: [os:reader]`. Talos writes a talosconfig to the Secret `operator-reader` under the key `config`. Its certificate has the subject `O=os:reader`, is valid for 6h, and Talos renews it within 1h of expiry.

Every `pf:*` group can read Secrets, so every IAM login role can read this talosconfig. Only `pf:superusers` can create or change `talos.dev` ServiceAccounts, because `talos.dev` is not in `kube_policies/resources.txt`.

The talosconfig endpoint is `talos.default`, which resolves only inside the cluster. From a workstation on the VPN, pass the controller's private IP and the file explicitly. The repository `talosctl` wrapper ignores `TALOSCONFIG`.

```sh
(umask 077; kubectl -n talos-operator-access get secret operator-reader -o jsonpath='{.data.config}' | base64 -d > "$reader_talosconfig")
talosctl --talosconfig "$reader_talosconfig" -e "$controller_ip" -n "$controller_ip" version
```

### Fetching the reader talosconfig

`cluster_access.py --talos-config --role os:reader` reads the Secret through the kubectl context named by `--cluster`, which is the IAM `<cluster>` context. It rewrites the endpoints and node to the private controller IP, because the embedded `talos.default` endpoint resolves only in the cluster. It prints the path of a 0600 file. `pf-bootstrap-talos talosconfig --role os:reader` does the same.

`--talos-source mint` forces a local `os:reader` mint instead (a cluster with `talos_pki` metadata defaults to `pki`, see below), which needs Terraform state access and works while Kubernetes is down. A cluster without an IAM context must pass it. `os:operator` and `os:admin` always mint, and `--talos-source rbac` with them is a parser error.

If the Secret read fails, the helper exits non-zero and names `--talos-source mint`. It does not fall back, so the credential type never changes silently. `.claude/skills/cluster-health/check.py` passes `--talos-source mint` for this reason.

```sh
pf-bootstrap-talos talosconfig --role os:reader
pf-bootstrap-talos talosconfig --role os:reader --talos-source mint
```

### Fetching a talosconfig signed by the PKI

`--talos-source pki` works for all three roles. The helper gets an STS web identity token the way `iam_login.py credential` does, but for `iam_login.pki_audience` (`<cluster_name>/talos-pki`), and logs in at `/v1/auth/<auth_path>/login` with the role `os-reader`, `os-operator` or `os-admin`. It generates an Ed25519 key with `talosctl gen key`, builds an Ed25519 CSR whose CN is the principal ARN from the token `sub` claim (assembled in Python and signed with `openssl pkeyutl`, because `openssl req` caps a CN at 64 characters) and posts only the CSR to `/v1/<sign_mount>/sign/<role>`. The `vault_talos_pki` role signs only the CN templated from the caller's JWT entity alias, so another CN is refused with HTTP 400, and the OpenBao audit device `to-stdout` logs each sign request. The key stays in a temporary directory under the state dir, and the engine client token is never written to disk. The `vault_talos_pki` login roles accept only the PKI audience and the Kubernetes API accepts only the cluster audience, so a token that reaches the engine, or a proxy in front of it, cannot authenticate to Kubernetes. The talosconfig `ca` is `talos_ca_certificate` and `crt` is the signed certificate plus the returned `ca_chain`.

The helper reads the engine from `talos_pki` (`address`, `auth_path`, `sign_mount`) in `cluster_info.talos`, and the AWS profile from `iam_profile` in `config.talos.user.yaml`. `vault_talos_pki` depends on `aws_kube_talos`, so `pf-bootstrap-talos build` cannot read its outputs. It copies an existing `talos_pki` entry into the rebuilt cluster entry and the entry is otherwise maintained by hand.

A denied login or signature, an unreachable engine or missing metadata exits non-zero and names `--talos-source mint`. The helper does not fall back.

The default source is `pki` for every role when the cluster entry in `cluster_info.talos` has a `talos_pki` block. Without that block the defaults are `rbac` for `os:reader` and `mint` for the other roles. The `talosctl` wrapper passes `--role` only when `PF_TALOS_ROLE` is set. Without a role, `pki` tries `os:admin`, `os:operator` and `os:reader` in order, uses the first login the engine accepts, and reuses the cached talosconfig until its certificate expires; other sources default to `os:operator`. A principal can sign only its mapped role: an explicit different role fails at login with HTTP 400 or at signing with 403, and the helper exits 1.

Controllers trust the PKI only when the caller sets `accepted_client_cas` to the PKI CA PEM. `environments/homelab/us-east-2/aws_kube_talos` reads the public PEM from `talos-client-ca.pem` with `file()`, because `vault_talos_pki` depends on this module. Talos applies `machine.acceptedCAs` without a reboot. To stop trusting the PKI, remove the PEM from `accepted_client_cas` and apply. Issued certificates then stop working at the controller. The Terraform-issued `os:admin` certificate is unaffected.

Break-glass without the PKI or Kubernetes: `--talos-source mint --role os:admin`, or `terragrunt output -raw talosconfig` from the caller directory.

```sh
pf-bootstrap-talos talosconfig --role os:reader --talos-source pki
```
