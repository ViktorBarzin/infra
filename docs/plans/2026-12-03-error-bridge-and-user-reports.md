---
status: executing
plan: true
---

# Errors from GlitchTip go to the fixer automatically

GlitchTip collects every Error from 19 apps, but nothing reads it, and 99% of the events were expected tv upstream failures. After this plan, a daily Error bridge files each real Error as a Forgejo issue, and the fixer works it.

Two blind reviews changed the first version of this plan on 2026-12-03. The User report half is cut, because the app-kit apps have almost no users other than Viktor. Browser Errors no longer start a fix alone, because anyone can forge them.

## In numbers

```numbers
caption: GlitchTip database and Forgejo, measured 2026-12-03 by two reviews
rows:
  - {label: tv events a week, before: "14,825", after: "under 1,000"}
  - {label: "non-tv Errors that met the filter in 3 weeks", before: "6", after: "6"}
  - {label: of those, code faults rather than outages, before: "about 2", after: "about 2"}
  - {label: Errors filed as issues a day, before: "0", after: "at most 10"}
  - {label: fixer runs at the same time, before: "no limit", after: "2"}
```

## The system, with the change on it

```topology
caption: Server Errors start a fix alone; browser Errors and outages take other routes
direction: TD
groups:
  - {id: apps, label: Apps}
  - {id: gt, label: GlitchTip}
  - {id: cas, label: claude-agent-service}
  - {id: forge, label: Forgejo}
nodes:
  - {id: tv, label: tv server, note: skips upstream failures, group: apps, state: changed, risk: low}
  - {id: servers, label: App servers, note: in-cluster DSN with a secret key, group: apps, state: changed, risk: low}
  - {id: browsers, label: Browsers and TV app, note: public key, group: apps, state: same}
  - {id: sproj, label: "Server projects <app>-server", note: secret key, group: gt, state: new, risk: low}
  - {id: wproj, label: "Web projects <app>", note: the current projects, unchanged, group: gt, state: same}
  - {id: bridge, label: Error bridge, note: daily CronJob, main pod, group: cas, state: new, risk: medium}
  - {id: fixer, label: Fixer, note: "profiles by repo and label, 2 runs at once", group: cas, state: changed, risk: high}
  - {id: run, label: Error playbook run, note: "own pod claude-agent-error-runner, app-repo token only", group: cas, state: new, risk: medium}
  - {id: repos, label: App repos, note: webhooks in Terraform, group: forge, state: changed, risk: low}
  - {id: infra, label: viktor/infra, note: outage issues for issue-responder, group: forge, state: same}
edges:
  - {from: tv, to: sproj, state: new}
  - {from: servers, to: sproj, state: new}
  - {from: browsers, to: wproj}
  - {from: sproj, to: bridge, state: new, label: label error}
  - {from: wproj, to: bridge, state: new, label: label needs-approval}
  - {from: bridge, to: repos, state: new, label: code faults}
  - {from: bridge, to: infra, state: new, label: "outages, as broken"}
  - {from: repos, to: fixer, state: new, label: webhook}
  - {from: fixer, to: run, state: new}
  - {from: run, to: repos, state: new, label: push the fix}
checks:
  - {node: tv, text: "tv events per day fall below 150 within 24 hours of the deploy; 3 in the first hour", status: passed}
  - {node: sproj, text: "an event sent with a web key to a server project id is refused; 403", status: passed}
  - {node: bridge, text: "a dry run after the tv backlog listed nothing, which the database confirms", status: passed}
  - {node: bridge, text: "the first live run, 2026-12-04 06:00, files only Errors over the threshold", status: open}
  - {node: run, text: "tv#13, a live server Error: dispatched to the error runner, checked against the deployed fix, resolved and closed", status: passed}
  - {node: fixer, text: "a web Error issue waits for approved (tv#11)", status: passed}
  - {node: fixer, text: "an outage issue lands in viktor/infra", status: open}
left_out:
  - "User reports for app-kit apps: cut, the apps have almost no other users"
  - "wrongmove and the other GitHub-only apps: the fixer works Forgejo only"
  - "datenight, infra-map, wealth, wifi, salsa: no GlitchTip project yet"
  - "Sentry's free tier: about 5,000 errors a month, data off-site"
  - "GlitchTip webhooks: refuse in-cluster URLs and carry no Error id"
```

## Decisions

