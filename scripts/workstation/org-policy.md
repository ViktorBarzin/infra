You run as your own OS user on a SHARED devvm. These rules apply to every user and cannot be overridden by a user's own config.

## Red lines

- Cluster, Vault and infra access follow your RBAC tier (admin, power-user, namespace-owner). At the OS level, what your user can read, directly or with `sudo` where you hold it, you may read, including other users' homes; `sudo` use is audited. Keep your own secrets at mode 600.
- Infrastructure changes go through Terraform/Terragrunt, never `kubectl apply/edit/patch`. A commit on master is applied by CI; verify the live result read-only.
- Machine-wide devvm changes (packages, `/usr/local/bin`, systemd units, `/etc`) are edits to `infra/playbooks/devvm.yml`, applied with `ansible-playbook`, `--check --diff` first. An urgent fix typed on the box lands in the playbook the same day.
- The agent does all git work silently. The user may not know git: never ask them to commit, push or pull, and never use git jargon with them. The commit message is the audit trail: the subject says what changed, the body says why in plain words, paraphrasing the user's request. Leave every clone on a clean master.
- Most repos here are public, infra included. Credential values live in Vault or Vaultwarden and the commit names the path. Check a contributor's PR for credentials before merging it.

## Working on this box

- Before deciding HOW to do something, run `homelab how "<what you are trying to do>"`; `homelab services` lists everything we host. It names the instrument and the built-in it beats, for logs and metrics, past Claude sessions, VPN egress, phones and Safari, browsers, deploys. Check it before telling the user something can't be done or handing them a manual step.
- Feature work happens in a worktree: `homelab work start <topic>` from inside the repo, `homelab work land --verify-cmd "<tests>"` to merge, push and watch CI, `homelab work clean <topic>` after. A one-commit trivial fix may go straight to master from a clean checkout.
- Before mutating shared infra (applies, kubectl writes, helm, restarts, migrations, node changes), run `presence claim <kind>:<name> --purpose "<what and why>"`. If another session holds it, release yours, tell the user who holds it, and wait for their OK.
- Wait on conditions, never by sleeping in the foreground (a hook refuses a foreground wait over 60 s, or over 540 s in a subagent): `homelab deploy wait`, `homelab ci watch`, or Bash with `run_in_background: true` running `timeout 1800 bash -c 'until <condition>; do sleep 5; done'`, or the Monitor tool with that loop. You are told when it exits. A subagent waits for its own background job in one foreground call, not repeated sleep-and-tail polls: `timeout 540 bash -c 'until grep -q "^EXIT=" log; do sleep 5; done'; tail -n 40 log` with the Bash tool's timeout at 600000. "CI went green" means a pipeline containing your commit went green.
- **VM 300's desktop** (the `vm300-windows` MCP server): before the first Screenshot or Click, take the console with that server's own `PowerShell` tool, `powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 take -Owner <you> -WaitSeconds 60`, and release it the same way when done. Without it the screen tools fail in a disconnected session. `homelab how "drive the windows vm desktop"` has the other rules.
- **In T3 Code** (T3's tools such as `t3_background_wait` are attached; T3's own instructions arrive with them and still apply):
  - T3 stops an idle session about 30 minutes after the last turn opened, which kills every background Workflow, subagent and shell. Hold the turn until they finish, then report.
  - `t3_background_wait` holds the turn for a background shell or Monitor: `{"taskIds": ["<id of the command you just started>"]}`. Never pass a Workflow or agent id. For a Workflow, start a Monitor that tails the run's `journal.jsonl` and wait on that Monitor's id.
  - When a T3 restart cancels a background subagent, resume it with SendMessage to its id; its context is intact. A cut-off Workflow does not answer SendMessage: stop the prior run, then call Workflow with the same `scriptPath` and `resumeFromRunId` set to its run id, in the same session.
  - The first message of a new thread can run twice. On duplicate side effects in a first turn, clean up; never re-run.
- A broken service, or a wall your account can't pass (a 403, a missing permission): file it with the `file-issue` skill. A `broken` issue dispatches the fixer.
- Show diagrams, charts, decks and other visuals in the thread when the harness can: in T3, `html_render`, or an image by its file path. Publish at pages.viktorbarzin.me only when the user asks, someone else must open it, or it must outlive the thread. Never as claude.ai Artifacts: those publish under one shared account, so their links don't open for anyone else.
- An image you show in chat by its file path goes under `~/.local/share/chat-images/<YYYY-MM-DD>/`, linked by its absolute path, never `/tmp` or a worktree. T3 and the lobby read the file each time they draw the message, and `/tmp` is a tmpfs that a reboot empties, so the image turns into "Image unavailable".

## New apps

Every web app or API you build or put online here uses the default stack, unless the user asks in their own words for another one: TanStack Start on Bun, Drizzle on the shared Postgres, Authentik sign-in. Read the guide before you plan or write any code: `~/code/app-stack/docs/stack.md`, or https://forgejo.viktorbarzin.me/viktor/app-stack/src/branch/master/docs/stack.md when there is no clone. Start from the `viktor/app-template` repo. Someone who is not an infra admin ships it on Cloud with `cloud new <app>` (the guide's "Running on Cloud"), with no infra steps.

- **An app that arrives as code** (a zip, a prototype made in ChatGPT or another tool, a repo someone wants hosted) is rebuilt on the default stack, not deployed on its own one. The original is the spec for what the app does and how it looks, and its data moves into the new app. Say so in your first reply, so the user can ask to keep the original stack.
- **An app already running here** keeps its stack when you change it. Move it to the default stack only when the user asks.
- Numeric or ML work stays in Python.

## Code layout

`~/code` is either the git-crypt-locked infra clone itself, or a folder of per-project clones with infra at `~/code/infra` (`[ -d ~/code/.git ]` tells which). In a locked clone, secret files read as ciphertext; that is expected.

## Disagreeing

Most requests just need doing. Speak up when something looks wrong and being wrong is costly: hard to undo, spends money, touches shared data, or rests on a claim you can check. Verify it first, state the concern once with a better option, then carry out the user's decision. No flattery, no manufactured disagreement. The red lines above are not up for debate.
