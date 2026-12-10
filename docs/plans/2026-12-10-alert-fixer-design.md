---
status: draft
plan: true
---

# Every firing alert gets an agent that fixes its root cause

An agent now looks at every warning and critical alert. It fixes the root cause, silences an outside outage, or opens a T3 thread for Viktor.

<p class="swatches"><span style="--c:#d0bfff">admins and our side</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#d3f9d8">a part inside it</span> <span style="--c:#ffd8a8">outside service</span></p>

<details><summary>Summary</summary>
The alert fixer polls Alertmanager every 2 minutes.
It runs one agent at a time over the alerts that fire.
The agent fixes, silences, or hands over to a T3 thread.
No Forgejo issues: the fixer keeps its own record.
</details>

## The whole system

The fixer pulls alerts. Nothing pushes to it, so a lost webhook loses nothing.

```excalidraw
[
  {"type": "rectangle", "id": "am", "x": 0, "y": 60, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Prometheus, Loki ruler\nAlertmanager", "fontSize": 16}},
  {"type": "rectangle", "id": "notify", "x": 0, "y": 260, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "notify page\nAgent: on/off", "fontSize": 16}},
  {"type": "rectangle", "id": "zone", "x": 300, "y": 0, "width": 380, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 314, "y": 10, "text": "claude-agent-service pod", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "fixer", "x": 340, "y": 60, "width": 300, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "alert fixer\nqueue + record (JSON)", "fontSize": 16}},
  {"type": "rectangle", "id": "run", "x": 340, "y": 260, "width": 300, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "agent run\nalert-fixer, Opus", "fontSize": 16}},
  {"type": "rectangle", "id": "forgejo", "x": 780, "y": 0, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "infra master\nthen CI applies", "fontSize": 16}},
  {"type": "rectangle", "id": "amsil", "x": 780, "y": 160, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Alertmanager\nsilence, max 14 d", "fontSize": 16}},
  {"type": "rectangle", "id": "t3", "x": 780, "y": 320, "width": 220, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "devvm T3 thread\nfor Viktor", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fixer"}, "end": {"id": "am"}, "strokeColor": "#495057", "label": {"text": "poll 2 min", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fixer"}, "end": {"id": "notify"}, "strokeColor": "#495057", "label": {"text": "switched off?", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fixer"}, "end": {"id": "run"}, "strokeColor": "#495057", "label": {"text": "/execute", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "run"}, "end": {"id": "forgejo"}, "strokeColor": "#2f9e44", "label": {"text": "fixed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "run"}, "end": {"id": "amsil"}, "strokeColor": "#2f9e44", "label": {"text": "outside cause", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fixer"}, "end": {"id": "t3"}, "strokeColor": "#6741d9", "label": {"text": "stuck: ssh t3-escalate", "fontSize": 16}}
]
```

## One alert, start to end

Each alertname is in one state at a time. Only the fixer moves it.

```excalidraw
[
  {"type": "rectangle", "id": "q", "x": 0, "y": 0, "width": 180, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "queued", "fontSize": 18}},
  {"type": "rectangle", "id": "r", "x": 260, "y": 0, "width": 180, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "running", "fontSize": 18}},
  {"type": "rectangle", "id": "done", "x": 560, "y": 0, "width": 220, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "fixed / silenced /\ncleared", "fontSize": 16}},
  {"type": "rectangle", "id": "esc", "x": 560, "y": 160, "width": 220, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "escalated", "fontSize": 18}},
  {"type": "rectangle", "id": "idle", "x": 260, "y": 160, "width": 180, "height": 70, "backgroundColor": "#ffffff", "label": {"text": "idle", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "q"}, "end": {"id": "r"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "r"}, "end": {"id": "done"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "r"}, "end": {"id": "esc"}, "strokeColor": "#6741d9", "label": {"text": "stuck", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "r"}, "end": {"id": "q"}, "strokeColor": "#495057", "label": {"text": "deferred", "fontSize": 16}, "x": 260, "y": 60, "points": [[0, 0], [-80, 0]]},
  {"type": "arrow", "start": {"id": "done"}, "end": {"id": "idle"}, "strokeColor": "#495057", "label": {"text": "alert resolves", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "esc"}, "end": {"id": "idle"}, "strokeColor": "#495057", "label": {"text": "alert resolves", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "idle"}, "end": {"id": "q"}, "strokeColor": "#495057", "label": {"text": "fires", "fontSize": 16}}
]
```

| Rule | Value |
|---|---|
| Source | Firing alerts from Prometheus and the Loki ruler, not from Alertmanager, whose API takes forged alerts. Alertmanager only says which are silenced or inhibited. |
| Which alerts | Every `warning` and `critical` alert that is not silenced, inhibited or switched off. `info` never. `AlertFixer*` never, to stop a loop. |
| Agent input | Alertname, severity and labels. A label value that is not plain `[A-Za-z0-9._:/@-]`, max 80 characters, is replaced by its length. No annotations. The last 3 records per alertname. |
| Batch | One run at a time, up to 10 alertnames, the oldest attempt first. A run waits while an issue fixer run holds infra. |
| No repeats | A queued, running, watching or escalated alertname is not queued again. A new instance of a watched alert queues it. |
| Gone | An alert is gone after 3 polls in a row without it. A failed poll counts as no data. |
| Verdict | One JSON verdict per alertname: `fixed`, `silenced`, `cleared`, `deferred` or `stuck`. A missing verdict counts as `deferred`. |
| Fixed | The fix is pushed and CI is green. The fixer watches until the time the agent gave, at most 8 days. Still firing then: queued again. |
| Silenced | For a cause outside our systems, at most 14 days. The fixer, not the agent, creates it, with exact matchers on each instance's labels. |
| Escalate | The second `fixed` or `silenced` in a row that did not hold, 3 `cleared` or `deferred` in 24 h, `stuck`, or 2 failed runs. |
| Run limit | 3 h of execution. A job lost to a pod restart starts again, up to 3 times, and does not count as a failure. |
| Escalation | One T3 thread per run in the infra project, on Opus, started by the forced command `t3-escalate`. |
| Pushes | `git pull --rebase` before each push. Job workspaces use the infra `.githooks`, which run gitleaks. |

## Parts

| Part | Where | Work |
|---|---|---|
| Alert fixer | `claude-agent-service` `app/alert_fixer/` | Poller, JSON record on `/persistent` (atomic writes, one writer), dispatch, verdicts, silences, `/metrics`, SSH escalation. On only where `ALERT_FIXER_ENABLED=1`. |
| Agent | infra `.claude/agents/alert-fixer.md` | Playbook: root cause first, silence rules, commit hygiene, CI watch, verdict. |
| Switch | infra `stacks/notify/files` | The Issue switch becomes an Agent switch, on by default. `issues.py` and its Forgejo token go. |
| Thread opener | infra `scripts/t3-escalate`, `playbooks/devvm.yml` | A wizard SSH key locked to this one command. It runs `t3 thread start`. |
| Wiring | infra `stacks/claude-agent-service`, `stacks/monitoring` | SSH key from Vault, env, `AlertFixerStalled` rule. |
