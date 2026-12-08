"""Tests for the pure logic in ios_rig_wifi. Run: uv run --with pytest --with cryptography pytest cli/ios_assets/wifi"""

import plistlib
from types import SimpleNamespace
from datetime import UTC, datetime, timedelta

import pytest
from cryptography.hazmat.primitives.asymmetric import ec

from ios_rig_wifi import (
    DEFAULT_PAIRING_PORT,
    Config,
    Rig,
    candidate_ports,
    connect_failure_reason,
    describe_nserror,
    idle_expired,
    launch_failure_reason,
    matching_certificate,
    needs_resign,
    profile_plist,
    runner_for_attempt,
    should_scan,
    should_try_resign,
    summarise_battery,
    wda_failure_reason,
    wda_runners,
    worth_scanning,
)


@pytest.mark.parametrize(
    "cached,scanned,want",
    [
        (None, [], [DEFAULT_PAIRING_PORT]),
        (50000, [], [50000, DEFAULT_PAIRING_PORT]),
        (DEFAULT_PAIRING_PORT, [DEFAULT_PAIRING_PORT, 60000], [DEFAULT_PAIRING_PORT, 60000]),
        (None, [60000, 61000], [DEFAULT_PAIRING_PORT, 60000, 61000]),
    ],
)
def test_candidate_ports_orders_cached_then_default_then_scan(cached, scanned, want):
    assert candidate_ports(cached, scanned) == want


@pytest.mark.parametrize(
    "last,now,cooldown,want",
    [
        (None, 1000.0, 300, True),  # never failed
        (900.0, 1000.0, 300, False),  # inside the window
        (700.0, 1000.0, 300, True),  # window over
        (1500.0, 1000.0, 300, True),  # clock went backwards: fail toward working
    ],
)
def test_should_scan_respects_the_cooldown(last, now, cooldown, want):
    assert should_scan(last, now, cooldown) is want


def test_summarise_battery_keeps_the_charger_fields():
    raw = {"CurrentCapacity": 100, "IsCharging": False, "ExternalConnected": True, "FullyCharged": True, "Voltage": 4300}
    assert summarise_battery(raw) == {"percent": 100, "charging": False, "external_power": True, "fully_charged": True}


def test_summarise_battery_handles_no_data():
    assert summarise_battery(None) is None
    assert summarise_battery({}) is None


@pytest.mark.parametrize(
    "message,needle",
    [
        ("Failed to launch process with bundle identifier 'me.viktorbarzin.wda.xctrunner'.", "may have expired"),
        ("0xe8008011 This provisioning profile has expired", "signature expired"),
        ("The application could not be launched because the Developer App Certificate is not trusted", "Trust"),
        ("No such service: com.apple.dt.testmanagerd.remote", "disk image"),
        ("something new", "something new"),
    ],
)
def test_wda_failure_reason_names_the_fix(message, needle):
    assert needle in wda_failure_reason(message)


@pytest.mark.parametrize(
    "user_info,want",
    [
        (
            {"NSLocalizedDescription": "Timed out while enabling automation mode.", "NSUnderlyingError": "x"},
            "com.apple.dt.XCTest 3: Timed out while enabling automation mode. (NSUnderlyingError=x)",
        ),
        (None, "com.apple.dt.XCTest 3"),
    ],
)
def test_describe_nserror_shows_what_the_phone_said(user_info, want):
    err = SimpleNamespace(domain="com.apple.dt.XCTest", code=3, user_info=user_info)
    assert describe_nserror(err) == want


def test_launch_failure_reason_points_at_the_signature():
    msg = "The request to open \"x\" failed. : Failed to launch process with bundle identifier 'x'."
    assert "signature has most likely expired" in launch_failure_reason("x", msg)
    assert launch_failure_reason("x", "something else") == "something else"


def test_resolve_phone_falls_back_to_the_pinned_address():
    import socket

    from ios_rig_wifi import resolve_phone

    def broken(_host):
        raise socket.gaierror("no such name")

    assert resolve_phone("iphone-london.viktorbarzin.lan", "192.168.9.205", broken) == "192.168.9.205"
    assert resolve_phone("iphone-london.viktorbarzin.lan", "192.168.9.205", lambda h: "10.1.2.3") == "10.1.2.3"


