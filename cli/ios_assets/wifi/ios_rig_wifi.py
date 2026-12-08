"""Drive the iOS rig phone over Wi-Fi from the devvm, with no Mac in the loop.

`homelab ios wifi-fg` runs this as an on-demand service: a `homelab ios` verb
starts it, and it exits after IOS_RIG_IDLE_SECONDS with no request. While it
runs it holds one RemotePairing tunnel to the phone (pymobiledevice3,
userspace, no root), keeps the developer disk image mounted, keeps
WebDriverAgent running while its free-team signature is valid, and serves a
small HTTP API on loopback that the Go CLI calls. One process has to own the
tunnel anyway: WDA lives only as long as the process that launched its
XCUITest session.

Only a request opens the tunnel. The background loops (WDA, re-signing) act
on a tunnel a request opened and never reconnect on their own, so an idle or
absent phone sees no traffic from this box.

The pairing comes from the London Mac (docs/runbooks/ios-test-rig.md):
~/.pymobiledevice3/remote_<UDID>.plist, with `host_identifier` set to the
Mac's host id, because the phone stores the host under the id of the machine
that paired it.
"""

import asyncio
import json
import logging
import logging.handlers
import os
import plistlib
import shutil
import socket
import subprocess
import time
import urllib.error
import urllib.request
import zipfile
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, TypeVar

log = logging.getLogger("ios-rig-wifi")

T = TypeVar("T")

# The phone's RemotePairing control channel. 49152 is where iOS 26 put it on
# the rig phone; it is not guaranteed, so a miss falls back to a port scan.
DEFAULT_PAIRING_PORT = 49152
# Seconds to bring the tunnel up and the disk image mounted. The first mount
# downloads the image; later ones are cached, and a locked phone can make the
# mount hang rather than fail, so this is the bound on that wait.
CONNECT_TIMEOUT = 150
SCAN_RANGE = (49152, 65535)
# Seconds pymobiledevice3 may take to open the TCP connection to the phone.
# Its own bound is 1 s (tunnel_service.TIMEOUT), which is less than enough
# from Sofia to a London phone (ping RTT 50-100 ms) that dozes while locked:
# on 2026-12-08 (infra#276) about one connect in three missed it, and the
# service then reported "no RemotePairing answer ... TimeoutError" instead of
# the phone's own "not been unlocked recently". At 5 s, 6 of 6 got through.
PHONE_TCP_CONNECT_TIMEOUT = 5
WDA_PORT = 8100
# WebDriverAgent signed on the devvm (see resign_wda). isideload appends the
# team id to the bundle id it signs, so this is Appium's prebuilt runner id
# plus the free team's id. It is the only WDA on the phone since 2026-12-05:
# the Mac's Xcode build took a free-team app slot and is gone.
LINUX_WDA_RUNNER = "com.facebook.WebDriverAgentRunner.xctrunner.26NB4W97WL"
# Free-team profiles last 7 days; renew with this much left so one failed
# night does not cost the taps.
RESIGN_MARGIN = timedelta(days=3)
RESIGN_CHECK_SECONDS = 6 * 3600
# How often the background loops look for a tunnel a request opened. Local
# only: no packet leaves the box while there is no tunnel.
TUNNEL_POLL_SECONDS = 5.0
# Installed by playbooks/devvm.yml.
WDASIGN = Path("/opt/ios-rig/bin/wdasign")
RCODESIGN = Path("/opt/ios-rig/bin/rcodesign")
WDA_UNSIGNED = Path("/opt/ios-rig/wda/WebDriverAgentRunner-Runner.zip")


@dataclass
class Config:
    udid: str
    host: str
    fallback_ip: str
    listen: str
    wda_runners: list[str]
    apple_id: str
    state_dir: Path
    scan_cooldown: float
    idle_seconds: float

    @classmethod
    def from_env(cls) -> "Config":
        env = os.environ.get
        return cls(
            udid=env("IOS_RIG_UDID", "00008110-001614D03442801E"),
            host=env("IOS_RIG_PHONE_HOST", "iphone-london.viktorbarzin.lan"),
            # The phone's fixed address on the London Wi-Fi (the wifi app's
            # manager page), used when the name does not resolve.
            fallback_ip=env("IOS_RIG_PHONE_ADDR", "192.168.8.205"),
            listen=env("IOS_RIG_WIFI_LISTEN", "127.0.0.1:8102"),
            wda_runners=wda_runners(env("IOS_RIG_WDA_RUNNERS")),
            apple_id=env("IOS_RIG_APPLE_ID", "vbarzin@gmail.com"),
            state_dir=Path(env("IOS_RIG_STATE_DIR", str(Path.home() / ".local/state/ios-rig"))),
            scan_cooldown=float(env("IOS_RIG_SCAN_COOLDOWN_SECONDS", "3600")),
            # Long enough to cover the gaps in one test session (shot, tap,
            # shot), short enough that a forgotten session ends on its own.
            idle_seconds=float(env("IOS_RIG_IDLE_SECONDS", "600")),
        )


