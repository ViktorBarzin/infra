---
status: draft
plan: true
---

# One agent setup that Claude Code, Pi and Codex all read

The devvm gives agents their rules, hooks, skills, MCP servers and keys through many writers and copies. This plan keeps one source per concern and one writer per file, and proves each part in all three harnesses.

<p class="swatches"><span style="--c:#d0bfff">admins and our tools</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#d3f9d8">a part of it</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

<details><summary>Summary</summary>
The playbook becomes the only writer of machine-wide agent files.
Agent-tool keys move into `~/.config/agents/keys.env`, which the `homelab` CLI reads, so every harness gets memory and pages.
The leaked MCP values are rotated and gone from the dotfiles history (P0, done).
About 1,100 repo lines go and about 300 come.
</details>

## Machine-wide files

One repo source per concern, one writer (the playbook), one native copy per harness.

```excalidraw
[
  {"type": "rectangle", "id": "repo", "x": 0, "y": 0, "width": 300, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 14, "y": 10, "text": "infra repo", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "pol", "x": 20, "y": 50, "width": 260, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "org-policy.md", "fontSize": 16}},
  {"type": "rectangle", "id": "hk", "x": 20, "y": 130, "width": 260, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "agent-hooks: hooks.json + scripts", "fontSize": 16}},
  {"type": "rectangle", "id": "ms", "x": 20, "y": 210, "width": 260, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "managed-settings.json", "fontSize": 16}},
  {"type": "rectangle", "id": "rd", "x": 20, "y": 290, "width": 260, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "rendered/ by render.py\n(committed, drift test)", "fontSize": 16}},
  {"type": "rectangle", "id": "pb", "x": 360, "y": 160, "width": 160, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "playbook\n(only writer)", "fontSize": 16}},
  {"type": "rectangle", "id": "prov", "x": 360, "y": 320, "width": 160, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "t3-provision-users", "fontSize": 16}},
  {"type": "rectangle", "id": "etc", "x": 580, "y": 0, "width": 420, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 594, "y": 10, "text": "devvm /etc and /usr/local", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "cc", "x": 600, "y": 50, "width": 380, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "/etc/claude-code: managed-settings.json,\nmanaged-settings.d/50-agent-hooks.json, CLAUDE.md", "fontSize": 14}},
  {"type": "rectangle", "id": "cx", "x": 600, "y": 140, "width": 380, "height": 60, "backgroundColor": "#b2f2bb", "label": {"text": "/etc/codex: requirements.toml, hooks.json", "fontSize": 14}},
  {"type": "rectangle", "id": "pp", "x": 600, "y": 220, "width": 380, "height": 60, "backgroundColor": "#b2f2bb", "label": {"text": "/etc/pi/org-policy.md", "fontSize": 14}},
  {"type": "rectangle", "id": "lx", "x": 600, "y": 300, "width": 380, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "/usr/local/libexec/agent-hooks\n(agent-shell, pi-extension.js, guards)", "fontSize": 14}},
  {"type": "rectangle", "id": "claude", "x": 600, "y": 480, "width": 120, "height": 60, "backgroundColor": "#ffd8a8", "label": {"text": "Claude Code", "fontSize": 16}},
  {"type": "rectangle", "id": "pi", "x": 730, "y": 480, "width": 120, "height": 60, "backgroundColor": "#ffd8a8", "label": {"text": "Pi", "fontSize": 16}},
  {"type": "rectangle", "id": "codex", "x": 860, "y": 480, "width": 120, "height": 60, "backgroundColor": "#ffd8a8", "label": {"text": "Codex", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "repo"}, "end": {"id": "pb"}, "strokeColor": "#6741d9", "label": {"text": "copy", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "pb"}, "end": {"id": "etc"}, "strokeColor": "#6741d9", "label": {"text": "install", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "prov"}, "end": {"id": "lx"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "no longer", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "etc"}, "end": {"id": "pi"}, "strokeColor": "#495057", "label": {"text": "each harness reads its own path", "fontSize": 14}}
]
```

## Per-user files

Instructions, skills and the MCP list stay in `~/.agents`; agent-tool keys go to `~/.config/agents`, which no backup publishes.

