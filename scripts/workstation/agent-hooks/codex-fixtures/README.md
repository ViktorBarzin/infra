# Codex hook payloads

One file per event the Codex hooks in `../hooks.json` receive. Built on
2026-12-19 from the fields Codex documents for each event (hooks page,
"Common input fields" and the per-event tables): `session_id`,
`transcript_path`, `cwd`, `model`, `hook_event_name`, `turn_id`,
`permission_mode`, then `tool_name`, `tool_use_id`, `tool_input.command` and
`tool_response` for the tool events, `prompt` for UserPromptSubmit, and
`stop_hook_active` and `last_assistant_message` for Stop. The ids and paths are
made up.

Review 1 of 2026-12-19 recorded real payloads from `codex exec` on Codex
0.179.0 for two events, and their keys match these files: UserPromptSubmit
carries `prompt` and `turn_id`, and Stop carries `last_assistant_message`
and `turn_id`. The PreToolUse and PostToolUse files are still from the
documentation; a real payload with a `tool_name` other than `Bash` makes the
guards and fixer-suggest exit 0. `test_codex_hooks.py` runs every Codex hook
in `../rendered/codex-hooks.json` against these files.