# ---------------------------------------------------------------- pure logic


def wda_runners(explicit: str | None) -> list[str]:
    """WDA runner bundle ids to launch, in order of preference: the build the
    devvm signs itself, unless IOS_RIG_WDA_RUNNERS lists others."""
    if explicit and explicit.strip():
        return [r.strip() for r in explicit.split(",") if r.strip()]
    return [LINUX_WDA_RUNNER]


def runner_for_attempt(runners: list[str], attempts: int) -> str:
    """The runner for launch number `attempts` (1-based): each build in
    turn, so one with a lapsed signature does not block the other."""
    return runners[max(attempts - 1, 0) % len(runners)]


def needs_resign(expires: datetime | None, now: datetime) -> bool:
    return expires is None or expires - now <= RESIGN_MARGIN


def profile_plist(mobileprovision: bytes) -> dict[str, Any]:
    """The plist inside a .mobileprovision, which wraps it in a CMS envelope."""
    start, end = mobileprovision.index(b"<?xml"), mobileprovision.index(b"</plist>") + len(b"</plist>")
    return plistlib.loads(mobileprovision[start:end])


def matching_certificate(certs: list[Any], private_key: Any) -> Any | None:
    """The certificate in a signature's chain that belongs to our key."""
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

    ours = private_key.public_key().public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
    for cert in certs:
        if cert.public_key().public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo) == ours:
            return cert
    return None


def resolve_phone(host: str, fallback_ip: str, resolver: Callable[[str], str] = socket.gethostbyname) -> str:
    """The phone's address by name, or the pinned lease when DNS has no
    answer, so a Technitium outage does not take the rig with it."""
    try:
        return resolver(host)
    except OSError:
        return fallback_ip


def candidate_ports(cached: int | None, scanned: list[int]) -> list[int]:
    """Order to try pairing ports in: the last one that worked, the usual one,
    then whatever a scan found. No duplicates, order kept."""
    out: list[int] = []
    for p in [cached, DEFAULT_PAIRING_PORT, *scanned]:
        if p is not None and p not in out:
            out.append(p)
    return out


def should_scan(last_scan: float | None, now: float, cooldown: float) -> bool:
    """A scan is 16k connection attempts. Without a cooldown a phone that is
    simply away turns the reconnect loop into a port scanner (the Mac
    discovery had exactly this bug, see #13488). A clock that went backwards
    reads as "long ago" so recovery is never blocked."""
    if last_scan is None:
        return True
    elapsed = now - last_scan
    return elapsed < 0 or elapsed >= cooldown


def worth_scanning(errors: list[BaseException]) -> bool:
    """Scan for a moved pairing port only when the phone is on the network:
    it refused the connection, or answered with something that is not
    RemotePairing. Silence or "no route to host" means the phone is away,
    and on 2026-12-04 sweeping an absent phone cost 31,827 connections in
    20 minutes, 80% of all London traffic."""
    return any(
        isinstance(e, ConnectionRefusedError) or type(e).__name__ == "ConnectionTerminatedError" for e in errors
    )


def idle_expired(last_activity: float, now: float, idle: float, busy: bool) -> bool:
    """The service stops itself after `idle` seconds with no request, unless
    a request or a re-sign is still running. A clock that went backwards
    reads as "just used", which keeps serving."""
    if busy:
        return False
    elapsed = now - last_activity
    return elapsed >= idle


def should_try_resign(expires: datetime | None, last_attempt: float | None, now: datetime) -> bool:
    """Re-sign when the profile is near its end, at most once per
    RESIGN_CHECK_SECONDS. The last attempt is kept on disk because the
    service now restarts with every session; without it each restart would
    log in to Apple again. A clock that went backwards allows a try."""
    if not needs_resign(expires, now):
        return False
    if last_attempt is None:
        return True
    elapsed = now.timestamp() - last_attempt
    return elapsed < 0 or elapsed >= RESIGN_CHECK_SECONDS


def summarise_battery(raw: dict[str, Any] | None) -> dict[str, Any] | None:
    """The few fields that answer "is it on the charger and how full"."""
    if not raw:
        return None
    return {
        "percent": raw.get("CurrentCapacity"),
        "charging": bool(raw.get("IsCharging")),
        "external_power": bool(raw.get("ExternalConnected")),
        "fully_charged": bool(raw.get("FullyCharged")),
    }


