# Codex hook payloads

One file per event the Codex hooks in `../hooks.json` receive. Built on
2026-12-19 from the fields Codex documents for each event (hooks page,
"Common input fields" and the per-event tables): `session_id`,
`transcript_path`, `cwd`, `model`, `hook_event_name`, `turn_id`,
`permission_mode`, then `tool_name`, `tool_use_id`, `tool_input.command` and
`tool_response` for the tool events, `prompt` for UserPromptSubmit, and
`stop_hook_active` and `last_assistant_message` for Stop. The ids and paths are
made up.

No payload has been recorded from a real Codex run yet, because the shared
account's budget gate was closed. The first run with `homelab codex budget`
at `open` records the real ones (a hook that runs `cat > file`), and they
replace these. `test_codex_hooks.py` runs every Codex hook in
`../rendered/codex-hooks.json` against these files.
