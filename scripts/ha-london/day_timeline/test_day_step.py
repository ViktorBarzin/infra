from datetime import date, datetime
from zoneinfo import ZoneInfo

import pytest

import day_step as ds

LON = ZoneInfo("Europe/London")
UTC = ZoneInfo("UTC")


def at(s, tz=LON):
    return datetime.fromisoformat(s).replace(tzinfo=tz)


def test_day_starts_at_four_in_the_morning():
    assert ds.day_of(at("2026-12-05T03:59")) == date(2026, 12, 4)
    assert ds.day_of(at("2026-12-05T04:00")) == date(2026, 12, 5)


def test_asleep_after_midnight_belongs_to_the_evening_before():
    assert ds.day_of(at("2026-12-05T00:03")) == date(2026, 12, 4)


def test_day_uses_london_time_not_utc_in_summer():
    # 03:30 UTC is 04:30 BST, so it is already the new day in London.
    assert ds.day_of(at("2026-07-01T03:30", UTC)) == date(2026, 7, 1)


def test_parse_at_needs_a_timezone():
    with pytest.raises(ValueError):
        ds.parse_at("2026-12-05T07:12:00")
    assert ds.parse_at("2026-12-05T07:12:00+00:00") == at("2026-12-05T07:12", UTC)


def test_unknown_step_is_refused():
    with pytest.raises(ValueError):
        ds.check_step("breakfast")
    assert ds.check_step("wake") == "wake"


def test_db_url_is_read_from_secrets():
    text = "other: x\nrecorder_db_url: postgresql://u:p%40ss@10.0.20.200:5432/ha_london\n"
    assert ds.db_url(text) == "postgresql://u:p%40ss@10.0.20.200:5432/ha_london"


def test_db_url_missing_is_an_error():
    with pytest.raises(KeyError):
        ds.db_url("other: x\n")


def test_week_has_seven_days_ending_today_and_every_step_in_order():
    week = ds.build_week([], date(2026, 12, 5))
    assert week["days"][0] == "2026-11-29" and week["days"][-1] == "2026-12-05"
    assert [s["key"] for s in week["steps"]] == list(ds.STEPS)
    assert all(cell == "" for s in week["steps"] for cell in s["cells"])


def test_week_puts_times_in_the_right_cell_in_london_time():
    rows = [
        (date(2026, 12, 4), "wake", at("2026-12-04T07:12", UTC)),
        (date(2026, 12, 4), "left_home", at("2026-12-04T07:37", UTC)),
        (date(2026, 12, 4), "left_home", at("2026-12-04T18:52", UTC)),
        (date(2026, 12, 4), "asleep", at("2026-12-05T00:03", UTC)),
        (date(2026, 11, 1), "wake", at("2026-11-01T07:00", UTC)),  # outside the week
    ]
    week = ds.build_week(rows, date(2026, 12, 5))
    cells = {s["key"]: s["cells"] for s in week["steps"]}
    i = week["days"].index("2026-12-04")
    assert cells["wake"][i] == "07:12"
    assert cells["left_home"][i] == "07:37, 18:52"
    assert cells["asleep"][i] == "00:03"
    assert week["today_count"] == 0


def test_week_counts_today_steps():
    rows = [(date(2026, 12, 5), "wake", at("2026-12-05T10:13", UTC))]
    assert ds.build_week(rows, date(2026, 12, 5))["today_count"] == 1
