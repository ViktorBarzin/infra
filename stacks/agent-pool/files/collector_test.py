"""Tests for collector.py. Run: python3 -m unittest stacks/agent-pool/files/collector_test.py"""

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import collector  # noqa: E402

KEY = "pool-wizard-" + "a" * 40

RECORD = {
    "timestamp": "2026-12-21T10:00:00.123Z",
    "latency_ms": 1500,
    "source": "viktor@example.com",
    "auth_index": "3",
    "tokens": {
        "input_tokens": 10,
        "output_tokens": 20,
        "reasoning_tokens": 1,
        "cached_tokens": 900,
        "total_tokens": 931,
    },
    "failed": False,
    "provider": "claude",
    "model": "claude-opus-5-5",
    "alias": "claude-opus-5-5",
    "endpoint": "POST /v1/messages",
    "auth_type": "apikey",
    "api_key": KEY,
    "request_id": "req-1",
}


class ClientName(unittest.TestCase):
    def test_key_names_principal(self):
        self.assertEqual(collector.client_name(KEY), "wizard")

    def test_agent_name_with_dashes(self):
        self.assertEqual(collector.client_name("pool-claude-agent-service-" + "b" * 40), "claude-agent-service")

    def test_unknown_key_shape(self):
        self.assertEqual(collector.client_name("sk-ant-oat01-whatever"), "unknown")
        self.assertEqual(collector.client_name(""), "unknown")


class ToRow(unittest.TestCase):
    def test_usage_table_row(self):
        row = collector.to_row(RECORD)
        self.assertEqual(row["client"], "wizard")
        self.assertEqual(row["subscription"], "3")
        self.assertEqual(row["account"], "viktor@example.com")
        self.assertEqual(row["provider"], "claude")
        self.assertEqual(row["model"], "claude-opus-5-5")
        self.assertEqual(row["input_tokens"], 10)
        self.assertEqual(row["output_tokens"], 20)
        self.assertEqual(row["reasoning_tokens"], 1)
        self.assertEqual(row["cached_tokens"], 900)
        self.assertEqual(row["total_tokens"], 931)
        self.assertEqual(row["latency_ms"], 1500)
        self.assertFalse(row["failed"])
        self.assertEqual(row["ts"], "2026-12-21T10:00:00.123Z")
        self.assertEqual(row["request_id"], "req-1")

    def test_usage_no_secret(self):
        row = collector.to_row(RECORD)
        self.assertNotIn(KEY, json.dumps(row))
        self.assertNotIn("api_key", row)

    def test_account_never_holds_a_token(self):
        # A config-held key reports the key itself as its source.
        tok = "sk-ant-oat01-" + "x" * 95
        row = collector.to_row({**RECORD, "source": tok})
        self.assertNotIn(tok, json.dumps(row))
        self.assertRegex(row["account"], r"^key-[0-9a-f]{12}$")
        self.assertEqual(row["account"], collector.to_row({**RECORD, "source": tok})["account"])

    def test_missing_fields_default(self):
        row = collector.to_row({"timestamp": "2026-12-21T10:00:00Z"})
        self.assertEqual(row["client"], "unknown")
        self.assertEqual(row["input_tokens"], 0)
        self.assertFalse(row["failed"])


class Buffer(unittest.TestCase):
    def test_keeps_rows_when_insert_fails_and_caps(self):
        buf = collector.Buffer(cap=3)
        buf.add([{"n": 1}, {"n": 2}])
        buf.add([{"n": 3}, {"n": 4}])
        self.assertEqual([r["n"] for r in buf.rows], [2, 3, 4])
        self.assertEqual(buf.dropped, 1)

    def test_flush_clears_on_success(self):
        buf = collector.Buffer(cap=10)
        buf.add([{"n": 1}])
        sent = []
        self.assertTrue(buf.flush(lambda body: sent.append(body)))
        self.assertEqual(buf.rows, [])
        self.assertEqual(sent, ['{"n": 1}\n'])

    def test_flush_keeps_on_failure(self):
        buf = collector.Buffer(cap=10)
        buf.add([{"n": 1}])

        def fail(_body):
            raise OSError("down")

        self.assertFalse(buf.flush(fail))
        self.assertEqual(buf.rows, [{"n": 1}])


CACHED = {
    **RECORD,
    "speed": "standard",
    "tokens": {
        "input_tokens": 1_000_000,
        "output_tokens": 1_000_000,
        "reasoning_tokens": 0,
        "cached_tokens": 1_000_000,
        "cache_read_tokens": 1_000_000,
        "cache_creation_tokens": 3_000_000,
        "cache_creation_1h_tokens": 2_000_000,
        "total_tokens": 6_000_000,
    },
    "response_headers": {
        "Anthropic-Ratelimit-Unified-5h-Utilization": ["0.25"],
        "Anthropic-Ratelimit-Unified-7d-Utilization": ["0.031"],
        "Anthropic-Ratelimit-Unified-Status": ["allowed"],
        "Set-Cookie": ["secret=1"],
        "Request-Id": ["req_x"],
    },
}


