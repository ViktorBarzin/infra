---
status: done
plan: true
---

# Cut wasted CPU and disk IO on the Proxmox host

The R730 guests used 11.4 cores in June and 22.1 cores in the 7 days to 2026-12-05, on 22 physical cores. About 3.5 of those cores and most of the devvm disk writes come from leftovers, empty loops and test churn. This plan removes that waste and keeps every service that people use.

## In numbers

```numbers
caption: Prometheus 12h and 7-day rates, measured 2026-12-05; "after" is the estimate this plan must prove
rows:
  - {label: OPNsense VM CPU (cores), before: "2.6", after: "0.6"}
  - {label: Loki queries per second, before: "51", after: "about 3"}
  - {label: Loki own log volume (MB/h), before: "480", after: "about 25"}
  - {label: k8s guest CPU steal (cores), before: "2.0", after: "under 1.0"}
  - {label: host CPU pressure (7-day some), before: "5.4%", after: "under 2%"}
  - {label: pod starts from frequent CronJobs (per hour), before: "about 200", after: "about 40"}
  - {label: devvm disk writes (guest w/s), before: "238", after: "under 100"}
  - {label: host swap-out to the sdc HDD, before: "about 10 GiB a day", after: "near 0"}
```

## Result on 2026-12-05, same day

- OPNsense VM: 2.6 to 0.3 cores after the kill.
- Loki: 51 to 5.6 queries/s; the monitoring namespace: 2.5 to 1.4 cores.
- wrongmove rows read on Postgres: 39,391/s to 6,534/s.
- csi-leak-reconcile: 49-54 to 27 CPU-seconds a run, every 15 min instead of 5.
- Host CPU pressure: not yet comparable, because the devvm ran 7 cores of Rust builds that evening. Read it again on 2026-12-08 against the baseline in commit 1f15c73b0.

## The system, with the change on it

```topology
caption: One Proxmox host; the changed parts and where each change lives
direction: LR
groups:
  - {id: host, label: Proxmox R730}
  - {id: k8s, label: Kubernetes VMs}
  - {id: dev, label: devvm}
nodes:
  - {id: opn, label: OPNsense VM, note: two stray grep processes killed (done), group: host, state: changed, risk: low}
  - {id: mem, label: host memory, note: THP defrag and ksmtuned rate, group: host, state: changed, risk: medium}
  - {id: csi, label: csi-leak-reconcile, note: every 15 min, skips non-CSI VMs, group: host, state: changed, risk: low}
  - {id: cs, label: CrowdSec journals agent, note: two empty Loki sources dropped, group: k8s, state: changed, risk: low}
  - {id: loki, label: Loki, group: k8s, state: same}
  - {id: cron, label: frequent CronJobs, note: slower schedules, stale jobs deleted, group: k8s, state: changed, risk: low}
  - {id: wm, label: wrongmove web, note: backlog gauge deleted, group: k8s, state: changed, risk: low}
  - {id: pg, label: shared Postgres, group: k8s, state: same}
  - {id: wp, label: Woodpecker, note: GitHub-mirror pipelines filtered out, group: k8s, state: changed, risk: low}
  - {id: tpg, label: test Postgres on tmpfs, note: new, fsync off, group: dev, state: new, risk: low}
  - {id: bk, label: T3 backup and devvm-cleanup, note: one read pass, IOPS cap, group: dev, state: changed, risk: low}
  - {id: ani, label: anisette, note: own T3 thread, scope: out}
edges:
  - {from: cs, to: loki, state: changed, label: queries}
  - {from: wm, to: pg, state: removed, label: full scan per scrape}
  - {from: tpg, to: bk, state: same}
checks:
  - {node: opn, text: guest CPU under 0.7 cores for 1 h after the kill, status: open}
  - {node: cs, text: Loki query_range rate under 5/s; CrowdSec still parses pve and devvm sshd lines, status: open}
  - {node: mem, text: pswpout rate and compact_stall rate fall over 3 days; KSM still shares over 20 GiB, status: open}
  - {node: cron, text: each changed CronJob shows the new schedule and a successful last run, status: open}
  - {node: wm, text: Postgres rows read per second fall; wrongmove alerts stay quiet, status: open}
  - {node: tpg, text: full web test suite passes against the tmpfs Postgres; devvm w/s falls, status: open}
  - {node: bk, text: next nightly backup produces a valid gzip in one pass, status: open}
left_out:
  - Move the devvm disk to the SSD (single disk, no power-loss protection; the NVMe tier plan covers it)
  - Cut Windows10 vCPUs (Emil uses it; small gain)
  - Prune the T3 state database (chat history)
  - Grow zram (wait for the THP and KSM result first)
```

