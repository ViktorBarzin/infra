# Contract: what counts as heavy, and what is an agent

One table in `classify.go`. The daemon classifies full argv with it; the BPF `candidates` and `roots` maps are generated from it at load; the hook asks the daemon. Tests name each row.

## Heavy

`comm` is the kernel's comm at exec, the basename of the path passed to exec (`./gradlew` gives `gradlew`).

Argv rules before matching a row:
- Skip interpreter words. A `#!/usr/bin/env node` script such as `/usr/bin/npm` arrives as `/usr/bin/env node /usr/bin/npm ci`: start after the first word whose basename equals comm. For comm `node`, `python*`, `bun` or `env` with a script argument, classify as the script's basename (`node /usr/bin/npm ci` is the `npm` row).
- Skip global flags and their values before the subcommand: `go -C d`, `npm --prefix x`, `pnpm -C d`, `pnpm --filter x`, `bun --cwd x`, `docker --context x`, `docker -H x`, `cargo +toolchain`, `yarn --cwd x`. Unknown flags are skipped; a flag known to take a value skips its value too.

| comm | Heavy when (argv after the program) | Requirement |
|---|---|---|
| docker | `build`, `buildx build`, `buildx bake`, `compose build`, `compose up --build`, `image build` | heavy.image-builds |
| bun | `install`, `i`, `add`, `test`, `run test*`, `run build` | heavy.installs, heavy.tests |
| bunx, npx | first non-flag arg is `vitest`, `jest`, `playwright` (then `test`), or `tsc` with `-b`/`--build` | heavy.tests, heavy.compilers |
| npm, pnpm, yarn | `install`, `i`, `ci`, `add`, `test`, `t`, `run test*`, `run build`, `exec` + a bunx row; bare `yarn` | heavy.installs, heavy.tests |
| go | `build`, `test`, `install`, `vet` | heavy.compilers, heavy.tests |
| cargo | `build`, `test`, `check`, `install` | heavy.compilers |
| uv | `sync`, `pip install`, `run pytest`, `run python -m pytest` | heavy.installs, heavy.tests |
| pip, pip3 | `install` | heavy.installs |
| python, python3, python3.* | `-m pytest`, `-m pip install` | heavy.tests, heavy.installs |
| node | a script path ending `/vitest.mjs`, `/vitest`, `/jest`, `/jest.js`, `/playwright` (then `test`), `/tsc` with `-b` | heavy.tests, heavy.compilers |
| pytest, vitest, jest | always | heavy.tests |
| playwright | `test` | heavy.tests |
| tsc | `-b`, `--build` | heavy.compilers |
| gradle, gradlew | always | heavy.compilers |
| everything else | never | heavy.light-passes |

BPF candidates: every comm in the first column, plus `env`. The kernel tests comm only; the daemon's full check decides, and a light result costs one ring buffer event; the command is never paused.

## Agent roots

| comm | argv | Harness |
|---|---|---|
| claude | any | Claude Code native binary, T3's Claude agent, claude-agent services |
| node | contains `@anthropic-ai/claude-code/cli.js` | Claude Code from npm |
| codex | any | Codex CLI and T3's Codex agent |
| pi | any | Pi |
| node | contains `/pi-coding-agent/` | Pi from npm |

T3's server, sshd, cron and systemd are not roots, so a person's T3 terminal or ssh session is never marked. An exec of `tmux` clears both marks, so a tmux server an agent starts never marks a person's later panes (`gate.terminals-ungated`).