class CacheSplit(unittest.TestCase):
    def test_usage_cache_split(self):
        row = collector.to_row(CACHED)
        self.assertEqual(row["cache_read_tokens"], 1_000_000)
        self.assertEqual(row["cache_write_1h_tokens"], 2_000_000)
        self.assertEqual(row["cache_write_5m_tokens"], 1_000_000)

    def test_unsplit_writes_count_as_5m(self):
        tokens = {**CACHED["tokens"]}
        del tokens["cache_creation_1h_tokens"]
        row = collector.to_row({**CACHED, "tokens": tokens})
        self.assertEqual(row["cache_write_5m_tokens"], 3_000_000)
        self.assertEqual(row["cache_write_1h_tokens"], 0)


class ListPrice(unittest.TestCase):
    def test_usage_list_price_opus_5_5(self):
        # 1M each: input 4 + output 20 + read 0.20 + 5m write 5 + 2M 1h writes at 8
        row = collector.to_row(CACHED)
        self.assertAlmostEqual(row["list_usd"], 4 + 20 + 0.20 + 5 + 16)

    def test_fast_mode_doubles(self):
        row = collector.to_row({**CACHED, "speed": "fast"})
        self.assertAlmostEqual(row["list_usd"], 2 * (4 + 20 + 0.20 + 5 + 16))

    def test_most_specific_model_wins(self):
        self.assertEqual(collector.price_for("claude-fable-5-2")[0], 8)
        self.assertEqual(collector.price_for("claude-fable-5-1")[0], 10)
        self.assertEqual(collector.price_for("claude-opus-4-8")[2], 0.50)
        self.assertEqual(collector.price_for("claude-sonnet-5-5")[2], 0.10)

    def test_5_6_models_priced_like_5_5(self):
        self.assertEqual(collector.price_for("claude-opus-5-6"), (4.0, 20.0, 0.20, 5.0, 8.0))
        self.assertEqual(collector.price_for("claude-sonnet-5-6"), (2.0, 10.0, 0.10, 2.5, 4.0))

    def test_haiku_5_5_long_prompt_tier(self):
        short = {"input_tokens": 50_000, "output_tokens": 0}
        self.assertAlmostEqual(collector.list_usd("claude-haiku-5-5", short, 0, 0, 0, False), 0.10 * 0.05)
        # one 200k-token prompt is past the 100k threshold: 5x
        long = {"input_tokens": 200_000, "output_tokens": 0}
        self.assertAlmostEqual(collector.list_usd("claude-haiku-5-5", long, 0, 0, 0, False), 0.50 * 0.2)

    def test_unknown_model_is_unpriced(self):
        self.assertIsNone(collector.price_for("gpt-5.5-codex"))
        row = collector.to_row({**CACHED, "model": "gpt-5.5-codex", "provider": "codex"})
        self.assertEqual(row["list_usd"], 0)


class RateLimitHeaders(unittest.TestCase):
    def test_usage_ratelimit_headers_kept_others_dropped(self):
        row = collector.to_row(CACHED)
        self.assertEqual(row["ratelimit"], {
            "anthropic-ratelimit-unified-5h-utilization": "0.25",
            "anthropic-ratelimit-unified-7d-utilization": "0.031",
            "anthropic-ratelimit-unified-status": "allowed",
        })
        self.assertNotIn("secret", json.dumps(row))

    def test_codex_headers_kept(self):
        row = collector.to_row({**CACHED, "response_headers": {"X-Codex-Primary-Used-Percent": ["12"]}})
        self.assertEqual(row["ratelimit"], {"x-codex-primary-used-percent": "12"})