SAFARI_SETTINGS_HINT = (
    "Safari automation is switched off on the phone: Settings > Apps > Safari > Advanced, "
    "turn on Web Inspector and Remote Automation"
)


def launch_failure_reason(bundle_id: str, message: str) -> str:
    """A refused launch is almost always a lapsed free-team signature."""
    if "failed to launch process" in message.lower():
        return (
            f"iOS refused to launch {bundle_id}: if it is a sideloaded app, its free-team signature has "
            "most likely expired (7 days); rebuild it with `homelab ios install <dir>`. Otherwise check "
            "the bundle id with `homelab ios apps`."
        )
    return message


LOCKED_HINT = (
    "the phone is locked, so iOS refuses developer services: someone in London has to unlock it "
    "with its passcode (keep the passcode on: removing it deletes the RemotePairing record), "
    "and keep Settings > Display & Brightness > Auto-Lock on Never"
)


def means_port_moved(exc: BaseException) -> bool:
    """Only a connection that never got an answer suggests the pairing port
    moved. Anything else is the phone answering, and scanning other ports
    would bury its reason (a locked phone read as a 150-second timeout)."""
    if type(exc).__name__ == "ConnectionTerminatedError":  # pymobiledevice3: a port that is not RemotePairing
        return True
    return isinstance(exc, (OSError, TimeoutError, asyncio.IncompleteReadError))


def connect_failure_reason(message: str) -> str:
    """Name the fix for the connection failures a person can do something about."""
    if "not been unlocked" in message.lower():
        return LOCKED_HINT
    return message


def describe_nserror(err: Any) -> str:
    """pymobiledevice3 logs the phone's NSError as a bare object address, which
    hides why UI testing would not start. Show the domain, code and what the
    phone said instead."""
    head = f"{err.domain} {err.code}"
    info = dict(err.user_info or {})
    if not info:
        return head
    desc = info.pop("NSLocalizedDescription", None)
    rest = ", ".join(f"{k}={v}" for k, v in info.items())
    text = f"{head}: {desc}" if desc else head
    return f"{text} ({rest})" if rest else text


def wda_failure_reason(message: str) -> str:
    """Turn an XCUITest launch error into what a person can act on."""
    low = message.lower()
    if "provisioning profile has expired" in low:
        return (
            "WDA would not launch: its free-team signature expired (7 days). "
            "The service re-signs it on the devvm; `homelab ios doctor` shows wda-signature."
        )
    if "failed to launch process" in low:
        return (
            "iOS refused to launch WDA: its 7-day signature may have expired (doctor's wda-signature shows "
            "when it expires), or the launch raced another session that was ending. The service retries."
        )
    if "not trusted" in low:
        return "WDA's developer certificate is not trusted: Settings > General > VPN & Device Management > Trust."
    if "testmanagerd" in low or "no such service" in low:
        return "Developer services are missing: the developer disk image is not mounted."
    return message


# ---------------------------------------------------------------- the device


class PhoneUnavailable(RuntimeError):
    pass


@dataclass
class WdaState:
    task: asyncio.Task | None = None
    last_error: str | None = None
    started_at: float | None = None
    attempts: int = 0


@dataclass
class SignState:
    expires: datetime | None = None
    last_error: str | None = None


