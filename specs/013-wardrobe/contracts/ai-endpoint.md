# AI endpoint contract

Serves `ai.single-provider`, `item.auto-tags`, `item.tag-failure-visible`, `suggest.owned-items-only`, `suggest.weather-and-occasion`.

## Wardrowbe settings

| Variable | Value |
|---|---|
| `AI_BASE_URL` | `http://claude-agent-restricted.claude-agent.svc.cluster.local:8080/v1` |
| `AI_API_KEY` | Vault `secret/claude-agent-service#api_bearer_token` |
| `AI_VISION_MODEL` | `sonnet` |
| `AI_TEXT_MODEL` | `sonnet` |
| `AI_TIMEOUT` | `180` |
| `AI_MAX_RETRIES` | `3` (default) |
| `AI_TAGGING_CONCURRENCY` | `2` |
| `AI_INTERNAL_ENABLED` | `true` (default) |

## Request Wardrowbe sends

`POST {AI_BASE_URL}/chat/completions`, `Authorization: Bearer <AI_API_KEY>`:

```json
{
  "model": "sonnet",
  "messages": [{"role": "system", "content": "<rendered prompt>"},
               {"role": "user", "content": [{"type": "text", "text": "…"},
                                            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,…"}}]}],
  "stream": false,
  "max_tokens": 8000,
  "logprobs": true, "top_logprobs": 3,
  "reasoning_effort": "none"
}
```

Tagging makes 2 calls per photo: tags (`clothing_analysis.txt`), then a description. A suggestion is one text call (`recommendation.txt`) with the owned items listed by number, the weather and the occasion.

## What claude-agent-restricted does with it

- Accepts `sonnet`, `haiku`, `opus`; anything else is `400 {"error": "unsupported model", "supported": [...]}`.
- Ignores `logprobs`, `top_logprobs`, `reasoning_effort` and `max_tokens`. `no_tools` is absent, so the call takes the default path: the CLI with tools, the image written to a file. Measured: 11.0 s median, about $0.047 a call.
- Answers `200` with `choices[0].message.content` and `finish_reason: "stop"`, no logprobs, zeroed `usage`. Wardrowbe then stores no logprob confidence.
- Answers `401` for a wrong token, `503 {"detail": "queue full"}` past 100 queued calls, and fails a run past $2 or 900 s.
- Has no `GET /v1/models`, so Wardrowbe's AI health check reports the endpoint unhealthy. That check only logs; it gates nothing.

## Failure as the user sees it

Each call is retried `AI_MAX_RETRIES` times, then arq retries the job up to 3 tries. After the last try the item gets `status = error`, `ai_failed_at` and the failure reason, and the item view offers a retry after 120 s. A failed suggestion returns an error to the page, which can ask again.