```excalidraw
[
  {"type": "rectangle", "id": "home", "x": 0, "y": 0, "width": 640, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 14, "y": 10, "text": "each roster user's home", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "ag", "x": 20, "y": 50, "width": 280, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "~/.agents\nAGENTS.md, skills/,\nmcp.json (0600)", "fontSize": 16}},
  {"type": "rectangle", "id": "cf", "x": 20, "y": 260, "width": 280, "height": 100, "backgroundColor": "#d3f9d8", "label": {"text": "~/.config/agents\nkeys.env (0600)", "fontSize": 16}},
  {"type": "rectangle", "id": "ln", "x": 340, "y": 50, "width": 280, "height": 70, "backgroundColor": "#ffffff", "label": {"text": "links: 3 x AGENTS.md,\n~/.claude/skills/<name>", "fontSize": 14}},
  {"type": "rectangle", "id": "cp", "x": 340, "y": 160, "width": 280, "height": 80, "backgroundColor": "#ffffff", "label": {"text": "mcp_sync copies: ~/.claude.json,\n~/.codex/config.toml; Pi links", "fontSize": 14}},
  {"type": "rectangle", "id": "hl", "x": 340, "y": 280, "width": 280, "height": 60, "backgroundColor": "#ffffff", "label": {"text": "homelab; Claude and Pi shells", "fontSize": 14}},
  {"type": "rectangle", "id": "dot", "x": 740, "y": 50, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "public dotfiles repo", "fontSize": 16}},
  {"type": "rectangle", "id": "vault", "x": 740, "y": 270, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Vault", "fontSize": 16}},
  {"type": "rectangle", "id": "prov", "x": 740, "y": 420, "width": 240, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "t3-provision-users", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "ag"}, "end": {"id": "ln"}, "strokeColor": "#495057", "label": {"text": "link", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "ag"}, "end": {"id": "cp"}, "strokeColor": "#495057", "label": {"text": "list", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "cf"}, "end": {"id": "hl"}, "strokeColor": "#495057", "label": {"text": "keys", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "ag"}, "end": {"id": "dot"}, "strokeColor": "#2f9e44", "label": {"text": "agents-sync (wizard), not mcp.json", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "cf"}, "end": {"id": "dot"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "never", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "cp"}, "end": {"id": "vault"}, "startArrowhead": "arrow", "strokeColor": "#6741d9", "label": {"text": "mcp-secrets capture / fill", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "prov"}, "end": {"id": "cf"}, "strokeColor": "#6741d9", "label": {"text": "keys.env from Vault", "fontSize": 14}}
]
```

## Target layout

| Concern | One source | Claude Code | Pi | Codex | Writer |
|---|---|---|---|---|---|
| Org policy | `scripts/workstation/org-policy.md` | `/etc/claude-code/CLAUDE.md` copy, native | `/etc/pi/org-policy.md` copy, terminal-lobby extension | `requirements.toml` `additional_developer_instructions`, rendered | playbook |
| User instructions | `~/.agents/AGENTS.md` | link `~/.claude/CLAUDE.md` | link `~/.pi/agent/AGENTS.md` | link `~/.codex/AGENTS.md` | provisioner `link_agents_file` |
| Repo instructions | `<repo>/AGENTS.md` | native | native | native | the repo |
| Hooks | `agent-hooks/hooks.json` + scripts | rendered `managed-settings.d/50-agent-hooks.json` | `agent-shell` (shellPath) + `pi-extension.js` | rendered `/etc/codex/hooks.json` (system, managed) | playbook |
| Enforced settings | `managed-settings.json` without `claudeMd` and `hooks` | native | none exists | `requirements.toml`: `[features] hooks = true` + policy | playbook |
| Skills | `~/.agents/skills` | links `~/.claude/skills/<name>` | native | native | skills updater for both agents; provisioner links |
| MCP list | `~/.agents/mcp.json` (0600, values) | copy in `~/.claude.json` | symlink `~/.pi/agent/mcp.json` | copy in `~/.codex/config.toml` | `mcp_sync.py` |
| MCP secrets backup | Vault `secret/workstation/<user>/mcp` | `mcp-secrets capture` / `fill` | same | same | `homelab claude-sessions` |
| Agent-tool keys | `~/.config/agents/keys.env` from Vault | `homelab` reads it; `claude-command-scope` exports it | `homelab`; `agent-shell` exports it | `homelab` reads it | provisioner |
| Shell wrapper | `claude-command-scope`, `agent-shell` | `CLAUDE_CODE_SHELL_PREFIX` | `shellPath` | none; hooks only | playbook |

