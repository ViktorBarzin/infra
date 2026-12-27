"""Daily check: does the Pool's upstream serve the models we wait for?

The Pool lists only models its Agent subscription answers (local.claude_models
in stacks/agent-pool/main.tf), so a model we wait for cannot be tested through
it. This job sends each model in WATCH_MODELS one 1-token request straight to
Anthropic with the Pool's setup token, the same sign-in that serves the Pool,
and pushes agent_pool_model_available{model} (1 answers, 0 not_found_error) to
the pushgateway. The AgentPoolModelAvailable alert fires on a 1.

One request per model, no retries. Any answer other than 200 or a model
not_found_error (401, 403, 429, 5xx) stops the run without pushing, so the
job fails and CronJobFailingRepeatedly reports it.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

API = "https://api.anthropic.com/v1/messages"
# A setup token is a Claude Code sign-in: Anthropic answers it only for
# requests that present themselves as Claude Code, as CLIProxyAPI does.
SYSTEM = "You are Claude Code, Anthropic's official CLI for Claude."


class Stop(Exception):
    pass


def classify(status, body):
    if status == 200:
        return 1
    if status == 404:
        try:
            if json.loads(body)["error"]["type"] == "not_found_error":
                return 0
        except (ValueError, KeyError, TypeError):
            pass
    raise Stop(f"HTTP {status}: {body[:300]}")


def probe(model, token):
    req = urllib.request.Request(
        API,
        data=json.dumps({
            "model": model,
            "max_tokens": 1,
            "system": [{"type": "text", "text": SYSTEM}],
            "messages": [{"role": "user", "content": "hi"}],
        }).encode(),
        headers={
            "authorization": f"Bearer {token}",
            "anthropic-version": "2023-06-01",
            "anthropic-beta": "oauth-2025-04-20",
            "user-agent": "claude-cli/2.1.358 (external, cli)",
            "x-app": "cli",
            "content-type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return classify(r.status, r.read().decode())
    except urllib.error.HTTPError as e:
        return classify(e.code, e.read().decode())


def metrics(results, now):
    lines = [
        "# TYPE agent_pool_model_available gauge",
        *(f'agent_pool_model_available{{model="{m}"}} {v}' for m, v in sorted(results.items())),
        "# TYPE agent_pool_model_watch_last_success_timestamp_seconds gauge",
        f"agent_pool_model_watch_last_success_timestamp_seconds {now}",
    ]
    return "\n".join(lines) + "\n"


def main():
    token = os.environ["CLAUDE_SETUP_TOKEN"]
    models = os.environ["WATCH_MODELS"].split()
    results = {}
    for m in models:
        try:
            results[m] = probe(m, token)
        except Stop as e:
            print(f"{m}: {e}; stopping, nothing pushed", file=sys.stderr)
            return 1
        print(f"{m}: {'answers' if results[m] else 'not_found_error'}")
    req = urllib.request.Request(
        f"{os.environ['PUSHGATEWAY_URL']}/metrics/job/agent-pool-model-watch",
        data=metrics(results, int(time.time())).encode(),
        method="PUT",
    )
    urllib.request.urlopen(req, timeout=30).close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
