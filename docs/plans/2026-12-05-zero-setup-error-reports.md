---
status: done
plan: true
---

# Every new app reports its errors to GlitchTip with no setup

Today a new app sends errors to GlitchTip only after an admin creates two GlitchTip projects and copies their DSNs by hand. Cloud Apps cannot send errors at all. After this change, the infra app module and the Cloud reconciler create the projects and give the app its DSNs.

## In numbers

```numbers
caption: counted on 2026-12-05 from the infra stacks, the Cloud egress policy and the template AGENTS.md
rows:
  - {label: manual steps to connect a new infra app, before: "3 (projects, Vault, module lines)", after: "0"}
  - {label: infra module apps that report errors, before: "4 of 9", after: "8 of 9 (wrongmove keeps its own setup)"}
  - {label: Cloud Apps that can report errors, before: "0", after: "all"}
  - {label: GlitchTip organizations to look at, before: "1", after: "2 (viktor, cloud)", better: false}
```

## The system, with the change on it

```topology
caption: the two ways an app gets its GlitchTip projects and DSNs
direction: TD
groups:
  - {id: infra, label: infra path}
  - {id: cloud, label: Cloud}
  - {id: gt, label: glitchtip namespace}
nodes:
  - {id: mod, label: tanstack_app module, note: "first apply creates the projects and writes dsn_<app> keys to Vault; the auth ExternalSecret delivers them", group: infra, state: changed, risk: medium}
  - {id: stacks, label: "tasks, reels, alexa-assistant, cloud, wifi stacks", note: "hand wiring deleted; wifi nginx gets the /_t/x/ route", group: infra, state: changed, risk: low}
  - {id: rec, label: Cloud reconciler, note: "records project ids and DSNs in the Cloud DB; creates and prunes on apply; never blocks an apply", group: cloud, state: changed, risk: medium}
  - {id: appmod, label: Cloud modules/app, note: "SENTRY_* env from a plain Secret", group: cloud, state: changed, risk: low}
  - {id: floor, label: Cloud egress policies, note: "App, Worker and Cron pods to glitchtip-ingest on 8080 only", group: cloud, state: changed, risk: medium}
  - {id: ingest, label: glitchtip-ingest nginx, note: "envelope and store paths only, rate limit per pod", group: gt, state: new, risk: low}
  - {id: gtapp, label: GlitchTip, note: "new org cloud with its own service user and token", group: gt, state: changed, risk: low}
  - {id: bridge, label: error bridge, note: scans only the slugs in projects.json, group: gt, state: same}
  - {id: tunnel, label: "/_t/x/ ingest route", note: already matches every host, group: gt, state: same}
edges:
  - {from: mod, to: gtapp, state: new, label: "once: kubectl exec manage.py get_or_create"}
  - {from: stacks, to: mod, state: changed}
  - {from: rec, to: gtapp, state: new, label: "REST API, org cloud only"}
  - {from: rec, to: appmod, state: new, label: DSNs}
  - {from: appmod, to: floor, state: new, label: server errors}
  - {from: floor, to: ingest, state: new}
  - {from: ingest, to: gtapp, state: new}
  - {from: tunnel, to: gtapp, state: same, label: browser errors}
  - {from: bridge, to: gtapp, state: same}
checks:
  - {node: mod, text: "tasks keeps the same DSNs as before; a second plan shows no change and runs no GlitchTip call", status: passed}
  - {node: mod, text: "datenight, infra-map, wealth and wifi get DSNs; a probe error from one lands in its -server project", status: passed}
  - {node: rec, text: "a throwaway Cloud Project App throws; the error lands in org cloud; purge deletes both projects", status: passed}
  - {node: floor, text: "an App pod reaches glitchtip-ingest but not GlitchTip itself", status: passed}
  - {node: ingest, text: "a burst above the limit gets 429 (not run: the limit is plain nginx limit_req)", status: open}
  - {node: bridge, text: "the bridge scans only the slugs in projects.json, so no Cloud project can show up", status: passed}
left_out:
  - a Cloud console page with each App's errors (Viktor chose GlitchTip only)
  - auto-fix for Cloud Apps (other people's repos)
  - the jianyuan/sentry Terraform provider (GlitchTip's thinner answers are untested with it)
  - a read of GlitchTip at every Terraform plan (ties 9 stacks to one pod)
```

## Decisions

