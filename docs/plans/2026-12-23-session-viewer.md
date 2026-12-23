---
status: done
plan: true
---

# Read every agent session in a browser

Past agent sessions are readable only through SQL or a terminal today. This plan adds Langfuse as the **Session viewer**: each person reads their own sessions turn by turn, with tool calls, subagents, tokens and cost.

<p class="swatches"><span style="--c:#a5d8ff">users</span> <span style="--c:#d0bfff">admins and our side</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

<details><summary>Summary</summary>
Langfuse runs in the cluster. It keeps its data in its own database on the Session store's server; the Session store stays the one lasting record. Plugins in Claude Code, pi and Codex send each session when a turn ends. Each recorded model call holds only what is new since the step before, so the copy stays near the size of the transcripts. Each person has an organisation; Viktor is in all of them.
</details>

## The whole system

Sessions enter only from inside. People read them through Authentik.

```excalidraw
[
  {"type": "rectangle", "id": "people", "x": 0, "y": 160, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Viktor, emo, Ivan\n(browser)", "fontSize": 16}},
  {"type": "rectangle", "id": "auth", "x": 290, "y": 160, "width": 200, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Cloudflare +\nAuthentik", "fontSize": 16}},
  {"type": "rectangle", "id": "inet", "x": 290, "y": 0, "width": 200, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Internet client", "fontSize": 16}},
  {"type": "rectangle", "id": "devvm", "x": 0, "y": 360, "width": 200, "height": 100, "backgroundColor": "#d0bfff", "label": {"text": "devvm\nClaude Code, pi, Codex\n+ Langfuse plugins", "fontSize": 15}},
  {"type": "rectangle", "id": "zone", "x": 580, "y": -30, "width": 520, "height": 520, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 594, "y": -20, "text": "Cluster", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "stores", "x": 860, "y": 20, "width": 220, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "Postgres\nGarage bucket\nown Valkey", "fontSize": 15}},
  {"type": "rectangle", "id": "lf", "x": 620, "y": 160, "width": 200, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Langfuse\nweb + worker", "fontSize": 16}},
  {"type": "rectangle", "id": "ch", "x": 880, "y": 150, "width": 180, "height": 110, "backgroundColor": "#e9ecef", "label": {"text": "ClickHouse\nclaude | netsec\nlangfuse", "fontSize": 15}},
  {"type": "rectangle", "id": "intake", "x": 620, "y": 370, "width": 200, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Intake host\nLAN only", "fontSize": 16}},
  {"type": "rectangle", "id": "agents", "x": 880, "y": 370, "width": 180, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "claude-agent-\nservice", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "people"}, "end": {"id": "auth"}, "strokeColor": "#1971c2", "label": {"text": "HTTPS", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "auth"}, "end": {"id": "lf"}, "strokeColor": "#1971c2", "label": {"text": "UI", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "inet"}, "end": {"id": "lf"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "/api/public", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "devvm"}, "end": {"id": "intake"}, "strokeColor": "#2f9e44", "label": {"text": "traces", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "intake"}, "end": {"id": "lf"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "agents"}, "end": {"id": "lf"}, "strokeColor": "#2f9e44", "label": {"text": "traces", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "lf"}, "end": {"id": "ch"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "lf"}, "end": {"id": "stores"}, "strokeColor": "#495057"}
]
```

## Who sees what

One organisation per person. Viktor is a member of all four.

```excalidraw
[
  {"type": "rectangle", "id": "v", "x": 0, "y": 120, "width": 180, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "Viktor", "fontSize": 18}},
  {"type": "rectangle", "id": "e", "x": 0, "y": 240, "width": 180, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "emo", "fontSize": 18}},
  {"type": "rectangle", "id": "i", "x": 0, "y": 360, "width": 180, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "Ivan", "fontSize": 18}},
  {"type": "rectangle", "id": "oa", "x": 420, "y": 0, "width": 240, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "Agents org", "fontSize": 18}},
  {"type": "rectangle", "id": "ow", "x": 420, "y": 120, "width": 240, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "wizard org", "fontSize": 18}},
  {"type": "rectangle", "id": "oe", "x": 420, "y": 240, "width": 240, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "emo org", "fontSize": 18}},
  {"type": "rectangle", "id": "oi", "x": 420, "y": 360, "width": 240, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "ivanpetrov org", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "oa"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "ow"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "oe"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "oi"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "e"}, "end": {"id": "oe"}, "strokeColor": "#1971c2"},
  {"type": "arrow", "start": {"id": "i"}, "end": {"id": "oi"}, "strokeColor": "#1971c2"}
]
```

## Backfill and rebuild

The Session store names each transcript, and writes back any file deleted from disk. The plugin replays it as its owner, under the ingest's disk limit.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 280, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "1. Session store lists\nsessions of the last 30 days", "fontSize": 15}},
  {"type": "rectangle", "id": "s2", "x": 360, "y": 0, "width": 280, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "2. Plugin replays each file\nas its user, 60 IOPS", "fontSize": 15}},
  {"type": "rectangle", "id": "s3", "x": 720, "y": 0, "width": 280, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. Session viewer\nskips what it has", "fontSize": 15}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "text", "x": 0, "y": 110, "text": "a file deleted from disk is\nwritten back from the store first", "fontSize": 16, "strokeColor": "#495057"}
]
```

| Stage | Done when |
|---|---|
| 1. Stores | Langfuse's user reaches only its database; ingest and netsec still work |
| 2. Langfuse | Viktor signs in; `/api/public` is refused from the internet |
| 3. Organisations | four organisations, keys in Vault |
| 4. devvm | a new session of each program shows within 2 minutes |
| 5. Agents | a fixer job shows in Agents |
| 6. Backfill | 30-day session counts match within 2%; a second run adds nothing |
