#!/usr/bin/env python3
"""Tests for frame_sync_milka.

Run: python3 frame_sync_milka_test.py
"""

import unittest

from frame_sync_milka import select

VIBER = "IMG-6f1c2d0a9b8e7f6a5b4c3d2e1f0a9b8c-V.jpg"
WHATSAPP = "IMG-20261012-WA0007.jpg"
CAMERA = "20261012_101500.jpg"


def names(**kw):
    return {aid: name for aid, name in kw.items()}


class SelectTest(unittest.TestCase):
    def test_files_new_arrival_ranked_above_first_kept_photo(self):
        drop = select({"greeting card": ["new_card", "kept_photo"]},
                      candidates={"new_card"}, excluded=set(),
                      names=names(new_card=VIBER))
        self.assertEqual(drop, {"new_card"})

    def test_keeps_new_arrival_ranked_below_first_kept_photo(self):
        # A real birthday photo ranks high for "birthday card", but below
        # the most card-like photo she already keeps, so it stays visible.
        drop = select({"birthday card": ["kept_cake", "new_party"]},
                      candidates={"new_party"}, excluded=set(),
                      names=names(new_party=WHATSAPP))
        self.assertEqual(drop, set())

    def test_already_excluded_assets_do_not_stop_the_walk(self):
        drop = select({"greeting card": ["old_card1", "old_card2", "new_card", "kept"]},
                      candidates={"new_card"}, excluded={"old_card1", "old_card2"},
                      names=names(new_card=VIBER))
        self.assertEqual(drop, {"new_card"})

    def test_never_files_a_camera_photo_and_walks_past_it(self):
        drop = select({"greeting card": ["new_cam", "new_card", "kept"]},
                      candidates={"new_cam", "new_card"}, excluded=set(),
                      names=names(new_cam=CAMERA, new_card=VIBER))
        self.assertEqual(drop, {"new_card"})

    def test_each_query_has_its_own_boundary(self):
        drop = select({"chess board": ["kept", "new_chess"],
                       "screenshot": ["new_chess", "kept"]},
                      candidates={"new_chess"}, excluded=set(),
                      names=names(new_chess=WHATSAPP))
        self.assertEqual(drop, {"new_chess"})

    def test_files_screenshot_by_name_whatever_the_ranking(self):
        drop = select({}, candidates={"shot"}, excluded=set(),
                      names=names(shot="Screenshot_20261012-101500_Viber.jpg"))
        self.assertEqual(drop, {"shot"})

    def test_stops_reading_a_ranking_at_the_boundary(self):
        pulled = []

        def ranking():
            for aid in ["new_card", "kept", "never_read"]:
                pulled.append(aid)
                yield aid

        select({"greeting card": ranking()}, candidates={"new_card"},
               excluded=set(), names=names(new_card=VIBER))
        self.assertEqual(pulled, ["new_card", "kept"])


if __name__ == "__main__":
    unittest.main()
