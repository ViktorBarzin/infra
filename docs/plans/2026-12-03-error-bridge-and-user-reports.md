---
status: approved
plan: true
---

# Errors and User reports go to the fixer automatically

GlitchTip collects every Error from 19 apps, but nothing reads it, and 99% of the events are expected tv upstream failures. After this plan, a daily Error bridge files real Errors as Forgejo issues, and an agent fixes them. Every app-kit app also gets tv's User report flow.

## In numbers

```numbers
caption: GlitchTip database and Forgejo, measured 2026-12-03
rows:
  - {label: tv events a week, before: "14,825", after: "under 1,000"}
  - {label: unresolved Errors, before: "2,449", after: "0 at launch"}
  - {label: Errors filed as issues a day, before: "0", after: "at most 10"}
  - {label: repos the fixer works, before: "2 (infra, tv)", after: "about 20"}
  - {label: apps with a User report form, before: "1 (tv)", after: "11"}
```

## The system, with the change on it

```topology
caption: Errors and User reports both end as issues in the app repos, where the fixer picks them up
direction: TD
groups:
  - {id: apps, label: Apps}
  - {id: cas, label: claude-agent-service}
  - {id: forge, label: Forgejo}
nodes:
  - {id: tv, label: tv server, note: skips expected upstream 502 and 504, group: apps, state: changed, risk: medium}
  - {id: apps, label: Instrumented apps, group: apps, state: same}
  - {id: form, label: app-kit report form, note: signed-in Persons, links the last Error, group: apps, state: new, risk: low}
  - {id: gt, label: GlitchTip, note: bot account and API token, state: changed, risk: low}
  - {id: bridge, label: Error bridge, note: daily CronJob, group: cas, state: new, risk: medium}
  - {id: reports, label: Report service, note: Intake, filing, Relay, reply page, group: cas, state: new, risk: medium}
  - {id: fixer, label: Fixer gates and profiles, note: allowlist from config, label to agent, group: cas, state: changed, risk: high}
  - {id: efix, label: error-fixer agent, group: cas, state: new, risk: medium}
  - {id: rfix, label: report-fixer agent, group: cas, state: new, risk: medium}
  - {id: repos, label: App repos, note: webhook and labels per repo, group: forge, state: changed, risk: low}
  - {id: tvreports, label: tv User report flow, scope: out}
edges:
  - {from: tv, to: gt}
  - {from: apps, to: gt}
  - {from: gt, to: bridge, state: new, label: Errors over API}
  - {from: bridge, to: repos, state: new, label: issue with error label}
  - {from: form, to: reports, state: new, label: User report}
  - {from: reports, to: repos, state: new, label: issue}
  - {from: repos, to: fixer, state: new, label: webhook}
  - {from: fixer, to: efix, state: new}
  - {from: fixer, to: rfix, state: new}
  - {from: efix, to: gt, state: new, label: resolve Error}
checks:
  - {node: tv, text: tv events per day in GlitchTip fall below 150 within 24 hours of the deploy, status: open}
  - {node: bridge, text: a dry run lists the Errors it would file, then one live run files them in the right repos, status: open}
  - {node: efix, text: a seeded test Error in a scratch app is fixed, deployed and resolved end to end, status: open}
  - {node: reports, text: a report from a test Person reaches an issue, a To reporter comment arrives by email, and the reply link posts back, status: open}
  - {node: fixer, text: a report from Viktor dispatches at once and a report from a test Person waits for approved, status: open}
left_out:
  - Sentry free tier, which allows about 5,000 errors a month and keeps the data off-site
  - GlitchTip webhooks, which refuse in-cluster URLs and carry no Error id
  - Sentry user feedback stored in GlitchTip, which its API cannot list without an Error
  - Apps that live only on GitHub (plotting-book, interview-prep, learning)
  - Moving tv's own User report flow onto the shared service
```

## Decisions

