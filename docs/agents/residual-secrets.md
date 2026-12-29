# Residual secrets

A **Stack** holds **Secret references** (ADR-0046). A **Residual secret** is a
Secret value that stays in a Stack state because no reference form exists
for it yet. OpenTofu encrypts every state, so a Residual secret is readable
only by admins, CI and the claude-agent apply role.

This file is the list. `scripts/check-state-secrets.py` fails on four shapes
that put a value in state, unless the address is in the `lint-allow` block at
the end. `homelab work land` runs it before every push (`.land-always`), and
`.github/workflows/lint-state-secrets.yml` runs it again after the push:

- a `data "vault_kv_secret_v2"` or `data "vault_generic_secret"` (it saves the whole Vault path);
- a `kubernetes_secret` or `kubernetes_secret_v1` with `data`, `string_data` or `binary_data`;
- a `resource "random_password"` (an `ephemeral` one is fine);
- a `helm_release` with `set_sensitive`.

Other shapes in the table (provider-returned secrets, service-account token
Secrets, `random_id`/`random_string`) are not linted. They are listed so
that a state scan has a complete answer.

To add a Residual secret: add a table row with the reason and what would
remove it, and, when the lint catches it, a `lint-allow` line
`<dir>:<address>`. To remove one: change the stack, apply, delete both.

Verified on 2026-12-07: all 184 stacks planned with no change beyond their
known drift, and a scan of all 208 states (202 Tier-1 rows, 6 Tier-0)
matched Vault KV values by hash and substring, in memory. Every match is a
row below or one of the non-secret matches at the end.

## Provider-returned secrets

The provider computes the value or keeps it in state on every read, so no
reference form exists.