@dataclass
class Rig:
    cfg: Config
    _rsd: Any = None
    _tunnel: Any = None
    _lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    _connected_port: int | None = None
    _last_error: str | None = None
    wda: WdaState = field(default_factory=WdaState)
    signing: SignState = field(default_factory=SignState)
    # Requests and re-signs in progress, and when the last one ended; the idle
    # stop reads both.
    busy: int = 0
    last_activity: float = field(default_factory=time.monotonic)

    def begin(self) -> None:
        self.busy += 1
        self.last_activity = time.monotonic()

    def end(self) -> None:
        self.busy -= 1
        self.last_activity = time.monotonic()

    # -- addressing

    def _phone_ip(self) -> str:
        return resolve_phone(self.cfg.host, self.cfg.fallback_ip)

    def _read_state(self, name: str) -> str | None:
        try:
            return (self.cfg.state_dir / name).read_text().strip()
        except OSError:
            return None

    def _write_state(self, name: str, value: str) -> None:
        self.cfg.state_dir.mkdir(parents=True, exist_ok=True)
        (self.cfg.state_dir / name).write_text(value)

    async def _scan(self, ip: str) -> list[int]:
        last = self._read_state("last-scan")
        last_ts = float(last) if last else None
        if not should_scan(last_ts, time.time(), self.cfg.scan_cooldown):
            return []
        # Written before the first probe, so a scan that a deadline cancels
        # half way still starts the cooldown. Writing it only after a failed
        # scan let every cancelled one be followed by another.
        self._write_state("last-scan", str(time.time()))
        sem = asyncio.Semaphore(256)

        async def probe(port: int) -> int | None:
            async with sem:
                try:
                    _, w = await asyncio.wait_for(asyncio.open_connection(ip, port), 2)
                    w.close()
                    return port
                except (TimeoutError, OSError):
                    return None

        found = [p for p in await asyncio.gather(*(probe(p) for p in range(SCAN_RANGE[0], SCAN_RANGE[1] + 1))) if p]
        # 62078 is classic lockdown and 8100 is WDA; neither is the pairing channel.
        return [p for p in found if p not in (62078, WDA_PORT)]

    # -- tunnel

    async def _open(self) -> Any:
        from pymobiledevice3.remote import tunnel_service as ts
        from pymobiledevice3.remote import userspace_tunnel as ut
        from pymobiledevice3.remote.tunnel_service import create_core_device_tunnel_service_using_remotepairing

        ts.TIMEOUT = max(ts.TIMEOUT, PHONE_TCP_CONNECT_TIMEOUT)

        ip = self._phone_ip()
        cached = self._read_state("pairing-port")
        ports = candidate_ports(int(cached) if cached else None, [])
        errors: list[str] = []
        failures: list[BaseException] = []

        async def attempt(port: int) -> Any:
            async def provider(serial, autopair, remotepairing_fallback=True):
                svc = await create_core_device_tunnel_service_using_remotepairing(self.cfg.udid, ip, port, autopair=False)
                return svc, None

            ut._create_no_root_tunnel_provider = provider
            tunnel = ut.UserspaceRsdTunnel(serial=self.cfg.udid)
            rsd = await asyncio.wait_for(tunnel.aopen(), 60)
            return tunnel, rsd

        for round_ in (0, 1):
            for port in ports:
                try:
                    self._tunnel, rsd = await attempt(port)
                    self._connected_port = port
                    self._write_state("pairing-port", str(port))
                    log.info("tunnel up to %s:%s (%s %s)", ip, port, rsd.product_type, rsd.product_version)
                    return rsd
                except Exception as e:
                    if not means_port_moved(e):
                        # The phone answered (locked, unpaired, ...): its reason
                        # is the useful part, and other ports will not change it.
                        raise PhoneUnavailable(connect_failure_reason(str(e) or type(e).__name__)) from e
                    errors.append(f"{port}: {type(e).__name__} {e}"[:200])
                    failures.append(e)
            if round_ == 0:
                if not worth_scanning(failures):
                    break
                ports = [p for p in candidate_ports(None, await self._scan(ip)) if p not in ports]
                if not ports:
                    break
        raise PhoneUnavailable(f"no RemotePairing answer from {self.cfg.host} ({ip}): " + "; ".join(errors[-4:]))

    async def rsd(self) -> Any:
        async with self._lock:
            if self._rsd is None:
                try:
                    # Bounded: a tunnel or mount that never answers would hold
                    # this lock, and every request behind it, forever. The
                    # mount can download the disk image, hence the long bound.
                    async with asyncio.timeout(CONNECT_TIMEOUT):
                        self._rsd = await self._open()
                        await self._ensure_ddi()
                    self._last_error = None
                except Exception as e:
                    self._last_error = connect_failure_reason(str(e) or type(e).__name__)
                    log.warning("connecting to the phone failed: %s", self._last_error)
                    tunnel, self._tunnel, self._rsd = self._tunnel, None, None
                    if tunnel is not None:
                        try:
                            await tunnel.aclose()
                        except Exception:
                            log.debug("tunnel close failed", exc_info=True)
                    raise
            return self._rsd

    async def drop(self) -> None:
        async with self._lock:
            tunnel, self._tunnel, self._rsd = self._tunnel, None, None
            if tunnel is not None:
                try:
                    await tunnel.aclose()
                except Exception:
                    log.debug("tunnel close failed", exc_info=True)

    async def call(self, fn: Callable[[Any], Awaitable[T]], timeout: float = 60) -> T:
        """Run fn(rsd) with a deadline; on a transport error or a hang, rebuild
        the tunnel and retry once. Without the deadline one call that never
        returned left every later request waiting (seen 2026-10-12)."""
        for attempt in (0, 1):
            rsd = await self.rsd()
            try:
                return await asyncio.wait_for(fn(rsd), timeout)
            except (TimeoutError, ConnectionError, OSError, asyncio.IncompleteReadError) as e:
                log.warning("device call failed (%s), rebuilding the tunnel", e)
                await self.drop()
                if attempt:
                    raise PhoneUnavailable(str(e)) from e
        raise AssertionError("unreachable")

    async def _ensure_ddi(self) -> None:
        from pymobiledevice3.exceptions import AlreadyMountedError
        from pymobiledevice3.services.mobile_image_mounter import MobileImageMounterService, auto_mount

        async with MobileImageMounterService(lockdown=self._rsd) as m:
            if await m.is_image_mounted("Personalized"):
                return
        log.info("mounting the developer disk image")
        try:
            await auto_mount(self._rsd)
        except AlreadyMountedError:
            pass

    # -- operations

    async def screenshot(self) -> bytes:
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot

        async def op(rsd: Any) -> bytes:
            async with DvtProvider(rsd) as dvt, Screenshot(dvt) as s:
                return await s.get_screenshot()

        return await self.call(op)

    async def apps(self, include_system: bool) -> dict[str, Any]:
        from pymobiledevice3.services.installation_proxy import InstallationProxyService

        async def op(rsd: Any) -> dict[str, Any]:
            async with InstallationProxyService(lockdown=rsd) as ip:
                apps = await ip.get_apps(application_type="Any" if include_system else "User")
            return {
                b: {
                    "name": a.get("CFBundleDisplayName") or a.get("CFBundleName"),
                    "version": a.get("CFBundleShortVersionString"),
                    "type": a.get("ApplicationType"),
                }
                for b, a in sorted(apps.items())
            }

        return await self.call(op)

    async def launch(self, bundle_id: str, args: list[str]) -> int:
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.process_control import ProcessControl

        async def op(rsd: Any) -> int:
            async with DvtProvider(rsd) as dvt, ProcessControl(dvt) as pc:
                try:
                    return await pc.launch(bundle_id, arguments=args)
                except Exception as e:
                    if isinstance(e, (ConnectionError, OSError)):
                        raise
                    raise RuntimeError(launch_failure_reason(bundle_id, str(e))) from e

        return await self.call(op)

    async def install(self, ipa: bytes) -> None:
        from pymobiledevice3.services.installation_proxy import InstallationProxyService

        async def op(rsd: Any) -> None:
            async with InstallationProxyService(lockdown=rsd) as ip:
                await ip.install_from_bytes(ipa)

        await self.call(op, timeout=600)

    async def location(self, lat: float | None, lon: float | None) -> None:
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.location_simulation import LocationSimulation

        async def op(rsd: Any) -> None:
            async with DvtProvider(rsd) as dvt, LocationSimulation(dvt) as loc:
                if lat is None or lon is None:
                    await loc.clear()
                else:
                    await loc.set(lat, lon)

        await self.call(op)

    async def safari(self, url: str, script: str | None, settle: float) -> dict[str, Any]:
        """Open url in real Safari through Web Inspector automation. Needs
        Settings > Apps > Safari > Advanced > Web Inspector and Remote
        Automation on the phone; no signing is involved. Starting an
        automation session ends WDA's XCTest session (measured 2026-10-12);
        keep_wda restarts WDA about 30 seconds later."""
        from pymobiledevice3.exceptions import RemoteAutomationNotEnabledError, WebInspectorNotEnabledError
        from pymobiledevice3.services.web_protocol.driver import WebDriver
        from pymobiledevice3.services.webinspector import SAFARI, WebinspectorService

        async def op(rsd: Any) -> dict[str, Any]:
            inspector = WebinspectorService(lockdown=rsd)
            try:
                await inspector.connect()
            except (WebInspectorNotEnabledError, RemoteAutomationNotEnabledError) as e:
                raise RuntimeError(SAFARI_SETTINGS_HINT) from e
            try:
                try:
                    session = await inspector.automation_session(await inspector.open_app(SAFARI))
                except (WebInspectorNotEnabledError, RemoteAutomationNotEnabledError) as e:
                    raise RuntimeError(SAFARI_SETTINGS_HINT) from e
                driver = WebDriver(session)
                await driver.start_session()
                try:
                    await driver.get(url)
                    await asyncio.sleep(settle)
                    result = await driver.execute_script(script) if script else None
                    return {"title": await driver.get_title(), "url": await driver.get_current_url(), "result": result}
                finally:
                    await session.stop_session()
            finally:
                await inspector.close()

        return await self.call(op, timeout=180)

    async def battery(self) -> dict[str, Any] | None:
        from pymobiledevice3.services.diagnostics import DiagnosticsService

        async def op(rsd: Any) -> dict[str, Any] | None:
            async with DiagnosticsService(lockdown=rsd) as d:
                return summarise_battery(await d.get_battery())

        return await self.call(op, timeout=15)

    # -- WebDriverAgent

    def wda_url(self) -> str:
        return f"http://{self._phone_ip()}:{WDA_PORT}"

    def wda_ready(self) -> bool:
        try:
            with urllib.request.urlopen(self.wda_url() + "/status", timeout=3) as r:
                return bool(json.load(r).get("value", {}).get("ready"))
        except (OSError, ValueError, urllib.error.URLError):
            return False

    async def start_wda(self) -> None:
        from pymobiledevice3.dtx.ns_types import NSError
        from pymobiledevice3.services.dvt.testmanaged.xcuitest import TestConfig, XCUITestService

        setattr(NSError, "__str__", describe_nserror)

        if self.wda.task is not None and not self.wda.task.done():
            return
        rsd = await self.rsd()
        self.wda.attempts += 1
        runner = runner_for_attempt(self.cfg.wda_runners, self.wda.attempts)
        log.info("launching WDA from %s", runner)
        cfg = await TestConfig.create_for(rsd, runner)
        self.wda.started_at = time.time()
        self.wda.task = asyncio.create_task(XCUITestService(rsd).run(cfg), name="wda")

    async def keep_wda(self) -> None:
        """Keep WDA up while a request holds the tunnel open. After a failure,
        wait longer each time (capped at 30 minutes) so an expired signature
        costs one launch attempt per half hour, not one per loop. With no
        tunnel it does nothing: reconnecting is a request's job."""
        while True:
            if self._rsd is None:
                await asyncio.sleep(TUNNEL_POLL_SECONDS)
                continue
            delay = 30.0
            try:
                if not self.wda_ready():
                    task = self.wda.task
                    if task is not None and task.done():
                        exc = task.exception()
                        self.wda.last_error = wda_failure_reason(str(exc)) if exc else "WDA exited"
                        self.wda.task = None
                        delay = min(1800.0, 30.0 * (2 ** min(self.wda.attempts, 6)))
                    elif task is None:
                        await asyncio.wait_for(self.start_wda(), 120)
                else:
                    self.wda.last_error = None
                    self.wda.attempts = 0
            except Exception as e:  # noqa: BLE001
                self.wda.last_error = wda_failure_reason(str(e))
                delay = min(1800.0, 30.0 * (2 ** min(self.wda.attempts, 6)))
            await asyncio.sleep(delay)

    # -- signing WebDriverAgent on the devvm

    def _signature_file(self) -> Path:
        return self.cfg.state_dir / "wda-signature.json"

    def signature_expiry(self) -> datetime | None:
        try:
            return datetime.fromisoformat(json.loads(self._signature_file().read_text())["expires"])
        except (OSError, ValueError, KeyError):
            return None

    def _sign_bundle(self) -> tuple[bytes, datetime]:
        """Sign Appium's prebuilt WDA for the rig phone, return the .ipa and
        its profile's expiry. Blocking; runs in a thread.

        wdasign (isideload) does the Apple side: login, certificate, App IDs,
        7-day profile. Its signer leaves the test bundle under its own App
        ID, which has no profile on the phone, so amfid refuses to load it
        ("No matching profile found"). rcodesign then re-signs the bundle,
        giving the test bundle the main app's entitlements, which the
        installed profile covers."""
        from cryptography.hazmat.primitives.serialization import (
            Encoding,
            NoEncryption,
            PrivateFormat,
            load_der_private_key,
            pkcs7,
        )

        state = self.cfg.state_dir / "isideload"
        work = self.cfg.state_dir / "wda-build"
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(mode=0o700, parents=True)
        with zipfile.ZipFile(WDA_UNSIGNED) as z:
            z.extractall(work)
        app = next(work.glob("*.app"))
        xctest = next((app / "PlugIns").glob("*.xctest"))
        for dsym in (app / "PlugIns").glob("*.dSYM"):
            shutil.rmtree(dsym)
        main_id = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
        # Signing needs every nested bundle id under the main one.
        info = plistlib.loads((xctest / "Info.plist").read_bytes())
        info["CFBundleIdentifier"] = main_id + ".tests"
        (xctest / "Info.plist").write_bytes(plistlib.dumps(info))

        password = subprocess.run(
            ["homelab", "vault", "get", "id.apple.com", "--field", "password"],
            capture_output=True, text=True, check=True, timeout=60,
        ).stdout.strip()
        signed = subprocess.run(
            [str(WDASIGN), self.cfg.apple_id, str(app), self.cfg.udid, str(state)],
            env={**os.environ, "ISIDELOAD_PASSWORD": password}, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=600, check=False,
        )
        if signed.returncode == 3:
            raise RuntimeError("Apple asked for a 2FA code; sign once by hand, see docs/runbooks/ios-test-rig.md")
        if signed.returncode != 0:
            last = signed.stderr.strip().splitlines()[-1:] or ["no output"]
            raise RuntimeError(f"wdasign failed: {last[0]}")

        key = load_der_private_key(next(state.glob("sideload/*/key")).read_bytes(), password=None)
        cms = subprocess.run(
            [str(RCODESIGN), "extract", "cms-raw", str(app / plistlib.loads((app / "Info.plist").read_bytes())["CFBundleExecutable"])],
            capture_output=True, check=True, timeout=60,
        ).stdout
        cert = matching_certificate(pkcs7.load_der_pkcs7_certificates(cms), key)
        if cert is None:
            raise RuntimeError("no certificate in the signature matches the stored key")
        profile = profile_plist((app / "embedded.mobileprovision").read_bytes())
        pem = work / "identity.pem"
        pem.touch(mode=0o600)
        pem.write_bytes(
            key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()) + cert.public_bytes(Encoding.PEM)
        )
        entitlements = work / "entitlements.plist"
        entitlements.write_bytes(plistlib.dumps(profile["Entitlements"]))
        (xctest / "embedded.mobileprovision").unlink(missing_ok=True)
        rel = xctest.relative_to(app)
        subprocess.run(
            [str(RCODESIGN), "sign", "--pem-file", str(pem), "--team-name", profile["TeamIdentifier"][0],
             "-e", str(entitlements), "-e", f"{rel}:{entitlements}", str(app)],
            capture_output=True, check=True, timeout=300,
        )
        pem.unlink()

        ipa = work / "wda.ipa"
        with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
            # File entries only: pymobiledevice3 reads the app name from the
            # first entry, and a bare "Payload/" entry makes it reject the IPA.
            for f in sorted(p for p in app.rglob("*") if p.is_file()):
                z.write(f, "Payload/" + str(f.relative_to(work)))
        data = ipa.read_bytes()
        shutil.rmtree(work, ignore_errors=True)
        return data, profile["ExpirationDate"].replace(tzinfo=UTC)

    async def resign_wda(self) -> dict[str, Any]:
        """Sign WDA on the devvm and install it over Wi-Fi. The phone is
        checked first, so an absent phone costs no Apple login."""
        self.begin()
        try:
            await self.rsd()
            self._write_state("resign-attempted", str(time.time()))
            ipa, expires = await asyncio.to_thread(self._sign_bundle)
            await self.install(ipa)
        except Exception as e:
            self.signing.last_error = str(e)
            log.warning("WDA re-sign failed: %s", e)
            raise
        finally:
            self.end()
        self._signature_file().write_text(json.dumps({"expires": expires.isoformat(), "signed_at": datetime.now(UTC).isoformat()}))
        self.signing.expires, self.signing.last_error = expires, None
        # Installing replaced the running build; launch the fresh one first.
        self.wda.attempts = 0
        log.info("WDA re-signed on the devvm, profile valid until %s", expires.isoformat())
        return {"expires": expires.isoformat()}

    async def keep_signed(self) -> None:
        """Renew the devvm-signed WDA before its 7-day profile lapses. The
        service runs only on demand now, so this happens in the first session
        after the profile has 3 days or less left, once a request has opened
        the tunnel."""
        while True:
            if self._rsd is None:
                await asyncio.sleep(TUNNEL_POLL_SECONDS)
                continue
            if WDASIGN.exists() and RCODESIGN.exists() and WDA_UNSIGNED.exists():
                self.signing.expires = self.signature_expiry()
                last = self._read_state("resign-attempted")
                if should_try_resign(self.signing.expires, float(last) if last else None, datetime.now(UTC)):
                    try:
                        await self.resign_wda()
                    except Exception as e:  # noqa: BLE001
                        log.debug("re-sign will retry in a later session: %s", e)
            await asyncio.sleep(TUNNEL_POLL_SECONDS)

    async def status(self) -> dict[str, Any]:
        out: dict[str, Any] = {"host": self.cfg.host, "checked_at": datetime.now(UTC).isoformat()}
        if self._rsd is None and self._lock.locked():
            # Someone is already connecting; answer now rather than queue
            # behind a connect that can take minutes (mount included).
            out.update(connected=False, error="connecting to the phone, try again shortly")
            return out
        try:
            rsd = await self.rsd()
            out.update(
                connected=True,
                pairing_port=self._connected_port,
                product_type=rsd.product_type,
                ios=rsd.product_version,
            )
        except Exception as e:  # noqa: BLE001
            out.update(connected=False, error=connect_failure_reason(str(e)) or self._last_error)
            return out
        try:
            out["battery"] = await self.battery()
        except Exception as e:  # noqa: BLE001
            out["battery_error"] = str(e)
        ready = self.wda_ready()
        out["wda"] = {"ready": ready, "url": self.wda_url() if ready else None, "error": None if ready else self.wda.last_error}
        expires = self.signing.expires or self.signature_expiry()
        out["wda_signature"] = {"expires": expires.isoformat() if expires else None, "error": self.signing.last_error}
        return out