```decision
- question: Does the fixer start on a filed Error without Viktor?
  options:
    - {name: Fix automatically, chosen: true}
    - {name: Wait for approved, note: slow, and Errors come from our own code}
    - {name: File only, note: nothing gets fixed}
  why: Viktor prefers automatic recovery plus a root-cause fix; the daily cap and the paused label limit it.
- question: How often does the Error bridge run?
  options:
    - {name: Daily batch, chosen: true}
    - {name: Hourly batch, note: more fixer runs}
    - {name: GlitchTip webhook per Error, note: refuses in-cluster URLs, cap and dedupe move into the receiver}
  why: A batch is easy to rank, cap and dedupe.
- question: Which Errors does the bridge file?
  options:
    - {name: "New or regressed in production, 3+ events or 2+ Persons", chosen: true}
    - {name: Any new production Error, note: one-off bot noise}
    - {name: 2+ Persons only, note: misses Errors with no Person}
  why: It drops one-off and local-test events and still catches a real bug within a day.
- question: How many Errors a day?
  options:
    - {name: "10", chosen: true}
    - {name: "3", note: slow on a backlog}
    - {name: "1", note: slower}
  why: Viktor's choice; the highest event count goes first.
- question: Where does an Error become an issue?
  options:
    - {name: "The app's own Forgejo repo", chosen: true}
    - {name: viktor/infra with an app label, note: the issue lives away from the code}
  why: A fix commit can close the issue beside the code.
- question: How do we stop tv's noise?
  options:
    - {name: Fix it in tv, chosen: true}
    - {name: Ignore it in GlitchTip, note: events still arrive and new variants slip through}
  why: The upstream 502 and 504 responses are expected, and the source-fixer has its own probes.
- question: What happens to the 2,449 unresolved Errors?
  options:
    - {name: "Resolve all, let regressions come back", chosen: true}
    - {name: The bridge files the backlog, note: most of it is tv noise}
  why: A live bug comes back within a day and goes through the normal filter.
- question: Which agent fixes an Error?
  options:
    - {name: New error-fixer, chosen: true}
    - {name: issue-responder, note: its prompt is about infra incidents}
  why: Errors need test-first steps, a release check and a GlitchTip resolve.
- question: What if an Error comes back after its fix?
  options:
    - {name: "Reopen and retry once, then needs-human", chosen: true}
    - {name: Always retry, note: a loop can burn runs}
    - {name: No retry, note: gives up early}
  why: Two failed fixes mean the agent does not understand the fault.
- question: How does Viktor hear about filed Errors?
  options:
    - {name: Forgejo notifications only, chosen: true}
    - {name: ntfy digest per run, note: Viktor declined it}
  why: Viktor's choice.
- question: Where do User reports from other apps go?
  options:
    - {name: "Shared service in claude-agent-service, tv keeps its own", chosen: true}
    - {name: Shared service and tv migrates, note: risk to a working flow}
    - {name: Sentry feedback in GlitchTip, note: no Intake, no Relay, no listing without an Error}
  why: Apps add a form and one server call; tv's hand-off and playback context stay in tv.
- question: Who can send a User report outside tv?
  options:
    - {name: Signed-in Persons only, chosen: true}
    - {name: Guests too, note: needs spam limits}
  why: Most apps sit behind Authentik and the report carries the Person and email.
- question: Which User reports skip Approval?
  options:
    - {name: "Viktor's own", chosen: true}
    - {name: None, note: Viktor approves his own reports}
  why: Text from another person still cannot drive an agent with push rights.
- question: Which apps get the report form?
  options:
    - {name: "Every app-kit app, others on request", chosen: true}
    - {name: Every app on Forgejo, note: a form per stack}
    - {name: One pilot app, note: slower rollout}
  why: app-kit gives the form to each app with little work.
- question: How does a reporter answer?
  options:
    - {name: Signed reply link in the email, chosen: true}
    - {name: Reply by email to a mailbox, note: one more listener and spam}
    - {name: One-way only, note: Intake cannot ask questions}
  why: No mailbox to run, and the bot posts the answer on the issue.
- question: Is an approved Idea built in one run?
  options:
    - {name: "Plan and build, like tv", chosen: true}
    - {name: A second approval of the plan, note: slower}
  why: Approval is the gate, and paused stops a run.
- question: Who files the issues and who fixes approved User reports?
  options:
    - {name: "One Forgejo account issue-bot; a new report-fixer agent", chosen: true}
    - {name: infra-agent files them, note: the loop guard ignores its own labels}
    - {name: tv-feedback-fixer for every app, note: its prompt is tv-specific}
  why: A separate account passes the loop guard, and report-fixer copies tv-feedback-fixer's steps without tv specifics.
```

