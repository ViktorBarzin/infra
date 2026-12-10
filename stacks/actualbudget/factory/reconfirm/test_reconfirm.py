"""Tests for the deadline arithmetic of reconfirm.py. Run: python3 -m unittest -v"""

import unittest
from datetime import datetime, timedelta, timezone

from reconfirm import Consent, last_reconfirmed, plan

A = datetime(2026, 12, 11, 12, 0, tzinfo=timezone.utc)
D = timedelta(days=1)


def consent(reconfirmed=None, valid=730):
    return Consent(accepted=A, valid_days=valid, reconfirmed=reconfirmed)


class Plan(unittest.TestCase):
    def test_fresh_consent_waits_until_window_opens(self):
        p = plan(consent(), now=A + 10 * D)
        self.assertEqual(p.deadline, A + 90 * D)
        self.assertFalse(p.act)

    def test_window_opens_14_days_before_deadline(self):
        self.assertFalse(plan(consent(), now=A + 76 * D - timedelta(seconds=1)).act)
        p = plan(consent(), now=A + 76 * D)
        self.assertTrue(p.act)
        self.assertEqual(p.deadline, A + 90 * D)

    def test_grace_period_still_acts_and_reports_passed_deadline(self):
        p = plan(consent(), now=A + 100 * D)
        self.assertTrue(p.act)
        self.assertEqual(p.deadline, A + 90 * D)

    def test_reconfirmed_in_window_moves_deadline_90_days(self):
        p = plan(consent(reconfirmed=A + 80 * D), now=A + 81 * D)
        self.assertFalse(p.act)
        self.assertEqual(p.deadline, A + 180 * D)

    def test_reconfirmed_stays_valid_after_old_deadline(self):
        p = plan(consent(reconfirmed=A + 80 * D), now=A + 120 * D)
        self.assertFalse(p.act)
        self.assertEqual(p.deadline, A + 180 * D)

    def test_old_reconfirmation_does_not_cover_next_window(self):
        p = plan(consent(reconfirmed=A + 80 * D), now=A + 170 * D)
        self.assertTrue(p.act)
        self.assertEqual(p.deadline, A + 180 * D)

    def test_last_period_ends_at_access_end_and_needs_a_new_link(self):
        p = plan(consent(reconfirmed=A + 710 * D), now=A + 715 * D)
        self.assertEqual(p.deadline, A + 730 * D)
        self.assertFalse(p.act)

    def test_deadline_never_passes_access_end(self):
        p = plan(consent(), now=A + 740 * D)
        self.assertEqual(p.deadline, A + 730 * D)
        self.assertFalse(p.act)

    def test_unconfirmed_last_boundary_is_still_in_grace(self):
        p = plan(consent(), now=A + 725 * D)
        self.assertEqual(p.deadline, A + 720 * D)
        self.assertTrue(p.act)

    def test_120_day_consent_has_one_reconfirmation(self):
        p = plan(consent(reconfirmed=A + 85 * D, valid=120), now=A + 86 * D)
        self.assertEqual(p.deadline, A + 120 * D)
        self.assertFalse(p.act)


class LastReconfirmed(unittest.TestCase):
    def test_none_without_record(self):
        self.assertIsNone(last_reconfirmed(None))

    def test_none_when_any_account_unconfirmed(self):
        rec = {"accounts": {"a": {"reconfirmed": "2027-03-01T10:00:00.1Z", "rejected": ""},
                            "b": {"reconfirmed": "", "rejected": ""}}}
        self.assertIsNone(last_reconfirmed(rec))

    def test_earliest_account_time_when_all_confirmed(self):
        rec = {"accounts": {"a": {"reconfirmed": "2027-03-01T10:00:00.123456Z", "rejected": ""},
                            "b": {"reconfirmed": "2027-03-01T09:00:00Z", "rejected": ""}}}
        self.assertEqual(last_reconfirmed(rec), datetime(2027, 3, 1, 9, 0, tzinfo=timezone.utc))

    def test_none_without_accounts(self):
        self.assertIsNone(last_reconfirmed({"accounts": {}}))


if __name__ == "__main__":
    unittest.main()
