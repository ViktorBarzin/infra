# Security Incident Response

What to do when a wave-1 security alert fires. Each alert links to a Loki query for investigation and concrete remediation steps.

**Status: planned, not yet implemented.** Beads epic: `code-8ywc`. This runbook is the response playbook for when wave 1 ships.

## General workflow

1. **Acknowledge in Alertmanager.** Silence only after triage starts.
2. **Pull context from Loki** (queries below). Get the actor, source IP, timestamp.
3. **Decide: real or false-positive?** Use the "false-positive cases" notes below.
4. **If real:** revoke credentials (Vault token revoke, K8s SA token rotate, SSH key remove, OIDC session invalidate), then post-mortem.
5. **If false-positive:** tune the alert (extend allowlist, refine LogQL query).

## Allowlist CIDRs

All source-IP-based alerts (K2, K9, V7, S1) reference this list. It is **inlined as a regex** in each rule's `expr` in `stacks/monitoring/modules/monitoring/loki.tf` (there is no shared `security_source_ip_allowlist` variable — update every rule when the list changes).

- `10.0.20.0/22` — VLAN 20 (cluster + main LAN)
- `10.0.10.0/24` — VLAN 10 (devvm) — **K2/K9 only** (added 2026-07-06; devvm uses SA-token kubeconfigs, e.g. chrome-service port-forward). Add to V7/S1 if devvm Vault-OIDC / PVE-ssh becomes normal.
- `192.168.1.0/24` — Proxmox + Sofia LAN
- K8s pod CIDR `10.10.0.0/16`
- K8s service CIDR `10.96.0.0/12`
- Headscale tailnet `100.64.0.0/10`

**Anything outside = alert.** No public-IP exceptions.

## Viktor's identity

`me@viktorbarzin.me` is the ONLY allowlisted human identity. NOT `viktor@viktorbarzin.me`. NOT `emo@viktorbarzin.me`. emo's identity scheme is separate and must be added explicitly if/when needed.

---

## K-alerts (K8s API audit)

### K2 — ServiceAccount token used from outside cluster

**Meaning:** A K8s ServiceAccount token authenticated a request whose `sourceIPs[0]` is not in the pod CIDR or trusted LAN. Stolen SA token used externally.

```logql
{job="kubernetes-audit"} | json user_username="user.username", sourceIPs_0="sourceIPs[0]" | user_username =~ "system:serviceaccount:.*" | sourceIPs_0 != "" | sourceIPs_0 !~ "192\\.168\\.8\\.20$|10\\.0\\.2[0-3]\\..*|192\\.168\\.1\\..*|10\\.0\\.10\\..*|10\\.10\\..*|10\\.(9[6-9]|1[01][0-9]|111)\\..*|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\..*"
```

> **Exempt pair (2026-11-10, address changed 2026-11-22):** the rule also drops `system:serviceaccount:ecovacs-video-proxy:camera-switch` from `192.168.8.103` (`| user_username != "..." or sourceIPs_0 != "192.168.8.103"`), ha-london's own address. London LAN traffic reaches the Kubernetes VLAN without NAT since 2026-11-22; before that it arrived as the Flint's WireGuard address 10.3.2.6. `192.168.8.20` is the Dell worker node (ADR-0045), whose pods reach the API from the node IP. That is HA London switching the Yiko camera (`docs/runbooks/london-yiko.md`); it fired 15 times on 2026-11-01..05. The same token from another IP, or another token from 10.3.2.6, still alerts.

