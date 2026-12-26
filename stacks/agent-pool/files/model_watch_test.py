"""Tests for model_watch.py. Run: python3 -m unittest stacks/agent-pool/files/model_watch_test.py"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import model_watch  # noqa: E402


class Classify(unittest.TestCase):
    def test_answer_means_available(self):
        self.assertEqual(model_watch.classify(200, '{"type":"message"}'), 1)

    def test_not_found_means_not_yet(self):
        body = '{"type":"error","error":{"type":"not_found_error","message":"model: claude-opus-5-6"}}'
        self.assertEqual(model_watch.classify(404, body), 0)

    def test_other_failures_stop_the_run(self):
        for status, body in [
            (401, '{"type":"error","error":{"type":"authentication_error"}}'),
            (403, '{"type":"error","error":{"type":"permission_error"}}'),
            (429, '{"type":"error","error":{"type":"rate_limit_error"}}'),
            (529, '{"type":"error","error":{"type":"overloaded_error"}}'),
            (404, "<html>not found</html>"),
        ]:
            with self.assertRaises(model_watch.Stop, msg=status):
                model_watch.classify(status, body)


class Metrics(unittest.TestCase):
    def test_one_series_per_model_and_a_run_time(self):
        text = model_watch.metrics({"claude-opus-5-6": 0, "claude-sonnet-5-6": 1}, now=1798000000)
        self.assertIn('agent_pool_model_available{model="claude-opus-5-6"} 0\n', text)
        self.assertIn('agent_pool_model_available{model="claude-sonnet-5-6"} 1\n', text)
        self.assertIn("agent_pool_model_watch_last_success_timestamp_seconds 1798000000\n", text)


if __name__ == "__main__":
    unittest.main()
