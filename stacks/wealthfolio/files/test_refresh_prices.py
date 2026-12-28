"""Unit tests for refresh_prices.py.

Run with: cd infra/stacks/wealthfolio/files && python3 -m unittest test_refresh_prices
"""
import importlib.util
import sys
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("refresh_prices", Path(__file__).parent / "refresh_prices.py")
rp = importlib.util.module_from_spec(_spec)
sys.modules["refresh_prices"] = rp
_spec.loader.exec_module(rp)


def stream(*events):
    """SSE lines as Wealthfolio's axum server writes them."""
    lines = []
    for name, data in events:
        if name is None:
            lines += [": keep-alive\n", "\n"]
        else:
            lines += ["event: %s\n" % name, "data: %s\n" % data, "\n"]
    return iter(lines)


class WaitForRecalcTests(unittest.TestCase):
    def test_returns_after_our_sync_recalculates(self):
        errors = rp.wait_for_recalc(stream(
            (None, None),
            ("market:sync-start", "null"),
            ("market:sync-complete", '{"failed_syncs":[],"skipped_reasons":[],"show_skipped_reasons":false}'),
            ("portfolio:update-start", "null"),
            ("portfolio:update-complete", "null"),
        ))
        self.assertEqual(errors, [])

    def test_ignores_a_recalc_that_finished_before_our_sync_started(self):
        # Wealthfolio runs one job at a time. A job already running when we
        # asked (its own 6-hourly sync, or a UI edit) completes first, on the
        # old prices; returning then would copy before the new prices land.
        lines = stream(
            ("portfolio:update-complete", "null"),
            ("market:sync-start", "null"),
            ("portfolio:update-complete", "null"),
        )
        self.assertEqual(rp.wait_for_recalc(lines), [])
        self.assertEqual(next(lines, None), None)

    def test_reports_a_failed_quote_sync(self):
        # The recalculation still runs on cached quotes, so the copy can go
        # ahead; the error makes the price step fail.
        errors = rp.wait_for_recalc(stream(
            ("market:sync-start", "null"),
            ("market:sync-error", '"Yahoo: 429 Too Many Requests"'),
            ("portfolio:update-start", "null"),
            ("portfolio:update-complete", "null"),
        ))
        self.assertEqual(errors, ['market:sync-error "Yahoo: 429 Too Many Requests"'])

    def test_stream_ending_early_raises(self):
        with self.assertRaises(RuntimeError):
            rp.wait_for_recalc(stream(("market:sync-start", "null")))


if __name__ == "__main__":
    unittest.main()