| Stack | Address | Why it stays | What would remove it |
|---|---|---|---|
| cloud, tv, datenight, infra-map, real-estate-crawler, reels, tasks, wealth, wifi | `module.*.authentik_provider_oauth2.this` (`module.console` in cloud) | authentik provider 2026.8.0 keeps `client_secret` in state and has no write-only form | a `client_secret_wo` in the authentik provider |
| authentik | `authentik_provider_oauth2.cloud_apps` | same | same |
| glitchtip | `authentik_provider_oauth2.glitchtip`, `data.vault_kv_secret_v2.oidc` | same; the read is the one-key path `generated/glitchtip/oidc` | same |
| langfuse | `authentik_provider_oauth2.langfuse`, `data.vault_kv_secret_v2.oidc` | same; the read is the one-key path `generated/langfuse/oidc` | same |
| bambuddy | `authentik_provider_oauth2.bambuddy`, `data.vault_kv_secret_v2.oidc_client_secret` | same; the path holds only this key | same |
| wardrobe | `authentik_provider_oauth2.wardrobe["wardrobe"]`, `authentik_provider_oauth2.wardrobe["wardrobe-mobile"]`, `data.vault_kv_secret_v2.oidc_client_secret` | same; the read is the one-key path `generated/wardrobe/oidc`. `wardrobe-mobile` is a public PKCE client, but Authentik still returns a computed `client_secret` | same as the first row |
| nextcloud | `authentik_provider_oauth2.nextcloud`, `data.vault_kv_secret_v2.oidc_client_secret` | same; the read is the one-key path `generated/nextcloud/oidc` | same |
| homebox | `authentik_provider_oauth2.homebox`, `data.vault_kv_secret_v2.homebox` | same; the whole-path read also brings `api_key_pepper` | an admin moves `oidc_client_secret` to its own Vault path |
| k8s-dashboard | `authentik_provider_oauth2.k8s_dashboard`, `data.vault_kv_secret_v2.k8s_dashboard` | same; the path holds only the 3 oauth2-proxy keys | same as the first row |
| tripit | `authentik_provider_oauth2.tripit_app` | public PKCE client, but Authentik still returns a computed `client_secret` | same as the first row |
| rbac | `authentik_provider_oauth2` (kubernetes, kubernetes_agent) | same | same as the first row |
| tv | `cloudflare_api_token.tv_analytics` | Cloudflare returns the token value | none: the token exists only as this resource |
| tatkovagradina | `module.app.authentik_provider_oauth2.this`, `authentik_provider_oauth2.listmonk` | same as the first row | same as the first row |
| tatkovagradina | `cloudflare_api_token.shop_analytics`, `cloudflare_api_token.shop_purge`, `random_bytes.com_tunnel_secret`, `cloudflare_zero_trust_tunnel_cloudflared.com`, `data.cloudflare_zero_trust_tunnel_cloudflared_token.com` | Cloudflare returns the two tokens and the tunnel token; the tunnel secret is a `random_bytes`. The pods get them from `secret/generated/tatkovagradina/{cloudflare-analytics,edge-purge,tunnel}` through ExternalSecrets | none: the tokens exist only as these resources |
| cnpg | `module.cnpg.tls_private_key.barman_cloud[*]`, `module.cnpg.tls_self_signed_cert.barman_cloud[*]`, `module.cnpg.kubernetes_secret_v1.barman_cloud_tls[*]` | the Barman Cloud plugin's mTLS keys (`barman-cloud-server-tls`, `barman-cloud-client-tls`). `tls_self_signed_cert` takes the key only in a normal argument, so the key is in the state in any case. The stack is Tier 0 and applies before `vault` and `external-secrets` (its only dependency is `infra`), so no ExternalSecret can make the Secrets | cert-manager, with the chart's own certificate objects |
| cloudflared | `cloudflare_api_token.ha_fleet` | same; the token of the ha-fleet stack's first Cloudflare connection | same |
| technitium | `cloudflare_api_token.internal_view` | same; the read-only token of internal-view-sync | same |
| ha-fleet | `random_bytes.tunnel_secret`, `data.cloudflare_zero_trust_tunnel_cloudflared_token.site`, `cloudflare_zero_trust_tunnel_cloudflared.site`, `tls_private_key.deploy` | each tunnel's secret and token, and the box's deploy key, which the site secret carries | none while the box gets them from the site secret |
| turnstile-gate | `cloudflare_turnstile_widget.forgejo_gate`, `kubernetes_secret.gate` | Cloudflare returns the widget secret; the Secret holds only that key | none while the widget is in Terraform |
| forgejo | `cloudflare_turnstile_widget.forgejo_signup`, `kubernetes_secret.forgejo_turnstile` | same | same |
| forgejo-acl | `forgejo_repository_webhook.fixer[*]` (11), `data.vault_kv_secret_v2.claude_agent_service` | svalabs/forgejo 1.7.0 `config` is a plain map; the read saves all 12 keys of the path | move `fixer_webhook_secret` to its own path (needs a ci policy grant or an admin write) and point the claude-agent-service ExternalSecret at it |
| ci-route | `restapi_object.forgejo_push_hook`, `module.webhook_secret` | the Forgejo system webhook's HMAC secret: restapi keeps the object's whole body in the state, so the secret is there however it is read; `kv_field` reads only that field of `secret/ci-route` | a Forgejo provider with a system-webhook resource and a write-only secret argument |
| backup-mx | `oci_core_instance.mx2` user_data, `module.vault_field[*]` (10) | OCI returns the 12.9 KB cloud-init with WireGuard, headscale, xray, reality and dnstt secrets on every read | none while cloud-init carries them; `kv_field` keeps the reads to these fields |
| cold-start-controller | `proxmox_user_token.controller`, `kubernetes_secret_v1.proxmox` | bpg returns the PVE API token value only when it creates the token and keeps it in state; the Secret `cold-start-proxmox` copies it for the controller | none while the token is a Terraform resource; a token minted outside Terraform into Vault, then an ExternalSecret |

## Values that must be literal in a resource argument