The fixer starts a run from labels:

- `error`, applied by `issue-bot`, dispatches `error-fixer` in every allowlisted repo, tv included.
- `approved`, applied by `viktor`, dispatches `report-fixer` in app repos and `tv-feedback-fixer` in tv.
- `approved`, applied by `issue-bot`, also dispatches `report-fixer`. The Report service applies it only to Viktor's own User reports.

The Error bridge writes the issue URL as a comment on the Error in GlitchTip, and a `glitchtip-error` marker in the issue body. With this link, the bridge finds an Error that came back after its issue closed, reopens the issue and counts the tries.

## Order of work

```timeline
caption: Steps 1 to 5 revert with a commit; step 6 loses which Errors were open
steps:
  - {when: 1. tv, what: "Skip expected upstream 502 and 504 in tv's Sentry setup; log the upstream URL outside the message", rollback: revert the tv commit}
  - {when: 2. Accounts, what: "GlitchTip bot user and token, Forgejo issue-bot, both tokens in Vault", rollback: delete the accounts}
  - {when: 3. Repos, what: "Webhooks and issue-bot access in stacks/forgejo-acl; allowlist and repo map in stacks/claude-agent-service; labels made at runtime", rollback: revert and apply}
  - {when: 4. Fixer, what: "Label-to-agent profiles and the error-fixer agent", rollback: revert claude-agent-service}
  - {when: 5. Error bridge, what: "CronJob in dry-run mode for one run, then live", rollback: suspend the CronJob}
  - {when: 6. Backlog, what: "Resolve every unresolved Error in GlitchTip", ponr: true}
  - {when: 7. Report service, what: "Report endpoint, Intake, filing, Relay email, reply page, report-fixer", rollback: revert claude-agent-service}
  - {when: 8. app-kit, what: "Report form and server helper in a new @viktorbarzin/app-kit release", rollback: unpublish the version}
  - {when: 9. Apps, what: "Add the form to alexa-assistant, cloud, datenight, infra-map, reels, tasks, wealth, wifi, wrongmove, salsa", rollback: revert each app}
  - {when: 10. Docs, what: "glitchtip.md, the fixer docs, the CONTEXT.md terms, the service catalog", rollback: revert}
```

## Configuration

```config
- {key: AFK_ALLOWLIST, where: "stacks/claude-agent-service/main.tf (Deployment and fixer-tick)", old: "infra,tv", new: "infra, tv and every repo in the repo map"}
- {key: GlitchTip project to repo map, where: stacks/claude-agent-service, old: "none", new: "16 GlitchTip projects on Forgejo plus datenight, infra-map, wealth, wifi, salsa; e.g. reels: viktor/trip-reel"}
- {key: forgejo_repository_webhook, where: stacks/forgejo-acl, old: "infra #40 and tv #41, made by hand", new: "one per allowlisted repo, in Terraform"}
- {key: bridge thresholds, where: Error bridge config, old: "none", new: "production; 3 events or 2 Persons in 24h; 10 a day; 2 tries"}
- {key: glitchtip_bridge_token, where: Vault secret/glitchtip, old: "none", new: "API token of the GlitchTip bot user"}
- {key: issue_bot_token, where: Vault secret/claude-agent-service, old: "none", new: "Forgejo token of issue-bot"}
```

## Commands

```sh
homelab tf plan forgejo-acl
homelab tf apply forgejo-acl
homelab tf apply claude-agent-service
kubectl -n claude-agent create job --from=cronjob/error-bridge error-bridge-dry-run
```