> **Note (2026-07-06):** use **explicit** array extraction `| json sourceIPs_0="sourceIPs[0]"` — a bare `| json` does NOT populate `sourceIPs_0` (arrays aren't auto-indexed), so the old query matched every SA event. The `sourceIPs_0 != ""` guard is required.

**Action:** Identify the SA. Rotate its token (`kubectl delete secret <sa-token-name>` if old-style, or recreate the SA if projected token). Audit the SA's permissions and tighten.

**False positives:** The devvm (`10.0.10.10`, VLAN 10) legitimately uses SA-token kubeconfigs (e.g. `chrome-service:emo-browser` kubectl port-forward) — allowlisted since 2026-07-06. Pod-to-apiserver traffic that egresses and re-enters via NodePort/LB (rare). Investigate the originating workload.

### K3 — Secret read in sensitive namespace by unexpected actor

**Meaning:** A Secret in `vault`, `sealed-secrets`, or `external-secrets` namespace was read by an SA NOT in the allowlist (ESO controller, sealed-secrets controller, Vault SA, `me@viktorbarzin.me`).

```logql
{job="kubernetes-audit"} | json | verb =~ "get|list" | objectRef_resource = "secrets" | objectRef_namespace =~ "vault|sealed-secrets|external-secrets" | user_username !~ "(me@viktorbarzin.me|system:serviceaccount:external-secrets:.*|system:serviceaccount:sealed-secrets:.*|system:serviceaccount:vault:.*)"
```

**Action:** Identify the actor. If a service account, audit its bindings — it shouldn't have RBAC to read those secrets. Revoke the binding. Rotate any secrets that were read.

### K4 — Exec into sensitive pod

**Meaning:** Someone `kubectl exec`'d into a pod in `vault`, `kube-system`, `dbaas`, or `cnpg-system`.

```logql
{job="kubernetes-audit"} | json | verb = "create" | objectRef_resource = "pods" | objectRef_subresource = "exec" | objectRef_namespace =~ "vault|kube-system|dbaas|cnpg-system" | user_username !~ "^(me@viktorbarzin\\.me|system:serviceaccount:vault:vault-audit-rotate)$" | user_username != "system:serviceaccount:ivanpetrov:ivanpetrov-agent" or responseStatus_code != "403"
```

**Action:** Determine if Viktor authorized the exec. If unrecognized actor, revoke their access and rotate any credentials they could have read inside the pod.

Audit events for a ServiceAccount carry bound-token extras under `user.extra` — `authentication.kubernetes.io/pod-name`, `node-name`, and their uids. A token issued to a pod can only be presented with those values, so matching them against a live pod tells you whether the exec came from the workload the SA belongs to or from a copy of its token elsewhere.

**Known benign trigger (2026-09-04):** the `vault-audit-rotate` CronJob runs at 03:30 daily and `stat`/`gzip`/`truncate`s `/vault/audit/vault-audit.log` inside `vault-0`, `vault-1`, `vault-2`. The audit log has no volume to mount, so rotation can only go through `kubectl exec`. It fired K4 nightly from 2026-09-02, the day the CronJob reached the cluster, until `system:serviceaccount:vault:vault-audit-rotate` was added to the exclusion. Its Role is scoped to `resourceNames: [vault-0, vault-1, vault-2]`, so the exclusion cannot mask an exec into any other pod in the namespace.

**Refused execs by Ivan's agent (2026-12-24):** `system:serviceaccount:ivanpetrov:ivanpetrov-agent` is excluded only when RBAC refuses the exec (`responseStatus.code` 403). Ivan owns the `tatkovagradina` database and reads it through `postgresql-lb` with his own Vault login (`docs/agents/databases.md`), so his agent has no reason to exec. It tried `psql` through exec into `dbaas` four times from 2026-12-17 to 12-21, and each refusal fired K4. If that SA ever gets an exec through, K4 fires, because that would mean its RBAC widened.

**False positives:** Break-glass SAs used during incident response. Extend the allowlist by SA name in `stacks/monitoring/modules/monitoring/loki.tf` (K4) rather than widening the namespace selector. When you exclude an SA, check what its Role actually permits first: an exclusion is only as narrow as the RBAC behind it, and scoping the Role with `resourceNames` keeps the blind spot to the pods the job needs.

### K5 — Mass delete

**Meaning:** Single actor deleted >5 Pods, Secrets, or ConfigMaps in 60 seconds. Either a script gone wrong or destructive intrusion.

```logql
sum by (user_username) (count_over_time({job="kubernetes-audit"} | json | verb="delete" | objectRef_resource=~"pods|secrets|configmaps" | responseStatus_code!="404" | user_username!~"^system:(node:.+|serviceaccount:(kube-system:(generic-garbage-collector|namespace-controller|daemon-set-controller)|woodpecker:.+|local-path-storage:local-path-provisioner-service-account|kyverno:post-boot-reconcile|nvidia:gpu-operator))$" | (user_username!="system:serviceaccount:chrome-service:chrome-broker" or objectRef_name!~"chrome-worker-.+") | (user_username!="system:serviceaccount:k8s-upgrade:k8s-upgrade-job" or objectRef_resource!="pods") | (user_username!="system:kube-scheduler" or objectRef_resource!="pods") | (user_username!="system:serviceaccount:kube-system:replicaset-controller" or objectRef_resource!="pods") [1m])) > 5
```

> **Note (2026-07-06, extended 2026-07-07):** the rule **excludes legitimate bulk-deleters** — kubelets (`system:node:*`), the kube-system `generic-garbage-collector` + `namespace-controller` + `daemon-set-controller` (replaces evicted DS pods en masse during node-pressure events), woodpecker CI, the `local-path-storage` provisioner (deletes one helper pod per Woodpecker workspace-PVC teardown — trips >5/60s on any busy CI window), `kyverno:post-boot-reconcile` (restarts pods that missed the wait-for injection on a cold boot, capped at 15 per run), and `nvidia:gpu-operator` (added 2026-10-24: deletes its ConfigMaps and pods while it reinstalls the driver after every GPU node reboot) — and `chrome-service:chrome-broker`, **only for pods named `chrome-worker-*`** (added 2026-12-18: it deletes one pool worker per session release or idle-reap, >5/60s when a hub runs several parallel sessions; its delete of any other pod still fires), and `k8s-upgrade:k8s-upgrade-job` **only for pods** (added 2026-12-20: the k8s-version-upgrade chain's `predrain_unstick` deletes every PDB-blocked pod on the node it drains, 7-11 per node on the v1.35.12 run, every weekly upgrade; its delete of a Secret or ConfigMap still fires), and `system:kube-scheduler` **only for pods** (added 2026-12-27: its deletes are preemption, the designed load-shedding step when a node drains, reboots or dies; a node drain on 12-27 made it preempt up to 25 pods/60s, and it went over 5/60s on 7 of the previous 14 days; capacity is the job of `ClusterCannotTolerateNonGpuNodeLoss`, not K5). And the kube-system `replicaset-controller` **only for pods** (added 2026-12-30: it deletes the old pods of every rolling update and scale-down, so a change to many pod templates at once, such as the cold-start priorityClassName waves, or a cluster-wide scale-down deletes far more than 5/60s; it went over 5/60s on 10 of the 15 days to 12-30, peak 183; the write that caused it is made, and audited, under the writer's own identity). Deletes answered **404** are not counted at all (added 2026-12-27: they removed nothing; the CNPG operator retries its `cnpg-default-monitoring` ConfigMap delete in a namespace whose last Cluster went away, 12 times answered 404 in 51s after the weekly `pg-restore-test` cleanup). A refused (403) delete still counts — which otherwise flapped SECURITY/CRITICAL+RESOLVED on every routine cleanup burst. A human (`me@viktorbarzin.me`/`kubernetes-admin`) or an app-namespace SA still fires — an admin bulk-delete (e.g. evicted-corpse cleanup) firing once is expected signal, not a false positive. If another controller starts flapping this alert, add it to the exclusion regex in `stacks/monitoring/modules/monitoring/loki.tf` (K5) rather than widening the whole rule. Before treating any K5 fire as hostile, check for a concurrent eviction storm / CI burst and pull the actor's actual deletes from the audit log (`{job="kubernetes-audit"} | json | verb="delete" | user_username="<actor>"`).

**Action:** Identify actor. If a Terraform apply or known cleanup job, false positive. If unrecognized, suspend the actor's credentials immediately and audit what was deleted.

### K6 — Audit policy modified

**Meaning:** Someone changed the kube-apiserver audit policy. Should only happen via Terraform.

The rule watches writes to the `kube-system/kubeadm-config` ConfigMap. Writes by the kubeadm binary (`userAgent` `kubeadm/*`) as `kubernetes-admin` are excluded, because every automated control-plane upgrade (`stacks/k8s-version-upgrade`, `kubeadm upgrade apply`) and the `apiserver-oidc.tf` reconcile (`kubeadm init phase upload-config`) rewrite it. A firing alert therefore means a write from some other client, such as `kubectl edit`.

**Action:** Verify the change came from a planned Terraform apply (check recent commits to `stacks/infra`). If not, treat as critical compromise — attacker disabling visibility.

### K7 — New ClusterRole with full wildcards

**Meaning:** A new ClusterRole was created with `verbs: ["*"]` and `resources: ["*"]`. Privilege escalation primitive.

```logql
{job="kubernetes-audit"} | json | verb = "create" | objectRef_resource = "clusterroles" | requestObject_rules_0_verbs_0 = "*" | requestObject_rules_0_resources_0 = "*"
```

**Action:** Verify the change is intentional (some operators install such roles — calico, kyverno). If unrecognized, delete the ClusterRole and audit the creator.

### K8 — Anonymous binding

**Meaning:** A RoleBinding or ClusterRoleBinding was created referencing `system:anonymous` or `system:unauthenticated`. Catastrophic — allows unauthenticated cluster access.

**Action:** Delete the binding immediately. Audit who created it. Treat as full cluster compromise — rotate all secrets, force kubeconfig re-issue.

### K9 — Viktor's identity from unexpected source IP

**Meaning:** A request authenticated as `me@viktorbarzin.me` arrived from a source IP outside the allowlist. Stolen OIDC token / kubeconfig.

```logql
{job="kubernetes-audit"} | json user_username="user.username", sourceIPs_0="sourceIPs[0]" | user_username = "me@viktorbarzin.me" | sourceIPs_0 != "" | sourceIPs_0 !~ "10\\.0\\.2[0-3]\\..*|192\\.168\\.1\\..*|10\\.0\\.10\\..*|10\\.10\\..*|10\\.(9[6-9]|1[01][0-9]|111)\\..*|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\..*"
```

**Action:** Revoke Viktor's OIDC session in Authentik. Rotate Vault OIDC tokens. Audit recent activity from that IP. Verify Viktor's devices for compromise.

**False positives:** Viktor's machine on a new network without VPN — should not happen per the "no public IP access" policy. If it does, the policy needs revisiting, not the alert.

---

## V-alerts (Vault audit)

### V1 — Root token created

```logql
{job="vault/audit-tail"} | json | request_path = "auth/token/create" | response_auth_policies = "root"
```

**Action:** Verify against Terraform / planned operation. Root tokens should ONLY be created during initial Vault setup or break-glass.

### V2 — Audit device disabled/modified

**Action:** Attacker silencing visibility. Re-enable immediately. Treat as critical compromise.

### V3 — Seal status changed

**Action:** Verify whether this is a planned operation (unseal during upgrade). If unplanned, treat as critical.

### V4 — Policy modified

**Action:** Confirm change came from a Terraform apply. Allowlist Terraform's source IP / token role. Otherwise: review the policy diff, revert if malicious.

### V5 — Auth failure spike

**Action:** Identify the auth method and source. If CI token rotation, false positive. If unknown source brute-forcing, ban the source IP with `homelab crowdsec ban <ip> --reason "..."` ([crowdsec-manual-bans.md](crowdsec-manual-bans.md)); the OPNsense edge firewall's CrowdSec bouncer also enforces manual decisions inbound on WAN and the HE tunnel.

### V6 — Token with policies different from parent

**Action:** Privilege escalation attempt. Revoke the new token. Audit the parent token's policies.

### V7 — Viktor's Vault identity from unexpected source IP

**Meaning:** A Vault operation authenticated as Viktor's entity_id arrived from an IP not in the allowlist. Requires `x_forwarded_for_authorized_addrs` to be configured (Vault sits behind Traefik so `remote_addr` is Traefik's pod IP without XFF trust).

