---
status: draft
plan: true
---

# One copy of the agent hooks and MCP servers for Claude, Pi and Codex

Claude Code has guards, memory hooks and MCP servers that Pi and Codex lack. This plan keeps one copy of each, and all three harnesses use that copy.

<p class="swatches"><span style="--c:#a5d8ff">users</span> <span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

<details><summary>Summary</summary>
One manifest says which hook runs on which event for which harness.
The playbook installs the hook scripts once, machine-wide.
Each user has one MCP server list. The harness files are copies made from it.
All users get the change at the same time.
</details>

## Hooks: one manifest, three harnesses

The manifest and the scripts exist once. Each harness reads them in its own way.

```excalidraw
[
  {"type": "rectangle", "id": "repo", "x": 0, "y": 120, "width": 220, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "infra repo\nscripts/workstation/agent-hooks", "fontSize": 16}},
  {"type": "rectangle", "id": "box", "x": 300, "y": 0, "width": 340, "height": 340, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 314, "y": 10, "text": "devvm, machine-wide", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "man", "x": 350, "y": 60, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "hooks.json manifest", "fontSize": 18}},
  {"type": "rectangle", "id": "scripts", "x": 350, "y": 220, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "hook scripts\n/usr/local/libexec/agent-hooks", "fontSize": 16}},
  {"type": "rectangle", "id": "claude", "x": 760, "y": 0, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Claude\nmanaged-settings.json", "fontSize": 16}},
  {"type": "rectangle", "id": "codex", "x": 760, "y": 130, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Codex\nrequirements.toml", "fontSize": 16}},
  {"type": "rectangle", "id": "pi", "x": 760, "y": 260, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Pi\nagent-hooks extension", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "repo"}, "end": {"id": "man"}, "strokeColor": "#6741d9", "label": {"text": "playbook", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "repo"}, "end": {"id": "scripts"}, "strokeColor": "#6741d9", "label": {"text": "playbook", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "man"}, "end": {"id": "claude"}, "strokeColor": "#495057", "label": {"text": "rendered", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "man"}, "end": {"id": "codex"}, "strokeColor": "#495057", "label": {"text": "rendered", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "man"}, "end": {"id": "pi"}, "strokeColor": "#495057", "label": {"text": "read at start", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "pi"}, "end": {"id": "scripts"}, "strokeColor": "#495057", "label": {"text": "runs", "fontSize": 16}}
]
```

| Hook | How it runs | Claude | Pi | Codex |
|---|---|---|---|---|
| scan-guard, rm-guard | before a shell command | managed PreToolUse hook | `agent-shell`, Pi's shell | pending |
| 6G memory cap | around each shell command | shell prefix | `agent-shell` | not available |
| fixer-suggest | after a shell command | hook | extension | pending |
| auto-learn | after a reply with a new user message | hook | extension | pending |
| presence heartbeat, release | after a tool, after a reply | hook | extension | hook |
| codex budget gate, turn-end | before a prompt, after a reply | no | extension, GPT models only | hook |
| zsh-guard, compaction pair, tag-agent, tmux-state clear | various | hook | no | no |

Pi runs every command through `agent-shell`, so the guards also cover Pi subagents and runs without extensions. The Pi extension also gives `agent-shell` to the commands in `fabric_exec`. `agent-shell` adds the user's login-shell environment, as Claude gets it. A missing script lets the command run. Codex hooks marked pending go live after one real Codex payload is recorded.

auto-learn judges only words a person typed, with a bare `pi -p` on Haiku. It skips T3 relays, delegates and `claude -p` runs. It checks memory for a duplicate before it stores. Its own child never triggers it.

## MCP servers: one list per user

The user's list is the source. The three harness files are copies.

```excalidraw
[
  {"type": "rectangle", "id": "user", "x": 0, "y": 130, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "user", "fontSize": 18}},
  {"type": "rectangle", "id": "list", "x": 320, "y": 130, "width": 260, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "~/.agents/mcp.json\nmode 600", "fontSize": 16}},
  {"type": "rectangle", "id": "pij", "x": 720, "y": 0, "width": 260, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "~/.pi/agent/mcp.json\nsymlink", "fontSize": 16}},
  {"type": "rectangle", "id": "cj", "x": 720, "y": 130, "width": 260, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "~/.claude.json\ncopy", "fontSize": 16}},
  {"type": "rectangle", "id": "cx", "x": 720, "y": 260, "width": 260, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "~/.codex/config.toml\ncopy", "fontSize": 16}},
  {"type": "rectangle", "id": "vault", "x": 320, "y": 300, "width": 260, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Vault backup", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "user"}, "end": {"id": "list"}, "strokeColor": "#1971c2", "label": {"text": "edits", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "list"}, "end": {"id": "pij"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "list"}, "end": {"id": "cj"}, "strokeColor": "#495057", "startArrowhead": "arrow", "label": {"text": "sync, imports new servers", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "list"}, "end": {"id": "cx"}, "strokeColor": "#495057", "startArrowhead": "arrow"},
  {"type": "arrow", "start": {"id": "list"}, "end": {"id": "vault"}, "strokeColor": "#495057", "startArrowhead": "arrow", "label": {"text": "back up, restore", "fontSize": 16}}
]
```

| Server | Who gets it |
|---|---|
| playwright (`tl-browser`), context7 | every user, added when absent |
| google_workspace, paperless-mcp, phpipam | wizard only |
| tl-inbox, ha, claude_memory | removed |

The shared file uses Pi's format. A translator writes Claude's copy through its CLI, with JSON on stdin, and edits Codex's tables directly. A record of the last sync keeps deleted servers deleted. The sync runs when the shared file changes, and hourly. Tokens use the existing `mcp-secrets` Vault backup.

## Steps

| # | Step | Check |
|---|---|---|
| 1 | Rename `claude-hooks` to `agent-hooks`. Add `hooks.json` and a renderer, test first | the renderer's output matches the committed managed-settings block |
| 2 | Teach `presence` the Pi and Codex session IDs. Rewrite `auto-learn` with the cheap judge | unit tests, and a replayed correction stores one memory |
| 3 | Write `agent-shell` and the Pi extension, test first | a blocked scan in `pi -p`, in `fabric_exec` and in a Pi subagent; a refused GPT prompt in a T3 Pi thread shows the reason and the turn ends |
| 4 | Playbook installs scripts, manifest and extension machine-wide | `--check --diff` is clean after apply |
| 5 | Setup script: render Codex hooks, link the Pi extension, write and sync `~/.agents/mcp.json`, stop copying hooks into homes, drop the old wiring | dry run, then a real run |
| 6 | Repair paperless-mcp and phpipam sign-in. Remove tl-inbox, ha, claude_memory, the context7 plugin | each server lists its tools in all three harnesses |
| 7 | Update `docs/runbooks/devvm-credentials.md` and the hook docs | docs render |

## Commands

Land first. The setup script deploys origin/master's copy of itself, of `managed-settings.json` and of `agent-hooks` (its step 0), so a run before the land puts the old files back over the playbook's.

```sh
cd ~/code/infra/.worktrees/shared-agent-hooks
homelab work land --verify-cmd "python3 -m pytest -q scripts/workstation/agent-hooks playbooks/files/devvm/presence-test.py && node --test scripts/workstation/agent-hooks/test_pi_extension.mjs && bash scripts/test-t3-provision-agent-hooks.sh"
cd ~/code/infra && git pull --ff-only
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml
sudo DRY_RUN=1 scripts/t3-provision-users.sh
sudo systemctl start t3-provision-users.service
```
