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


if __name__ == "__main__":
    unittest.main()