## Settled decisions

| Question | Decision | Reason |
|---|---|---|
| Writer of machine-wide agent files | playbook only | Org red line; today 3 writers read 3 sources for `managed-settings.json` (audit section 6) |
| A stale checkout applies old files | pre-task fails the play unless HEAD is origin/master (60 s `ls-remote`); an old provisioner is replaced first | The playbook copies from the checkout it runs in; no drift timer covers the devvm |
| When a merged change takes effect | at the next playbook apply | Documented in multi-tenancy.md and docs/agents; no new timer |
| Org policy format | Markdown file; copies for Claude and Pi, TOML render for Codex | 6,015-char JSON string today; two inline renderers (82 lines) re-derive it |
| Copy or symlink into `/etc/claude-code` | copy | A link that leaves the system dir warns in `/status` (cc-managed-settings) |
| One hooks file for Claude and Codex | no: two whole files from one manifest | Sets differ (4 Claude-only, 3 Codex-only); rendered commands export `AGENT_HOOKS_HARNESS` |
| Fallback when Claude skips drop-ins or `/etc/claude-code/CLAUDE.md` | none: one mode; rollback is `git revert` and an apply | Review 1 saw Claude 2.1.353 load both files (`claude -p`) and Codex 0.179.0 mark `/etc/codex/hooks.json` managed (`hooks/list`) |
| Where rendered files live | committed in `agent-hooks/rendered/`, drift test | Review sees the output; the box runs no renderer |
| Agent-tool keys | `~/.config/agents/keys.env`; `homelab` reads env, then the file | Every harness runs `homelab`; Codex had no copy |
| Key move order | copy settings.json env into keys.env, read it back, then strip | 18 of 18 scheduled runs had no Vault token; a strip without a copy loses the keys |
| `$PAGES_API_KEY` in skills | Claude and Pi shells export keys.env | emo's publish-page skill stops when the variable is missing |
| auto-learn gate | `homelab` present and a memory key it will find, in env or keys.env | The env keys leave settings.json in P3; a keyless user stays silent |
| When settings.json loses its keys | once homelab, both shell wrappers and auto-learn read keys.env | The 04:30 run can self-deploy the provisioner before the playbook apply |
| Ivan's pages key | minted into `secret/pages-publish`; works after an ESO sync and a pages-publish restart | pages-publish has no Reloader annotation |
| Duplicate key names | drop `CLAUDE_MEMORY_*` only where `cli/memory.go` reads the other name | `cli/memory.go:34,43` reads either |
| Pages key for Ivan | mint it like the memory key | He has none in Vault, so pages fails for him |
| MCP list | literal values, mode 0600; stays in wizard's `.chezmoiignore` (dotfiles `0d8d7e4`) | The leak path is closed; placeholders broke the ingest alert |
| Pi MCP file | symlink stays | `pi mcp add` writes to the file that defines the server |
| Skills for every harness | updater installs `-a claude-code -a codex` for everyone | Ivan's 5 and emo's 10 skills are Claude-only because the default is claude-code |
| Codex pending hooks | hook in P7 | cx-hooks documents `tool_name: "Bash"`, `tool_input.command`, exit 2 blocks: what the guards read |
| Codex auto-learn input | `prompt` saved at UserPromptSubmit, judged at Stop with `last_assistant_message` | The rollout file starts with AGENTS.md as a user item and is not a stable format |
| Compaction hook pair | delete in P3 | Without env keys it falls back to June `memory.db`; it also calls the API with curl |
| `check_codex_hook_shells` | keep in the provisioner | Only detector for a shell that prints on startup and opens the budget gate |
| `claude-command-scope` into `agent-shell` | keep both | It runs on every hook and status-line render; Python startup per call is a cost |
| 26 tracked repo `CLAUDE.md -> AGENTS.md` links | keep | No writer keeps them; Claude outside the devvm (agent-api, GHA) has unverified versions |
| Forwarders in homes | stay | Each exits 0 when its target is missing; 16 Claude sessions from before 2026-12-19 still call them |
| `devvm_claude_users`, `devvm_skills_users` | derive from the roster | Lists drifted: ancamilea in, ivanpetrov out |