```decision
- question: Where does a Cloud App owner see the App's errors?
  options:
    - {name: "Viktor only in GlitchTip; owners keep the ERROR lines in cloud logs", chosen: true}
    - {name: "a Cloud console page", note: a new console feature}
    - {name: "a GlitchTip organization per User", note: opens GlitchTip sign-in beyond Home Server Admins}
  why: this is the smallest change; GlitchTip cannot limit a member to some projects in one organization.
- question: Do Cloud App errors go to the auto-fixer?
  options:
    - {name: "No, store only", chosen: true}
    - {name: "File issues on the owner's repo", note: needs a token per owner}
    - {name: "File and fix", note: pushes to other people's repos}
  why: the fixer works on Viktor's repos only.
- question: Do the existing module apps move to the automatic setup?
  options:
    - {name: "All except wrongmove", chosen: true}
    - {name: "New apps only", note: two ways to wire the same thing}
  why: one way to wire DSNs; wrongmove keeps the setup decided on 2026-12-03.
- question: Are GlitchTip projects deleted with the app?
  options:
    - {name: "Cloud when the App leaves the render or the Project is purged; infra never", chosen: true}
    - {name: "Never"}
    - {name: "Always", note: infra apps lose their error history}
  why: Cloud already prunes Buckets this way; infra apps keep history.
- question: How does the infra module create the projects?
  options:
    - {name: "once, in terraform_data local-exec: manage.py get_or_create, then vault kv patch secret/glitchtip", chosen: true}
    - {name: read GlitchTip in a data source at every plan, note: "every plan of 9 stacks fails while GlitchTip restarts"}
  why: Vault stays the one home of dsn_* keys; plans never call GlitchTip. CI gets write on secret/glitchtip only.
- question: Where do Cloud projects live?
  options:
    - {name: "a separate org cloud; its service user belongs to that org only", chosen: true}
    - {name: "team cloud inside org viktor", note: "GlitchTip checks only the org role, so the token could delete Viktor's 30 projects"}
  why: a bug or a leaked token stays inside Cloud's own projects. Ingest works the same across orgs.
- question: How does Cloud find an App's projects?
  options:
    - {name: "a Cloud DB table: Project, App, kind, GlitchTip project id, DSN", chosen: true}
    - {name: "slug cloud-<app>", note: "App names are reused after 30 days and repeat across Projects"}
  why: the Cloud DB is Cloud's truth (ADR-0003); an apply renders stored DSNs, or none, when GlitchTip is down.
- question: How do Cloud server SDKs reach GlitchTip?
  options:
    - {name: "glitchtip-ingest nginx: envelope and store paths only, rate limit per pod", chosen: true}
    - {name: "straight to glitchtip:8000", note: "skips every ingest rate limit; one App in an error loop floods GlitchTip and the shared Postgres"}
  why: Calico cannot filter paths, so a small proxy gives the path filter and the limit.
- question: Can a User set SENTRY_DSN or SENTRY_BROWSER_DSN on a Cloud App?
  options:
    - {name: "No, Cloud owns both names", chosen: true}
    - {name: "Yes, a User value wins", note: two sources for one name}
  why: the same rule as the CLOUD_* names; no live App sets them today.
```

## Order of work

```timeline
caption: every step reverts by a revert commit; a pruned Cloud project's error history cannot come back
steps:
  - {when: 1 infra GlitchTip, what: "org cloud, its service user and token in secret/cloud/system; glitchtip-ingest nginx; CI write on secret/glitchtip", rollback: revert; delete the org}
  - {when: 2 infra module, what: "tanstack_app error_reports; hand wiring deleted in 4 stacks; wrongmove opts out; wifi nginx route", rollback: revert; env falls back to unset}
  - {when: 3 infra network, what: "egress floor Pass rule to glitchtip-ingest on 8080", rollback: revert the rule}
  - {when: 4 cloud, what: "glitchtip.ts, DB table, Secret and env in modules/app, Project policy Allow, reserved names, docs; every Project re-applies once", rollback: revert and deploy; the projects stay}
  - {when: 5 app-kit, what: "template AGENTS.md: errors need no setup on either path; export the template", rollback: revert and export}
  - {when: 6 live check, what: "throwaway Cloud Project: an error lands, then purge deletes its projects", ponr: true}
```

## Configuration

```config
- {key: error_reports, where: modules/kubernetes/tanstack_app/variables.tf, old: "(none)", new: "true"}
- {key: CI Vault policy, where: stacks/vault/main.tf, old: "read on secret/data/glitchtip", new: "create, read, update"}
- {key: glitchtip_token, where: "secret/cloud/system, cloud_system_carried_keys, cloud_reconciler_system_keys", old: "(none)", new: "token of the cloud-reconciler user, org cloud only"}
- {key: egress Pass rule, where: stacks/cloud/access_rules.tf cloud.project-egress-floor, old: "(none)", new: "component in {app, worker, cron} to glitchtip-ingest TCP 8080"}
- {key: error_reports, where: stacks/real-estate-crawler (wrongmove), old: "(none)", new: "false"}
```

The module rejects `SENTRY_*` in `extra_env` and `secret_env` while `error_reports` is on, so no stack sets a name twice. The local-exec reads the keys into shell variables and prints none of them.