# ---------------------------------------------------------------- HTTP API


def build_app(rig: Rig) -> Any:
    from fastapi import FastAPI, HTTPException, Request
    from fastapi.responses import Response
    from pydantic import BaseModel

    app = FastAPI(title="ios-rig-wifi")

    @app.middleware("http")
    async def track_activity(request: Request, call_next: Callable[[Request], Awaitable[Response]]) -> Response:
        rig.begin()
        try:
            return await call_next(request)
        finally:
            rig.end()

    class LaunchBody(BaseModel):
        bundle_id: str
        args: list[str] = []

    class SafariBody(BaseModel):
        url: str
        script: str | None = None
        settle: float = 2.0

    class LocationBody(BaseModel):
        lat: float | None = None
        lon: float | None = None

    async def guarded(coro: Awaitable[T]) -> T:
        try:
            return await coro
        except PhoneUnavailable as e:
            raise HTTPException(503, str(e)) from e
        except Exception as e:
            raise HTTPException(500, f"{type(e).__name__}: {e}") from e

    @app.get("/status")
    async def status() -> dict[str, Any]:
        return await rig.status()

    @app.get("/screenshot")
    async def screenshot() -> Response:
        return Response(await guarded(rig.screenshot()), media_type="image/png")

    @app.get("/apps")
    async def apps(system: bool = False) -> dict[str, Any]:
        return await guarded(rig.apps(system))

    @app.post("/launch")
    async def launch(body: LaunchBody) -> dict[str, Any]:
        return {"pid": await guarded(rig.launch(body.bundle_id, body.args))}

    @app.post("/install")
    async def install(request: Request) -> dict[str, Any]:
        await guarded(rig.install(await request.body()))
        return {"installed": True}

    @app.post("/safari")
    async def safari(body: SafariBody) -> dict[str, Any]:
        return await guarded(rig.safari(body.url, body.script, body.settle))

    @app.post("/location")
    async def location(body: LocationBody) -> dict[str, Any]:
        await guarded(rig.location(body.lat, body.lon))
        return {"simulated": body.lat is not None}

    @app.post("/resign")
    async def resign() -> dict[str, Any]:
        return await guarded(rig.resign_wda())

    @app.post("/reconnect")
    async def reconnect() -> dict[str, Any]:
        await rig.drop()
        return await rig.status()

    return app