def test_connect_failure_reason_names_a_locked_phone():
    assert "phone is locked" in connect_failure_reason("The device has not been unlocked recently")
    assert connect_failure_reason("timed out") == "timed out"
    # The passcode must stay on (it holds the RemotePairing record).
    assert "no passcode is set" not in connect_failure_reason("The device has not been unlocked recently")


def test_only_connection_errors_mean_try_another_port():
    import asyncio

    from ios_rig_wifi import means_port_moved

    assert means_port_moved(ConnectionRefusedError())
    assert means_port_moved(TimeoutError())
    assert means_port_moved(asyncio.IncompleteReadError(b"", 4))
    ConnectionTerminatedError = type("ConnectionTerminatedError", (Exception,), {})
    assert means_port_moved(ConnectionTerminatedError())
    # The phone answered: scanning other ports would only hide its reason.
    assert not means_port_moved(RuntimeError("The device has not been unlocked recently"))


@pytest.mark.parametrize(
    "explicit,want",
    [
        (None, ["com.facebook.WebDriverAgentRunner.xctrunner.26NB4W97WL"]),
        ("a.xctrunner, b.xctrunner", ["a.xctrunner", "b.xctrunner"]),
        ("  ", ["com.facebook.WebDriverAgentRunner.xctrunner.26NB4W97WL"]),
    ],
)
def test_wda_runners_is_the_devvm_signed_build_unless_overridden(explicit, want):
    assert wda_runners(explicit) == want


@pytest.mark.parametrize("attempts,want", [(0, "a"), (1, "a"), (2, "b"), (3, "a"), (4, "b")])
def test_runner_for_attempt_tries_each_build_in_turn(attempts, want):
    assert runner_for_attempt(["a", "b"], attempts) == want


NOW = datetime(2026, 10, 15, tzinfo=UTC)


@pytest.mark.parametrize(
    "expires,want",
    [
        (None, True),
        (NOW + timedelta(days=7), False),
        (NOW + timedelta(days=3, minutes=1), False),
        (NOW + timedelta(days=3), True),
        (NOW - timedelta(hours=1), True),
    ],
)
def test_needs_resign_three_days_before_the_profile_lapses(expires, want):
    assert needs_resign(expires, NOW) is want


def test_profile_plist_reads_the_xml_inside_the_cms_envelope():
    body = plistlib.dumps({"ExpirationDate": NOW, "Entitlements": {"get-task-allow": True}}, fmt=plistlib.FMT_XML)
    wrapped = b"0\x82\x10\x00junk" + body + b"\x00trailing-signature"
    assert profile_plist(wrapped) == {"ExpirationDate": NOW.replace(tzinfo=None), "Entitlements": {"get-task-allow": True}}


def _self_signed(key):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes
    from cryptography.x509.oid import NameOID

    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "t")])
    return (
        x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
        .serial_number(1).not_valid_before(NOW).not_valid_after(NOW + timedelta(days=1))
        .sign(key, hashes.SHA256())
    )


def test_matching_certificate_picks_the_leaf_for_our_key():
    ours, other = ec.generate_private_key(ec.SECP256R1()), ec.generate_private_key(ec.SECP256R1())
    leaf, ca = _self_signed(ours), _self_signed(other)
    assert matching_certificate([ca, leaf], ours) is leaf
    assert matching_certificate([ca], ours) is None


# ------------------------------------------------------------ on demand only


@pytest.mark.parametrize(
    "last,now,idle,busy,want",
    [
        (1000.0, 1599.0, 600, False, False),  # inside the idle window
        (1000.0, 1600.0, 600, False, True),  # idle long enough: stop
        (1000.0, 5000.0, 600, True, False),  # a request or a re-sign is still running
        (1000.0, 500.0, 600, False, False),  # clock went backwards: keep serving
    ],
)
def test_idle_expired_stops_only_an_idle_service(last, now, idle, busy, want):
    assert idle_expired(last, now, idle, busy) is want