## Decisions

```decision
- question: Kill the two OPNsense grep processes left from the 2026-11-10 cutover?
  options:
    - {name: Kill now, chosen: true}
    - {name: Leave, note: 2 cores lost}
  why: they read /var/unbound/dev/random forever and do no work.
- question: CrowdSec journals sources for k8s-node and rpi-sofia sshd, which match 0 lines?
  options:
    - {name: Drop both, chosen: true}
    - {name: Ship those logs and keep the sources, note: more work, may not stop polling}
  why: they protect nothing today and cause about 50 Loki queries per second.
- question: Loki log level
  options:
    - {name: Keep info and re-check after the CrowdSec fix, chosen: true}
    - {name: Set warn, note: loses per-query lines}
  why: the per-query lines scale with the query rate.
- question: Host memory churn
  options:
    - {name: THP defrag defer+madvise, khugepaged defrag 0, slower ksmtuned; zram later, chosen: true}
    - {name: Same plus zram now, note: hides which change helped}
  why: compaction and KSM fight each other and push swap onto sdc.
- question: csi-leak-reconcile
  options:
    - {name: Every 15 min, skip VMs 100, 103, 220 and 300, chosen: true}
    - {name: Remove, note: leaks stop being cleaned}
  why: 0 slots cleaned in 33 days at 0.16 core.
- question: wrongmove_enrichment_backlog gauge
  options:
    - {name: Delete, chosen: true}
    - {name: Cache for 5 min}
  why: no alert, dashboard or code reads it.
- question: CronJob schedules
  options:
    - {name: "netsec-alerts */15, redis-acl-sync */10 (stale alert 30 min), ipv6-ban-widen */5, netsec-technitium */15, signup-passkey-sweep hourly, infra-ci-status */30, remove-offline suspended, deal-watch-exporter removed", chosen: true}
    - {name: Convert to long-running loops, note: more code for about 0.2 core}
  why: each job did little or no work in 7 days at its current rate.
- question: Jobs left unchanged
  options:
    - {name: "camera-cap, fixer-tick, immich-search-probe, net-worth-to-ha, wealthfolio daily-sync, lapi-reconcile", chosen: true}
    - {name: Slow them too, note: delays fixes, search and Apple Watch updates}
  why: each does real work or is a privacy safety net.
- question: Stale suspended CronJobs
  options:
    - {name: "Delete beads-dispatcher, beads-reaper, openclaw task-processor and memory-sync, tts chatterbox x4, webterminal-probe, aiostreams-stream-probe, servarr mam-*", chosen: true}
    - {name: Keep them suspended, note: dead code in Terraform}
  why: suspended since August.
- question: Woodpecker pipelines for the GitHub mirror
  options:
    - {name: Add a repo filter, chosen: true}
    - {name: Leave the forge guard alone, note: 76 idle pods a day}
  why: 76 pods a day that do nothing.
- question: realestate-crawler agent test runs
  options:
    - {name: Second test Postgres on tmpfs with fsync off, chosen: true}
    - {name: Land checks only, note: agents find failures later}
  why: test databases are disposable; the land checks already do this.
- question: T3 backup and devvm-cleanup
  options:
    - {name: One compressed pass, read IOPS cap, no du runs, weekly cache trim, chosen: true}
    - {name: Leave both jobs, note: two reads of 6.5 GB at full speed}
  why: the same 6.5 GB file is read twice each night.
- question: Nightly backups, which send 10-56 GB a night to the Synology
  options:
    - {name: "daily-backup skips 5 raw database volumes that have dumps (keeps garage-meta); offsite change list holds only changed files; new Garage dated folders are hard-linked on sda and the Synology", chosen: true}
    - {name: Chain claude-sessions backups on the previous one, note: "not taken: restores would need up to 7 backups"}
  why: about 70% of each night's bytes were data already backed up by another job.
- question: tts chatterbox CronJobs
  options:
    - {name: Leave them suspended in Terraform, chosen: true}
    - {name: Delete them, note: they are the only thing that starts chatterbox-tts}
  why: chatterbox_scheduling_enabled = true brings them back.
- question: anisette, failing jobs
  options:
    - {name: "anisette in its own T3 thread; acs-archive, chrome-service-backup, frame-sync-viktor as broken issues", chosen: true}
    - {name: Fix them in this pass, note: outside CPU and IO waste}
  why: they are faults, not waste.
```

