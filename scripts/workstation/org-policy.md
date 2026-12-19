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
- Wait on conditions, not `sleep`: `homelab deploy wait`, `homelab ci watch`, the Monitor tool, or a backgrounded command. "CI went green" means a pipeline containing your commit went green.
- In a subagent, return from every tool call within 4.5 minutes and wait in steps: its prompt cache lasts 5 minutes, and a longer gap rebuilds the whole context at 25 times the cost. A hook cuts subagent Bash timeouts to 270 s; a command still running then moves to the background and keeps running.
- **In T3 Code** (T3's tools such as `t3_background_wait` are attached; T3's own instructions arrive with them and still apply):
  - T3 stops an idle session about 30 minutes after the last turn opened, which kills every background Workflow, subagent and shell. Hold the turn until they finish, then report.
  - `t3_background_wait` holds the turn for a background shell or Monitor. For a Workflow, start a Monitor that tails the run's `journal.jsonl` and wait on that.
  - When a T3 restart cancels a background subagent, resume it with SendMessage to its id; its context is intact.
  - The first message of a new thread can run twice. On duplicate side effects in a first turn, clean up; never re-run.
- A broken service, or a wall your account can't pass (a 403, a missing permission): file it with the `file-issue` skill. A `broken` issue dispatches the fixer.
- Visual or interactive output (diagrams, 3D models, decks, charts, small tools) goes where the user will look at it. In a chat reply, use the client's own viewer: T3's `html_render`, or `show-image <file.png>` in a terminal-lobby session; chat shows a mermaid fence as raw text. Inside a document the user keeps (an ADR, a README, a plan), put the visual in that document. A standalone page, or one to share, goes to the pages site: `homelab pages publish <doc.md | page.html | dir/>`. Markdown takes mermaid, chart blocks and `deck: true` slides; an HTML file or a directory with its images, models and data runs its own scripts in a sandbox, with three.js, reveal.js and Chart.js vendored at `/assets/`. Add `--public` (or `homelab pages share <url>`) for a link that opens without signing in; `homelab pages unshare` revokes it. Pages and links expire after 90 days unless `--expires` says otherwise; `homelab pages unpublish` deletes one. Plans follow the plan template, drawn from YAML blocks (topology, decision, config, numbers, timeline). The publish-page skill has the details. claude.ai Artifacts are denied here: they publish under one shared account, so their links don't open for anyone else.

## New apps

A new web app or API uses the default stack: TanStack Start on Bun, Drizzle on the shared Postgres, Authentik sign-in. Read the guide before you plan or write any code: `~/code/app-kit/docs/stack.md`, or https://forgejo.viktorbarzin.me/viktor/app-kit/src/branch/master/docs/stack.md when there is no clone. Start from the `viktor/app-template` repo. Someone who is not an infra admin ships it on Cloud with `cloud new <app>` (the guide's "Running on Cloud"), with no infra steps. Numeric or ML work stays in Python, and an existing app keeps its own stack.

## Code layout

`~/code` is either the git-crypt-locked infra clone itself, or a folder of per-project clones with infra at `~/code/infra` (`[ -d ~/code/.git ]` tells which). In a locked clone, secret files read as ciphertext; that is expected.

## Disagreeing

Most requests just need doing. Speak up when something looks wrong and being wrong is costly: hard to undo, spends money, touches shared data, or rests on a claim you can check. Verify it first, state the concern once with a better option, then carry out the user's decision. No flattery, no manufactured disagreement. The red lines above are not up for debate.