def test_worth_scanning_only_when_the_phone_answered():
    ConnectionTerminatedError = type("ConnectionTerminatedError", (Exception,), {})
    # Host up, port closed or not RemotePairing: the port may have moved.
    assert worth_scanning([ConnectionRefusedError()])
    assert worth_scanning([TimeoutError(), ConnectionTerminatedError()])
    # Silence or no route: the phone is off the network, and 16k probes
    # would not find it (the 2026-12-04 sweeps of an absent phone).
    assert not worth_scanning([TimeoutError()])
    assert not worth_scanning([OSError(113, "No route to host")])
    assert not worth_scanning([])


H = 3600.0


@pytest.mark.parametrize(
    "expires,last_attempt,want",
    [
        (NOW + timedelta(days=7), None, False),  # signature fine
        (None, None, True),  # never signed, never tried
        (NOW + timedelta(days=1), NOW.timestamp() - 7 * H, True),  # last try long ago
        (NOW + timedelta(days=1), NOW.timestamp() - 1 * H, False),  # tried an hour ago: wait
        (NOW + timedelta(days=1), NOW.timestamp() + 1 * H, True),  # clock went backwards
    ],
)
def test_should_try_resign_limits_apple_logins_across_restarts(expires, last_attempt, want):
    assert should_try_resign(expires, last_attempt, NOW) is want


def _rig(tmp_path):
    cfg = Config(
        udid="u", host="phone.invalid", fallback_ip="192.0.2.1", listen="127.0.0.1:0",
        wda_runners=["a"], apple_id="a@example.invalid", state_dir=tmp_path,
        scan_cooldown=3600, idle_seconds=600,
    )
    return Rig(cfg)


def test_background_loops_leave_the_phone_alone_without_a_tunnel(tmp_path, monkeypatch):
    """Nothing but a request may open the tunnel: the always-on loops that
    reconnected on their own were what kept sweeping the phone."""
    import asyncio

    rig = _rig(tmp_path)

    async def no_connect():
        raise AssertionError("a background loop opened the tunnel")

    def no_probe():
        raise AssertionError("a background loop probed WDA on the phone")

    monkeypatch.setattr(rig, "rsd", no_connect)
    monkeypatch.setattr(rig, "wda_ready", no_probe)

    async def run():
        for loop in (rig.keep_wda(), rig.keep_signed()):
            with pytest.raises(TimeoutError):
                await asyncio.wait_for(loop, 0.2)

    asyncio.run(run())


def test_a_cancelled_scan_still_starts_the_cooldown(tmp_path, monkeypatch):
    """The outer connect deadline cancelled sweeps half way, before the old
    code wrote its marker, so the next attempt swept again."""
    import asyncio

    import ios_rig_wifi

    rig = _rig(tmp_path)

    async def hang(*_a, **_k):
        await asyncio.sleep(3600)

    monkeypatch.setattr(ios_rig_wifi.asyncio, "open_connection", hang)

    async def run():
        task = asyncio.create_task(rig._scan("192.0.2.1"))
        await asyncio.sleep(0.05)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert await rig._scan("192.0.2.1") == []  # inside the cooldown: no probes

    asyncio.run(run())
    assert (tmp_path / "last-scan").exists()


def test_open_gives_the_phone_more_than_one_second_to_answer(tmp_path, monkeypatch):
    """pymobiledevice3's 1 s TCP connect bound timed out against a dozing
    London phone and buried its "not been unlocked recently" (infra#276)."""
    import asyncio

    pytest.importorskip("pymobiledevice3")
    from pymobiledevice3.remote import tunnel_service as ts
    from pymobiledevice3.remote import userspace_tunnel as ut

    import ios_rig_wifi

    rig = _rig(tmp_path)
    monkeypatch.setattr(rig, "_phone_ip", lambda: "192.0.2.1")
    monkeypatch.setattr(ts, "TIMEOUT", 1)
    monkeypatch.setattr(ut, "_create_no_root_tunnel_provider", ut._create_no_root_tunnel_provider)

    class LockedPhone:
        def __init__(self, **_k):
            pass

        async def aopen(self):
            raise RuntimeError("The device has not been unlocked recently")

    monkeypatch.setattr(ut, "UserspaceRsdTunnel", LockedPhone)
    with pytest.raises(ios_rig_wifi.PhoneUnavailable, match="phone is locked"):
        asyncio.run(rig._open())
    assert ts.TIMEOUT >= ios_rig_wifi.PHONE_TCP_CONNECT_TIMEOUT