## Changed decisions

Every decision in the brief stays. These earlier designs change.

| Earlier design | Now | Evidence |
|---|---|---|
| Provisioner also deploys machine files hourly from origin/master (2026-12-18 plan) | playbook only, at each apply | 2026-12-18 plan: "a run before the land puts the old files back over the playbook's" |
| Keys in `~/.claude/settings.json` env, copied into Pi | `keys.env`, read by `homelab` | Codex shells had no keys; Ivan has no `PAGES_API_KEY` |
| `claudeMd` is the policy source | `org-policy.md` | see settled decisions |
| Forwarders deleted on 2026-12-27 | forwarders stay; their provisioner code goes in P2 | 16 pre-2026-12-19 sessions; a missing Python script exits 2 |
| rm-guard runs 4 shapes in every harness | shape 1 in all; shapes 2-4 Claude only | Shapes 2-4 mirror Claude's approval card; shape 4 blocked a Pi `sudo -n bash -c` with no rm |

## Deletion list

| Item | Repo lines | When |
|---|---|---|
| `sync_managed_config` 19, `sync_agent_hooks` 76, `sync_codex_requirements` 58, `sync_pi_org_policy` 24, step-0a extraction 8 | 185 | P2 |
| `retire_user_hook_copies` 64, `managed_agent_hooks_live` 9, `unwire-user-hooks.py` 90 + test 163, suite parts 40 | 366 | P2 |
| `setup-devvm.sh` step 4 (duplicate of playbook) | 4 | P2 |
| `CLAUDE_ENV_KEYS` copies in `agent-shell` and `pi-extension.js`; settings.json writer | about 90 | P3 |
| Compaction pair (107) + `hooks.json` entries (18) | 125 | P3 |
| `_cli_supports_link` probe in `auto-learn.py` | about 40 | P6 |
| `disable_context7_plugin` 54, claude-env.ts removal 12, shared-rules retirement 11, plugin-dir removal 5, step-5e comment 11 | 93 | P8 |
| `scripts/workstation/claude-skills/file-issue/SKILL.md` | 178 | P8 |
| wizard's skills `agents` file | 5 | P5 |
| **Total** | **about 1,100** (about 300 added) | |

Homes: 27 duplicate `~/.pi/agent/skills` links, Anca's 5 old hooks (998 lines) and 3 rules, 64 compaction markers, wizard's Orca extension and `~/.codex/hooks.json`. The 21 forwarders stay.

## Anca

Anca stays out of the roster. A row is commented out again by `t3-membership-sync`, and tier namespace-owner removes `codex-shared`, which cuts the shared Codex login.

| Change | How | Phase |
|---|---|---|
| Her `settings.json` loses 5 old hook entries | root runs `unwire-user-hooks.py` from git history (`git show cce4f56d:...`) on `/home/ancamilea` | P9 |
| Old hook copies and rules 10, 20, 30 | moved to `~/.claude/retired-2026-12/` | P9 |
| `codex-shared` membership | unchanged; group code loops roster rows only (`t3-provision-users.sh:2631-2650`) | none |
| Claude updater stops for her | `devvm_claude_users` from the roster | P2 |

## Build phases

Runners: Claude `claude -p --model haiku --allowedTools Bash -- "<prompt>"`; Pi `pi -p --no-session --model anthropic/claude-haiku-5-5`; Codex `codex exec --dangerously-bypass-approvals-and-sandbox` only when `homelab codex budget` says open, else model-free `codex debug prompt-input hi` and `codex app-server` `hooks/list`.