| Stack | Address | Why it stays | What would remove it |
|---|---|---|---|
| ac | `data.vault_kv_secret_v2.ac_gateway`, `kubernetes_manifest.ac_gateway_secret_header` | Traefik `customRequestHeaders` takes a literal; a `kubernetes_manifest` has no write-only argument | ESO generic targets (`--unsafe-allow-generic-targets` and RBAC for `traefik.io` Middlewares in the external-secrets stack) render the Middleware |
| frigate | `data.vault_kv_secret_v2.frigate`, `kubernetes_manifest.proxy_secret`, `lan_role`, `london_role` | same; the whole-path read also brings `ha_london_htpasswd` and `ha_london_password` | same, or an admin moves `proxy_auth_secret` to its own path |
| notify | `random_password.ingress_proof`, `kubernetes_secret.ingress_proof` | same Traefik header limit | same |
| tv | `random_password.ingress_proof`, `kubernetes_secret.ingress_proof`, the `kubernetes_manifest` using it | same | same |
| terminal | `data.vault_kv_secret_v2.terminal_lobby`, `kubernetes_manifest.tl_proxy_secret` | same; the read also saves the 7 other keys of `secret/terminal-lobby` | an admin moves `proxy_secret` to `secret/terminal-lobby/proxy` and the two reads in `playbooks/devvm.yml` follow |
| browser-bridge | `data.vault_kv_secret_v2.browser_bridge`, `kubernetes_manifest.ingress_secret_header` | same; the read also saves `crx_signing_key` and `provision_token` | an admin moves `ingress_secret` to its own path |
| agentmd | `data.vault_kv_secret_v2.agentmd`, `kubernetes_manifest.proxy_secret["wizard"]` | same; the path holds only the header values | ESO generic targets, as for ac |
| authentik | `data.vault_kv_secret_v2.terraform_inputs`, `data.http.authentik_applications`, `data.http.authentik_policy_bindings`, `data.http.turnstile_widget(s)`, `authentik_source_oauth.google`, `authentik_property_mapping_notification.tv_access_changed_headers`, `authentik_property_mapping_notification.notify_apprise_auth`, `data.kubernetes_secret.apprise_admin`, `module.authentik.kubernetes_config_map.pgbouncer_config`, `module.authentik.kubernetes_deployment.pgbouncer`, `module.authentik_postgres_password`, `module.cloudflare_api_key` | provider arguments and data sources that need the value at plan time; property mapping expressions and the pgbouncer config are plain arguments with no `existingSecret` | write-only arguments in the authentik and http providers; a pgbouncer image that reads its password from a mounted Secret |
| authentik | `random_password.wrongmove_persona` (21), `authentik_user.wrongmove_persona` (21) | `authentik_user.password` is a plain argument | a `password_wo` in the authentik provider |
| actualbudget | `module.{viktor,anca,emo}.random_string.api-key`, and the bank-sync CronJob and http-api Deployment that carry it | `random_string` has no ephemeral form, and the value is written as a literal into the script and env | `modules/vault/generated_secret` plus `secret_key_ref` in both consumers |
| servarr | `module.aiostreams.random_id.secret_key` and the `SECRET_KEY` env, `random_id.download_row_token` + `kubernetes_secret.download_row`, `random_id.p2p_row_token` + `kubernetes_secret.p2p_row`, `random_id.catalog_marks_token` + `kubernetes_secret.catalog_marks` | `random_id` has no ephemeral form; a new value breaks every installed addon URL | none without breaking installed addons |
| technitium | `module.technitium.random_id.external_dns_tsig`, `kubernetes_secret_v1.external_dns_tsig` | `random_id` has no ephemeral form; the Secrets copy the same value | `generated_secret` with a seed from the `random_id`, then ExternalSecrets |
| wealthfolio | `random_string.random` | `random_string` has no ephemeral form | `generated_secret` seeded from the current value |
| speedtest | `random_id.secret_key` | `random_id` has no ephemeral form | same |
| monitoring | `module.monitoring.helm_release.prometheus` (`metrics_path` of 7 tuya jobs) | not a stored secret: the tuya-bridge `SERVICE_API_KEY` equals a device id that is public in `prometheus_chart_values.tpl` | rotate `secret/tuya-bridge#service_secret` to a random value |
| ha-fleet | `random_password.admin`, `admin_totp`, `installer`, `installer_totp`, `console`, `backup_key`, `reset_token`, `vault_kv_secret_v2.site`, `vault_kv_secret_v2.login` | the stack rewrites `secret/ha-fleet/<slug>` and `secret/ha-fleet-login/<slug>` whenever a tunnel changes (rotate, move), and an ephemeral password would get a new value on each rewrite while the box keeps the old one. A new `backup_key` would also leave the Site's older backups unreadable | the box's logins written once to their own path, and the two secrets copying them with an ephemeral read |
| ha-fleet | `data.vault_kv_secret_v2.backups` | `master` derives each Site's store password, which goes into the same two secrets as a normal argument. The read also saves `url` and `admin_password` of `secret/ha-fleet-backups`. The fleet manager worker applies this stack as `ha-fleet-ops`, which may not write `secret/generated/`, so the one-key copy of `stacks/authentik/terraform-inputs.tf` does not fit without a policy change | the row above; the store password then comes from an ephemeral read |
| tatkovagradina | `cloudflare_workers_script.payout_email`, `data.vault_kv_secret_v2.payout_email` | the Worker's `secret_text` bindings are normal arguments. The read is the two-key copy `secret/generated/tatkovagradina/payout-email`, made from `secret/ivanpetrov/tatkovagradina/app` | a write-only binding argument in the cloudflare provider |
| dbaas | `module.dbaas.module.ingress-pgadmin.kubectl_manifest.sablier` | the kubectl provider marks every `yaml_body` sensitive; the Middleware holds no secret | none needed |
| k8s-flatcar-workers | `random_password.token_secret`, `terraform_data.bootstrap_token`, `data.ct_config.worker`, `proxmox_virtual_environment_file.ignition` | the kubeadm bootstrap token of each worker build goes into the Ignition user-data, a normal argument of the snippet file. It expires 24 h after the build | a join that does not carry its credential in the user-data, such as the node fetching a one-time token at first boot |