async def stop_when_idle(rig: Rig, server: Any) -> None:
    """Ask uvicorn to exit once the service has been idle for idle_seconds.
    It exits 0, so systemd leaves it stopped until a verb starts it again."""
    while True:
        await asyncio.sleep(min(30.0, rig.cfg.idle_seconds / 4))
        if idle_expired(rig.last_activity, time.monotonic(), rig.cfg.idle_seconds, rig.busy > 0):
            log.info("idle for %.0fs, stopping", rig.cfg.idle_seconds)
            server.should_exit = True
            return


async def serve(cfg: Config) -> None:
    import uvicorn

    rig = Rig(cfg)
    host, port = cfg.listen.rsplit(":", 1)
    server = uvicorn.Server(uvicorn.Config(build_app(rig), host=host, port=int(port), log_level="warning"))
    tasks = [
        asyncio.create_task(rig.keep_wda(), name="keep-wda"),
        asyncio.create_task(rig.keep_signed(), name="keep-signed"),
        asyncio.create_task(stop_when_idle(rig, server), name="stop-when-idle"),
    ]
    try:
        await server.serve()
    finally:
        for task in tasks:
            task.cancel()
        await rig.drop()


def main() -> None:
    cfg = Config.from_env()
    # User-unit journals are not kept on the devvm, so the service also logs to
    # a small rotating file: ~/.local/state/ios-rig/service.log.
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    handlers: list[logging.Handler] = [
        logging.StreamHandler(),
        logging.handlers.RotatingFileHandler(cfg.state_dir / "service.log", maxBytes=1_000_000, backupCount=2),
    ]
    logging.basicConfig(
        level=os.environ.get("IOS_RIG_LOG", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        handlers=handlers,
    )
    asyncio.run(serve(cfg))


if __name__ == "__main__":
    main()