class Metrics(unittest.TestCase):
    def test_limits_metrics(self):
        m = collector.Metrics(
            plans={"max": {"5h": 175, "7d": 1300}, "ultra": {"7d": 2500}},
            client_plans={"wizard": "max", "emo": "ultra"},
        )
        m.observe(collector.to_row(CACHED))
        m.observe(collector.to_row({**CACHED, "failed": True}))
        text = m.render()
        self.assertIn('agent_pool_list_usd_total{client="wizard",model="claude-opus-5-5"} 90.4', text)
        self.assertIn('agent_pool_tokens_total{client="wizard",model="claude-opus-5-5",kind="cache_write_1h"} 4000000', text)
        self.assertIn('agent_pool_requests_total{client="wizard",model="claude-opus-5-5",failed="true"} 1', text)
        self.assertIn('agent_pool_requests_total{client="wizard",model="claude-opus-5-5",failed="false"} 1', text)
        self.assertIn('agent_pool_plan_limit_usd{plan="max",window="5h"} 175', text)
        self.assertIn('agent_pool_plan_limit_usd{plan="ultra",window="7d"} 2500', text)
        self.assertNotIn('plan="ultra",window="5h"', text)
        self.assertIn('agent_pool_client_plan{client="emo",plan="ultra"} 1', text)
        self.assertIn('agent_pool_ratelimit_utilization{subscription="3",window="5h"} 0.25', text)
        self.assertIn('agent_pool_ratelimit_utilization{subscription="3",window="7d"} 0.031', text)
        self.assertIn("# TYPE agent_pool_list_usd_total counter", text)

    def test_label_values_escaped(self):
        m = collector.Metrics(plans={}, client_plans={})
        m.observe({**collector.to_row(CACHED), "model": 'a"b\\c'})
        self.assertIn('model="a\\"b\\\\c"', m.render())


class Attribution(unittest.TestCase):
    def test_usage_session_and_user_agent_stored(self):
        row = collector.to_row({**RECORD, "session_id": "sess-1", "user_agent": "claude-cli/2.1.353 (external, cli)"})
        self.assertEqual(row["session_id"], "sess-1")
        self.assertEqual(row["user_agent"], "claude-cli/2.1.353 (external, cli)")
        self.assertEqual(row["harness"], "claude-code")

    def test_harness_from_user_agent(self):
        h = collector.harness
        self.assertEqual(h("claude-cli/2.1.353 (external, cli)"), "claude-code")
        self.assertEqual(h("claude-cli/2.1.353 (external, sdk-ts, agent-sdk/0.9)"), "claude-sdk")
        self.assertEqual(h("claude-cli/2.1.353 (external, t3-code, agent-sdk/0.3.321)"), "t3")
        self.assertEqual(h("pi-coding-agent/0.40.1"), "pi")
        self.assertEqual(h("codex_cli_rs/0.128.0"), "codex")
        self.assertEqual(h("python-requests/2.32"), "python-requests")
        self.assertEqual(h(""), "unknown")

    def test_project_from_transcript_folder(self):
        p = collector.project_from_slug
        self.assertEqual(p("-home-ivanpetrov--t3-worktrees-tatkovagradina-t3-ef531a97-0f98e507932dda50"), "tatkovagradina")
        self.assertEqual(p("-home-wizard-code-infra"), "infra")
        self.assertEqual(p("-home-wizard-code-terminal-lobby"), "terminal-lobby")
        self.assertEqual(p("-home-wizard-code-infra--worktrees-viber-reader"), "infra")
        self.assertEqual(p("-home-wizard-code-infra--claude-worktrees-fix-x"), "infra")
        self.assertEqual(p("-home-emo"), "~")
        self.assertEqual(p("-home-emo-Documents-notes"), "Documents-notes")
        self.assertEqual(p("-tmp"), "tmp")
        self.assertEqual(p(""), "unknown")

    def test_usage_by_project_metrics(self):
        m = collector.Metrics(plans={}, client_plans={})
        m.set_projects([
            {"client": "emo", "slug": "-home-emo", "usd_5h": 1.5, "usd_7d": 9.25},
            {"client": "emo", "slug": "", "usd_5h": 0, "usd_7d": 2},
            {"client": "wizard", "slug": "-home-wizard-code-infra", "usd_5h": 3, "usd_7d": 4},
            {"client": "wizard", "slug": "-home-wizard--t3-worktrees-infra-t3-aa-bb", "usd_5h": 1, "usd_7d": 1},
        ])
        text = m.render()
        self.assertIn('agent_pool_project_usd{client="emo",project="~",window="5h"} 1.5', text)
        self.assertIn('agent_pool_project_usd{client="emo",project="~",window="7d"} 9.25', text)
        self.assertIn('agent_pool_project_usd{client="emo",project="unknown",window="7d"} 2', text)
        # a T3 worktree and the repo itself are one project
        self.assertIn('agent_pool_project_usd{client="wizard",project="infra",window="5h"} 4', text)

    def test_harness_label_on_counters(self):
        m = collector.Metrics(plans={}, client_plans={})
        m.observe(collector.to_row({**CACHED, "user_agent": "claude-cli/2.1.353 (external, cli)"}))
        self.assertIn('agent_pool_harness_usd_total{client="wizard",harness="claude-code"} 45.2', m.render())


if __name__ == "__main__":
    unittest.main()