## Values that Kubernetes or an app writes

| Stack | Address | Why it stays | What would remove it |
|---|---|---|---|
| k8s-dashboard | `kubernetes_secret.dashboard_admin_token`, `kubernetes_secret.kubernetes-dashboard-viewonly-token` | service-account token Secrets: the cluster fills in the token and the provider reads it back; ESO cannot create one | short-lived tokens (`TokenRequest`) instead of Secret tokens |
| k8s-dashboard | `kubernetes_secret.dashboard_injector_conf`, `data.kubernetes_secret.owner_token[*]` | the nginx map is built from those tokens | same |
| rbac | `module.rbac.kubernetes_secret.dashboard_owner_token[*]` | service-account token Secrets | same |
| proxmox-csi | `module.proxmox-csi.kubernetes_secret.pve_snapshot_admin_token` | same | same |
| chrome-service | `kubernetes_secret.emo_browser_token` | same | same |
| ecovacs-video-proxy | `kubernetes_secret.camera_switch_token` | same | same |
| orchestrator-sandbox | `kubernetes_secret_v1.scion_broker_token` | same | same |
| health | `kubernetes_secret_v1.whoop_cycle_to_ha_session` | the whoop-cycle-to-ha CronJob writes `refresh_token`; Terraform creates it empty with `ignore_changes = [data]`, but refresh saves the live value | the CronJob creates the Secret and Terraform stops owning it |
| woodpecker | `kubernetes_secret.git_crypt_key` | the infra git-crypt key is in Vault only at `secret/recovery/infra-git-crypt`, which `eso-reader` is denied by design | Viktor's decision: a dedicated SecretStore and a Vault role that reads only that path |
| claude-agent-service | `kubernetes_secret.git_crypt_key` | same | same |
| ha-fleet-manager | `kubernetes_secret.git_crypt_key` | same; the worker unlocks its infra clone with it | same |

## Matches that are not secret values

The scan matches every Vault string of 10 or more characters that is not a name, host, email or URL. These matched
and hold no secret:

- devvm `data.vault_kv_secret_v2.authorized_keys`: SSH public keys for cloud-init.
- vault and external-secrets `module.k8s_users.data.external.field`, and the vault resources built from it: names, roles and namespaces from `k8s_users`.
- headscale `kubernetes_config_map.headscale_acl`: ACL rules that are also in `secret/platform#headscale_acl`.
- shadowsocks `kubernetes_deployment.shadowsocks`: the cipher name.
- wireguard `kubernetes_manifest.wg_0_key`: the server public key, inside an ESO template.
- monitoring `helm_release.prometheus` and wealthfolio `kubernetes_deployment.wealthfolio`: an IMAP folder name.
- data sources that return an Authentik user, and backup-mx OCI resources: a display name and the OCI tenancy OCID.
- uptime-kuma `module.uptime-kuma.module.pg_probe.vault_kv_secret_v2.this` and the vault stack's `*_wo` resources: schema-sensitive attributes with null values.

## Lint allowlist

One `<dir>:<address>` per line, read by `scripts/check-state-secrets.py`.
`<dir>` is the folder of the `.tf` file (a module's own folder for a module).

```lint-allow
stacks/ac:data.vault_kv_secret_v2.ac_gateway
stacks/agentmd:data.vault_kv_secret_v2.agentmd
stacks/authentik:data.vault_kv_secret_v2.terraform_inputs
stacks/authentik:random_password.wrongmove_persona
stacks/bambuddy:data.vault_kv_secret_v2.oidc_client_secret
stacks/browser-bridge:data.vault_kv_secret_v2.browser_bridge
stacks/claude-agent-service:kubernetes_secret.git_crypt_key
stacks/cold-start-controller:kubernetes_secret_v1.proxmox
stacks/cnpg/modules/cnpg:kubernetes_secret_v1.barman_cloud_tls
stacks/devvm:data.vault_kv_secret_v2.authorized_keys
stacks/forgejo-acl:data.vault_kv_secret_v2.claude_agent_service
stacks/forgejo:kubernetes_secret.forgejo_turnstile
stacks/frigate:data.vault_kv_secret_v2.frigate
stacks/glitchtip:data.vault_kv_secret_v2.oidc
stacks/ha-fleet-manager:kubernetes_secret.git_crypt_key
stacks/ha-fleet:data.vault_kv_secret_v2.backups
stacks/ha-fleet:random_password.admin
stacks/ha-fleet:random_password.admin_totp
stacks/ha-fleet:random_password.backup_key
stacks/ha-fleet:random_password.console
stacks/ha-fleet:random_password.installer
stacks/ha-fleet:random_password.installer_totp
stacks/ha-fleet:random_password.reset_token
stacks/health:kubernetes_secret_v1.whoop_cycle_to_ha_session
stacks/homebox:data.vault_kv_secret_v2.homebox
stacks/k8s-dashboard:data.vault_kv_secret_v2.k8s_dashboard
stacks/k8s-dashboard:kubernetes_secret.dashboard_injector_conf
stacks/k8s-flatcar-workers:random_password.token_secret
stacks/langfuse:data.vault_kv_secret_v2.oidc
stacks/nextcloud:data.vault_kv_secret_v2.oidc_client_secret
stacks/notify:kubernetes_secret.ingress_proof
stacks/notify:random_password.ingress_proof
stacks/servarr/aiostreams:kubernetes_secret.catalog_marks
stacks/servarr/aiostreams:kubernetes_secret.download_row
stacks/servarr/aiostreams:kubernetes_secret.p2p_row
stacks/tatkovagradina:data.vault_kv_secret_v2.payout_email
stacks/technitium/modules/technitium:kubernetes_secret_v1.external_dns_tsig
stacks/terminal:data.vault_kv_secret_v2.terminal_lobby
stacks/turnstile-gate:kubernetes_secret.gate
stacks/tv:kubernetes_secret.ingress_proof
stacks/tv:random_password.ingress_proof
stacks/wardrobe:data.vault_kv_secret_v2.oidc_client_secret
stacks/woodpecker:kubernetes_secret.git_crypt_key
```