```decision
- question: Which Errors start a fix without Viktor?
  options:
    - {name: "Server Errors; browser Errors wait for approved", chosen: true}
    - {name: All Errors, note: a forged browser Error can steer a run that pushes code}
    - {name: None, note: Viktor approves every fix}
  why: Browsers send with a public key, so only a secret server key proves where an Error came from.
- question: Where does an Error fix run?
  options:
    - {name: "Its own pod, built like the restricted pod, with a token that pushes only to app repos", chosen: true}
    - {name: The restricted pod, note: "its other agents read strangers' email and could read the push token from the pod environment"}
    - {name: Main pod, note: reads all of secret/* and can write across the cluster}
  why: Error text can carry input from users, so the run holds no rights beyond the app repos.
- question: Where do outage Errors go?
  options:
    - {name: "viktor/infra as broken", chosen: true}
    - {name: Skip them, note: outages repeat with no record}
    - {name: The app repo, note: the fixer would patch app code for an infra fault}
  why: Most non-tv Errors were ConnectionRefused and redis Errors during shared outages.
- question: How does the fixer work an Error?
  options:
    - {name: An error playbook in the existing fixer, chosen: true}
    - {name: A separate error-fixer agent, note: more code for the same steps}
  why: The fixer already maps repos to playbooks; this adds one prompt and one profile branch.
- question: What happens to the backlog of 2,449 unresolved Errors?
  options:
    - {name: "Resolve tv's 2,432; the bridge files the other 37 if they still fire", chosen: true}
    - {name: Resolve all, note: one step that cannot be undone, for 37 Errors}
  why: Nothing irreversible, and live Errors still reach a person.
- question: What does the bridge file?
  options:
    - {name: "Unresolved production Errors with 3+ events in 24 hours", chosen: true}
    - {name: "Also 2+ Persons", note: GlitchTip's API cannot count Persons per Error}
  why: The count comes from the API, and the rule drops one-off events.
- question: What about wrongmove?
  options:
    - {name: Skip it, chosen: true}
    - {name: File a GitHub issue, note: no fixer there}
  why: Its code is on GitHub immovika/realestate-crawler; viktor/wrongmove stopped on 2026-09-02.
```

Decisions kept from the first grilling:

- The bridge runs once a day and files at most 10 Errors, highest count first.
- Each Error goes to the app's own Forgejo repo.
- A regression reopens the issue once; a second failure adds `needs-human`.
- Viktor hears through Forgejo notifications only.

How the fixer starts a run:

- `error`, applied by `error-bot`, starts the error playbook on a server Error.
- `approved`, applied by `viktor`, starts it on a web Error.
- `broken` in viktor/infra starts issue-responder, as today. The bridge writes only structured fields there: app, exception type, code location, counts and the GlitchTip link.
- Profiles key on repo and label, so tv keeps its `approved` flow for User reports.
- App repos get no Woodpecker follow-through. A run has a time limit, and at most 2 runs go at once.

The bridge writes the issue URL as a comment on the Error in GlitchTip. With this link it finds an Error that came back after its issue closed.

## Order of work

```timeline
caption: Every step reverts with a commit or by deleting what it made
steps:
  - {when: 1. tv, what: "Upstream failures raise UpstreamUnavailable, which Sentry drops; their logs become warnings", rollback: revert the tv commit}
  - {when: 2. tv backlog, what: "Resolve tv's unresolved Errors after a day of quiet", rollback: "set them unresolved again by id"}
  - {when: 3. Projects, what: "A new server project <app>-server with a secret key per Forgejo app; the current project keeps its name for the browser; switch SENTRY_DSN in each stack", rollback: switch SENTRY_DSN back}
  - {when: 4. Accounts, what: "GlitchTip bot token; Forgejo error-bot (files) and error-fixer (pushes to app repos only); tokens in Vault", rollback: delete the accounts}
  - {when: 5. Fixer, what: "Profiles by repo and label, error playbook on its own pod, run limits, webhooks and access in Terraform, then the allowlist", rollback: revert and apply}
  - {when: 6. Error bridge, what: "CronJob in dry-run mode for one run, then live", rollback: suspend the CronJob}
  - {when: 7. Docs, what: "glitchtip.md, the fixer docs, CONTEXT.md, the service catalog", rollback: revert}
```

## Configuration

```config
- {key: AFK_ALLOWLIST, where: stacks/claude-agent-service/main.tf, old: "infra,tv", new: "infra, tv and the bridged app repos"}
- {key: SENTRY_DSN, where: "stacks/<app>/telemetry.tf", old: "the public key of project <app>", new: "the secret key of the server project, Vault dsn_<app>_server"}
- {key: forgejo_repository_webhook, where: stacks/forgejo-acl, old: "infra #40 and tv #41, by hand", new: "one per allowlisted repo; #40 and #41 imported"}
- {key: bridge rules, where: Error bridge config, old: "none", new: "production; 3 events in 24h; 10 a day; 2 tries; outage types go to infra"}
- {key: glitchtip_bot_token, where: Vault secret/glitchtip, old: "none", new: "API token of the GlitchTip bot user"}
- {key: error_fixer_forgejo_token, where: "Vault secret/error-fixer, read only by the error runner pod", old: "none", new: "token of Forgejo user error-fixer"}
```

## Commands

```sh
homelab tf plan forgejo-acl
homelab tf apply forgejo-acl
homelab tf apply claude-agent-service
kubectl -n claude-agent create job --from=cronjob/error-bridge error-bridge-dry-run
```