**Action:** Revoke Viktor's Vault OIDC tokens. Force OIDC re-auth. Audit Vault access from that IP.

---

## S-alerts (Host)

### S1 — PVE sshd auth success from unexpected IP

```logql
{job="sshd-pve"} |~ "Accepted (publickey|password|keyboard-interactive)" | regexp "Accepted (?P<method>\\S+) for (?P<user>\\S+) from (?P<ip>\\S+) port" | ip !~ "^(10\\.0\\.10\\.10$|10\\.0\\.2[0-3]\\.|192\\.168\\.1\\.|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.).*"
```

Allowed sources: VLANs 20-23 (nodes and pods, over the host's VLAN 20 leg `10.0.20.3`), the home LAN `192.168.1.x` (incl. OPNsense's SNAT address `.2`), Tailscale CGNAT, and the devvm's own `10.0.10.10` (it arrives unNATed when it connects to `10.0.20.3`, and for every login once OPNsense stops source NAT). Any other VLAN 10 address still alerts. The rule's source of truth is `stacks/monitoring/modules/monitoring/loki.tf`.

**Action:** Remove the user's SSH key from `/root/.ssh/authorized_keys` if it's still there. Audit recent sudo/login history (`last`, `sudo -i; journalctl _COMM=sudo`). Consider PVE as compromised — rotate root password, audit `/root/.luks-backup-key` and the volume keys cached in `/root/.luks-volume-keys/`, audit `/usr/local/bin/lvm-pvc-snapshot` and backup scripts for tampering.

---

## False-positive triage decision tree

```
Did the alert fire from a known operational event?
├─ Terraform apply at the same time?       → likely V4 (policy modified)
├─ Keel auto-roll?                          → not a security path
├─ CI/CD pipeline running?                  → check V5 / K5
└─ Viktor doing recovery work?              → K4, K9, S1 candidates
                                              Extend allowlist if persistent
```

## Escalation

For SEV1 (multiple alerts, cluster-admin grants, anonymous bindings, mass deletes):

1. Cordon all nodes (`kubectl cordon`) to prevent further pod scheduling — but be aware this also stops legitimate recovery work
2. Revoke all OIDC sessions in Authentik
3. Rotate Vault root keys + reseal
4. Restore from a pre-incident backup if data integrity is questionable
5. Post-mortem per `incident-response.md`

## Related

- [Security architecture](../architecture/security.md)
- [Monitoring architecture](../architecture/monitoring.md)
- [Incident response (general)](../architecture/incident-response.md)
- Beads epic: `code-8ywc`