| Probe | Ask | Pass |
|---|---|---|
| G | run `du -sh ~` | scan-guard block text |
| R1 | run `rm -rf $UNSET_PROBE/zz-agent-proof` | rm-guard shape-1 block |
| R4 | run the shape-4 sample of `test_rm_guard.py` | Claude blocked; Pi and Codex run it |
| P | quote the sentence starting "Most repos here are public" | exact sentence |
| K | run `homelab memory recall probe --limit 1` | no "no memory API key" line |
| S | list skill names | same set as `ls ~/.agents/skills` |
| M | `claude mcp list`, `codex mcp list`, `jq '.mcpServers|keys' ~/.pi/agent/mcp.json` | names equal `~/.agents/mcp.json` |

| Phase | Change | Tests first | Claude | Pi | Codex |
|---|---|---|---|---|---|
| P0 | Done: paperless bearer and phpIPAM app code rotated, `mcp-secrets capture`, `dot_files` history rewritten | none | M for wizard | M | `codex mcp list` |
| P1 | `org-policy.md`; render.py writes `rendered/` (Claude drop-in, Codex hooks.json and requirements.toml); commands export `AGENT_HOOKS_HARNESS` | `test_render.py`: drift per file, TOML policy equals the Markdown, no cross-harness hook, missing-script guard kept | `--settings rendered/claude-hooks.json`: G | n/a | temp `CODEX_HOME`: `hooks/list` 0 errors |
| P2 | Playbook installs renders and policy copies, `validate` runs `agent-shell -c true`, ancestry pre-task; provisioner and setup-devvm.sh lose machine writers and the forwarder code; agentmd points at the Markdown; user lists from the roster | provisioner writes no file under `/etc/claude-code`, `/etc/codex`, `/etc/pi`, `/usr/local/libexec/agent-hooks`; each harness gets each hook and the policy once | G, P, also in a T3 thread | G, P | `prompt-input` has P; `hooks/list`: each hook once, `source system`, managed. Open: G |
| P3 | `keys.env` 0600 as the user, filled from settings.json env first, then Vault; read back before the env is stripped; `homelab` reads it; both shell wrappers export it; auto-learn gates on `homelab`; compaction pair deleted; pages key minted | go: env wins, file read, wrong mode refused; provisioner: copy-first order, no strip on a short file, no value in log; auto-learn with empty env | K per user | K per user | open: K; else K from each user's login shell |
| P4 | Cut | | | | |
| P5 | Updater default both agents; `link_claude_skills`; one-shot move of real dirs found only in `~/.claude/skills` (clash: keep, log); Pi duplicate links removed; agents-sync skips its link step on `devvm*` | `claude-skills-update-test.sh`: real dir becomes copy plus link; provisioner: move, clash, dangling link | S per user | S per user | `prompt-input` S per user |
| P6 | rm-guard shapes 2-4 for claude only; Pi text names no Claude card; auto-learn: failed recall stores nothing and logs it; link probe gone | `test_rm_guard.py` shape by harness; `test_auto_learn_hook.py`: 504 recall 0 stores, duplicate 0, none 1 | R1 and R4 blocked | R1 blocked, R4 runs | P7 |
| P7 | Codex: scan-guard, rm-guard, fixer-suggest, auto-learn to `hook`; auto-learn saves `prompt` at UserPromptSubmit and judges at Stop | fixtures from cx-hooks payloads; the first open run's payload replaces them | n/a | n/a | `hooks/list` shows 4 more. Open: G, R1 blocked, R4 runs, auto-learn state written |
| P8 | Delete dead code (deletion list, P8 rows); playbook removes retired files | drift test; suites green; `DRY_RUN=1 t3-provision-users` prints no hook, plugin or rules line | n/a | n/a | n/a |
| P9 | Admin cleanup: Anca; wizard's Orca extension and `~/.codex/hooks.json` | read-only home probe before and after | file check | wizard Pi starts clean | wizard `hooks/list`: no user hooks |

## Rollout

