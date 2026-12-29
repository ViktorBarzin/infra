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