## Order of work

```timeline
caption: Every step is a config change that a revert undoes
steps:
  - {when: done, what: kill the OPNsense grep processes, rollback: none needed}
  - {when: step 1, what: "infra: CrowdSec sources, CronJob schedules, stale jobs, deal-watch-exporter, remove-offline suspend, Woodpecker filter; apply each stack", rollback: git revert and apply}
  - {when: step 2, what: "pve-host.yml: THP, ksmtuned, csi-leak-reconcile; --check --diff, then apply", rollback: revert and re-run the playbook}
  - {when: step 3, what: "devvm.yml: T3 backup and devvm-cleanup; --check --diff, then apply", rollback: revert and re-run the playbook}
  - {when: step 4, what: "realestate-crawler: delete the gauge; add the tmpfs test Postgres and point TEST_DATABASE_URL at it", rollback: git revert}
  - {when: step 5, what: "open the anisette T3 thread and file 3 broken issues", rollback: none needed}
  - {when: step 6, what: "backups: daily-backup exclusions, change list, Garage hard links (commit 67d58fc5a)", rollback: git revert; scripts re-sync to the host}
  - {when: after 3 days, what: re-measure host CPU pressure, steal, swap-out and Loki volume; decide on zram, rollback: none needed}
```

## Configuration

```config
- {key: journals_sources, where: stacks/crowdsec/modules/crowdsec/journals.tf, old: "4 sources", new: "pve and devvm only"}
- {key: transparent_hugepage/defrag, where: playbooks/pve-host.yml, old: "madvise", new: "defer+madvise"}
- {key: khugepaged/defrag, where: playbooks/pve-host.yml, old: "1", new: "0"}
- {key: ksmtuned KSM_NPAGES_MAX, where: playbooks/pve-host.yml, old: "1250", new: "300"}
- {key: csi-leak-reconcile timer, where: playbooks/files/pve, old: "5 min, all VMs", new: "15 min, CSI VMs only"}
- {key: netsec-alerts schedule, where: stacks/netsec/main.tf, old: "* * * * *", new: "*/15 * * * *"}
- {key: netsec-technitium schedule, where: stacks/netsec/main.tf, old: "*/5 * * * *", new: "*/15 * * * *"}
- {key: redis-acl-sync schedule, where: stacks/redis, old: "* * * * *", new: "*/10 * * * *"}
- {key: IPv6 ban widening schedule, where: stacks/crowdsec/modules/crowdsec/main.tf, old: "*/2 * * * *", new: "*/5 * * * *"}
- {key: signup-passkey-sweep schedule, where: stacks/authentik, old: "*/15 * * * *", new: "0 * * * *"}
- {key: infra-ci-status schedule, where: stacks/ci-pipeline-health, old: "*/10 * * * *", new: "*/30 * * * *"}
- {key: remove-offline suspend, where: stacks/opportunistic-nodes/main.tf, old: "false", new: "true"}
- {key: TEST_DATABASE_URL, where: realestate-crawler web/.env.example, old: "port 5433, disk", new: "tmpfs test Postgres, fsync off"}
```

## Commands

```sh
homelab tf apply crowdsec
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff
homelab metrics query 'rate(node_pressure_cpu_waiting_seconds_total{instance="pve-node-r730"}[1d])'
```