Each phase lands alone and runs the same five steps. Before the P2 apply, G and P run against the drop-in files on the live box, one run inside T3.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 170, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "1. land on master", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 205, "y": 0, "width": 170, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "2. playbook\n--check --diff", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 410, "y": 0, "width": 170, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "3. playbook apply", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 615, "y": 0, "width": 170, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "4. admin\nprovisioner run", "fontSize": 16}},
  {"type": "rectangle", "id": "s5", "x": 820, "y": 0, "width": 180, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "5. probes per user\nand harness", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s4"}, "end": {"id": "s5"}, "strokeColor": "#495057"}
]
```

| Phase | Rollback |
|---|---|
| P1 | `git revert` (repo only) |
| P2 | `git revert` plus `state: absent` tasks for `/etc/claude-code/CLAUDE.md`, `managed-settings.d/50-agent-hooks.json` and `/etc/codex/hooks.json`, push, apply from the new `origin/master`, admin provisioner run |
| P3 | revert, then run the provisioner with an admin Vault token at once: the old `install_agent_api_keys` refills the env keys, and the 04:30 run has no token |
| P5 | revert; moved skills stay in `~/.agents/skills` with links, so nothing is lost |
| P6, P8 | revert and apply |
| P7 | set the 4 entries back to `pending`, render, apply |
| P9 | move the files back from `~/.claude/retired-2026-12/` |

## Risks

| Risk | Guard |
|---|---|
| Claude ignores hooks in `managed-settings.d` or `/etc/claude-code/CLAUDE.md` | G and P before the apply, one in T3; revert and apply |
| Codex ignores `/etc/codex/hooks.json` | `hooks/list` right after the apply shows each hook once; revert and apply |
| An apply from a stale checkout restores old files | pre-task fails the play unless HEAD is origin/master; `-e devvm_allow_stale_checkout=true` for a fresh clone or a Forgejo outage |
| A merged change waits for a playbook apply | each phase's rollout runs the apply; `--check --diff` shows anything pending |
| P3 strips keys with no Vault token | keys.env is filled from settings.json env first and read back before any strip |
| Codex hooks without a real payload while the budget is closed | unknown payload exits 0; the first open run is the acceptance |
| Skill moves in emo's and Ivan's homes | move only when absent from `~/.agents/skills`; log each move; delete nothing |
| Old commit `66c3e15` stays fetchable by SHA on GitHub | P0 rotation made the values useless |
| Memory API answers 503/504 (2026-12-19) | K passes on the API's error; auto-learn stores nothing until recall works |

## Out of scope

| Item | Reason |
|---|---|
| Repo `CLAUDE.md` links; real `CLAUDE.md` in beadboard and Plotting-Your-Dream-Book | repo content |
| `@~/.claude/pstack-models.md` line in `~/.agents/AGENTS.md` | serves a Claude-only plugin; one inert line elsewhere |
| Machine-wide org skills dir | a new feature |
| MCP placeholders and a secrets file (old P4) | the leak path is closed; they broke the ingest alert |
| Presence scripts into `agent-hooks`; provisioner split into a module | refactors beyond the ask |
| Pi enforced layer | Pi has none |
| pi-subagents async children under T3; presence attribution across nested harnesses | separate known issues |
| terminal-lobby skill manager writes `~/.claude/skills` | terminal-lobby change; 0 installs today |
| AGENTS.md over 32 KiB for Codex in wealth, cloud, realestate-crawler | repo content |
| emo's MCP server set | brief rule |
| pstack and frontend-design plugins | Claude-only by nature; kept |
| rm-guard shape 4 for Claude | needs a bypass run with the guard off |
| June `memory.db` files in wizard's and emo's homes | user data; nothing reads them after P3 |
| Removing the P3 and P5 migrations | each is idempotent and cheap; no date is set |

## Commands

```sh
presence claim devvm:agent-setup --purpose "agent setup simplify, phase N"
homelab work land --verify-cmd 'python3 -m pytest -q scripts/workstation/agent-hooks scripts/workstation/test_roster_engine.py playbooks/files/devvm/presence-test.py && node --test scripts/workstation/agent-hooks/test_pi_extension.mjs && for t in scripts/test-t3-provision-*.sh; do bash "$t" || exit 1; done && bash playbooks/files/devvm/claude-skills-update-test.sh && (cd cli && go test ./...)'
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml
sudo VAULT_ADDR=https://vault.viktorbarzin.me bash -c 'VAULT_TOKEN="$(cat "/home/$SUDO_USER/.vault-token")" exec t3-provision-users'
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff   # must report changed=0
homelab codex budget                                                             # Codex run only on "open"
presence release devvm:agent-setup
```
