"""The Sofia Flint's syslog copy to the NAS: `scripts/sofia-flint/sofia-syslog-nas.lua`.

Log Center on the NAS mails on every line at severity err or worse, and can
filter its mail only by severity or keyword, not by host. The Flint's
MediaTek Wi-Fi stack logs routine events at err and crit (wappd, kernel
WiFi@ERROR), which sent 109 mails on 2026-12-26. The relay sends the Flint's
copy at warning at most and keeps the original level in the message text.

The tests load the real script in Lua 5.1 (the Flint's version) through lupa
and call its `format` function on lines as `logread -f` prints them.
Run: uv run --with lupa --with pytest pytest scripts/sofia-flint/sofia_syslog_nas_test.py
"""

from __future__ import annotations

from pathlib import Path

import pytest

lua51 = pytest.importorskip("lupa.lua51")

SCRIPT = Path(__file__).resolve().parent / "sofia-syslog-nas.lua"


@pytest.fixture(scope="module")
def fmt():
    lua = lua51.LuaRuntime()
    module = lua.execute(SCRIPT.read_text())
    return lambda line: module.format(line, "flint-sofia")


def test_err_goes_out_as_warning_with_the_level_in_the_text(fmt):
    line = (
        "Sat Dec 26 19:00:16 2026 daemon.err wappd[6967]: "
        "[QOS][wdev_handle_assoc_sta_info.4032]: STA 4c:97:cc:8a:e3:80 already in the list."
    )
    # daemon (3) * 8 + warning (4) = 28
    assert fmt(line) == (
        "<28>Dec 26 19:00:16 flint-sofia wappd[6967]: [err] "
        "[QOS][wdev_handle_assoc_sta_info.4032]: STA 4c:97:cc:8a:e3:80 already in the list."
    )


def test_kernel_crit_goes_out_as_warning(fmt):
    line = "Sat Dec 26 09:01:02 2026 kern.crit kernel: [ 123.456] protocol 86dd is buggy, dev br-lan"
    assert fmt(line) == "<4>Dec 26 09:01:02 flint-sofia kernel: [crit] [ 123.456] protocol 86dd is buggy, dev br-lan"


def test_line_without_a_tag(fmt):
    line = "Sat Dec 26 18:58:01 2026 user.err : [screen][ws_callback][error]ws closed"
    assert fmt(line) == "<12>Dec 26 18:58:01 flint-sofia : [err] [screen][ws_callback][error]ws closed"


@pytest.mark.parametrize(
    ("level", "pri"),
    [("warn", 84), ("notice", 85), ("info", 86), ("debug", 87)],
)
def test_warning_and_below_keep_their_level(fmt, level, pri):
    line = f"Sat Dec  6 07:05:09 2026 authpriv.{level} dropbear[860]: Child connection from 10.0.10.10:47216"
    # authpriv is facility 10; the day stays space-padded as RFC 3164 wants
    assert fmt(line) == f"<{pri}>Dec  6 07:05:09 flint-sofia dropbear[860]: Child connection from 10.0.10.10:47216"


def test_unparsed_line_is_sent_as_is_at_notice(fmt):
    assert fmt("garbage") == "<13>garbage"


# The gate: the NAS copy goes out only while the Loki receiver is unreachable,
# because every line Log Center stores wakes the NAS disks (2026-12-30).


@pytest.fixture
def gate():
    lua = lua51.LuaRuntime()
    module = lua.execute(SCRIPT.read_text())
    clock = {"t": 0.0}
    loki = {"up": True, "probes": 0}

    def loki_up():
        loki["probes"] += 1
        return loki["up"]

    send = module.gate(lambda: clock["t"], loki_up)

    def feed(packet, at):
        clock["t"] = at
        return list(send(packet).values())

    return feed, loki


def test_nothing_goes_to_the_nas_while_loki_is_up(gate):
    feed, loki = gate
    assert [feed(f"l{i}", i * 10) for i in range(30)] == [[]] * 30
    # one probe per minute of lines, not one per line
    assert loki["probes"] == 5


def test_loki_going_down_flushes_recent_lines_then_sends_each_line(gate):
    feed, loki = gate
    feed("old", 0)
    feed("a", 200)
    feed("b", 250)
    loki["up"] = False
    # "old" is more than 5 minutes before "c" and was dropped from the ring;
    # the outage shows at the next probe, 60 s after the last one at 200 s
    assert feed("c", 400) == ["a", "b", "c"]
    assert feed("d", 410) == ["d"]


def test_the_nas_copy_stops_once_loki_answers_again(gate):
    feed, loki = gate
    loki["up"] = False
    assert feed("a", 0) == ["a"]
    loki["up"] = True
    assert feed("b", 30) == ["b"]  # not probed yet
    assert feed("c", 60) == []
    assert feed("d", 70) == []
