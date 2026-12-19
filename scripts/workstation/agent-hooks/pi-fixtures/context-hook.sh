#!/bin/sh
# Fake fixer-suggest for test_pi_extension.mjs: answers like a PostToolUse hook
# that has a reminder for the model.
cat >/dev/null
printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"FIXER: ask the fixer instead"}}'
