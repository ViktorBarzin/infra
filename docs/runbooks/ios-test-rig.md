# Runbook: iOS test rig

A personal iPhone in London, on a charger, driven from the devvm. Since
2026-10-12 the devvm reaches it directly over Wi-Fi, so day-to-day testing
works with the MacBook away. Since 2026-10-15 the devvm also re-signs
WebDriverAgent, so taps keep working too; the Mac is still where Xcode
projects are built. Since 2026-12-05 the devvm-signed WebDriverAgent is the
only one on the phone: the Mac's own copy, its `wda-run` and `wda-resign`
jobs and the `ios shot` path through Appium were retired, which frees one of
the three free-team app slots. Sideloads and drives custom builds with a free
Apple ID, no paid Apple Developer Program membership.

Built 2026-09-12 around the Mac; the Wi-Fi path was added 2026-10-12. Every
number and error message here was measured on the real rig on those days.

## Wi-Fi path (no Mac needed)

`ios-rig-wifi.service` (a `systemd --user` unit running `homelab ios wifi-fg`)
holds an Apple RemotePairing tunnel to the phone with
[pymobiledevice3](https://github.com/doronz88/pymobiledevice3), in userspace,
with no root. It keeps the developer disk image mounted, keeps WebDriverAgent
running while its signature is valid, and serves a small HTTP API on
`127.0.0.1:8102` that `homelab ios` calls.

**The rig runs on demand only.** Since 2026-12-05 nothing on the devvm
connects to the phone or the London LAN until a verb needs it:

- A verb that needs the phone starts the service with `systemctl --user
  start ios-rig-wifi.service` and waits for the loopback API.
- The first request opens the tunnel. That took about 17 seconds when
  measured on 2026-10-12. Later requests reuse the tunnel.
- The service stops itself after 10 minutes with no request
  (`IOS_RIG_IDLE_SECONDS`, default 600). It exits with status 0, so systemd
  leaves it stopped until the next verb.
- Only a request opens the tunnel. The WDA and re-signing loops use a tunnel
  that a request opened, and never reconnect on their own.
- A verb that needs the Mac opens an SSH forward for its own length. No unit
  holds a forward, and there is no doctor timer.

Ten minutes covers the pauses inside one test session, such as shot, tap,
shot. It also limits a forgotten session to 20 WDA status probes. Driving
WebDriverAgent directly, without a verb, is not a request. To keep a long
session open, run any verb or `curl -s 127.0.0.1:8102/status`.

Why: until then the service, a tunnel unit and a doctor timer ran all the
time. On 2026-12-04 they made 31,827 connections from the devvm to the phone
in 20 minutes, 80% of London's traffic records. Those were two sweeps of
ports 49152-65535 for a phone that was off the network. The tunnel unit also
swept 192.168.8.0/24 for the absent Mac every 5 minutes. Viktor asked for the
rig to run on demand only.

```mermaid
flowchart TD
  CLI["homelab ios<br/>devvm"] -->|HTTP, loopback| SVC["ios-rig-wifi.service<br/>pymobiledevice3"]
  SVC -->|RemotePairing, TCP 49152| P["iPhone, iphone-london<br/>192.168.8.205"]
  CLI -->|W3C WebDriver, taps| WDA["WebDriverAgent :8100<br/>on the phone"]
  WDA --- P
  SVC -->|re-signs and installs WDA<br/>when a session finds it near expiry| WDA
  MAC["MacBook, when present"] -.->|USB: build Xcode projects| P
```

| Works with the Mac away | Verb |
|---|---|
| Screenshots | `homelab ios shot out.png` |
| Real Safari: open a page, read title and URL, run JavaScript | `homelab ios shot out.png --url <u>`, `homelab ios safari <u> [--js ...]` |
| Launch any installed app | `homelab ios launch <bundle-id>`, `homelab ios shot out.png --app <bundle-id>` |
| Install a signed `.ipa` | `homelab ios install app.ipa` |
| Simulate GPS position | `homelab ios location 51.5,-0.12`, `homelab ios location clear` |
| Taps (the devvm renews WDA's 7-day signature) | `homelab ios shot out.png --tap X,Y` |
| List apps, battery and charger state | `homelab ios apps`, `homelab ios doctor` |

`ios shot --url` opens the page through WebDriverAgent when WDA is running,
and through Safari's Web Inspector automation otherwise. `ios safari` always
uses Web Inspector automation, because that is what can run JavaScript and
read the title. Starting a Web Inspector automation session ends WDA's XCTest
session (measured 2026-10-12: WDA survived screenshots, launches and app
listing, and died after one `ios safari`), and the service restarts WDA about
30 seconds later.

Still needs the Mac: building an Xcode project (`homelab ios install <dir>`).
WebDriverAgent is re-signed on the devvm, see "Signing WebDriverAgent on the
devvm"; if that fails, taps stop when the signature lapses and everything else
in the table keeps working.

**How the pairing works.** The phone accepts a RemotePairing connection only
from a host it has paired with. The record was created on the Mac over the
cable, promptlessly, with `pymobiledevice3 lockdown remotepairing --pair`, and
copied to the devvm. That command needs pymobiledevice3 11 or later; the Mac
keeps one at `~/.cache/pmd3-rig/bin/pymobiledevice3` for re-pairing, separate
from the older copy in `~/.local/bin`. The phone stores the host under the id of the machine
that paired it, `uuid3(NAMESPACE_DNS, <hostname>)`, so the devvm's copy carries
`host_identifier` = the Mac's id (`D757B748-2247-3FF8-A777-B9E222BD5591`).
Without that key, pair-verify fails and the phone logs
`PairVerify server M3 find peer failed ... kNotFoundErr`. Both records live in
Vault at `secret/ios-rig` (base64), and `homelab ios bootstrap --units-only`
restores any that are missing into `~/.pymobiledevice3/` at mode 600.

> [!WARNING]
> **Keep the phone's passcode on.** iOS accepts developer connections over
> Wi-Fi only from a phone with a passcode, and turning the passcode off
> deletes the RemotePairing record on the phone. Turning it back on does not
> restore the record. Measured on 2026-12-06: with the passcode off, and again
> after it was back on, the phone closed every connection at the first
> handshake message (`ConnectionTerminatedError` in `_attempt_pair_verify`).
> Recovery needs the cable: run `lockdown remotepairing --pair` on the Mac,
> add `host_identifier` to the new record, copy it to the devvm, update
> `remote_pair_record` in `secret/ios-rig`, and push a new pairing file into
> SideStore (see "SideStore on the phone").

**Things that did not work, so they are not used.** Classic lockdown over
Wi-Fi (port 62078): iOS 26 resets the connection at the first request even
with a valid pair record. Accessibility "press" to tap without WDA: the focus
moves, but iOS only performs the action for debuggable apps, so it does
nothing in Settings or other Apple apps.

**Requirements on the phone.** Auto-Lock set to Never: a locked phone refuses
every developer service, and the service reports "the phone is locked"
(measured 2026-10-12, when the phone locked after coming off the cable). On
the guest SSID
`5G-Tower` with Private Wi-Fi Address set to Fixed, so its name and fixed
address (`iphone-london`, 192.168.8.205, on the wifi app's manager page
`devices.viktorbarzin.me/admin`) keep matching; for Safari, Settings >
Apps > Safari > Advanced > Web Inspector and Remote Automation switched on.

**Python.** The tunnel's TLS-PSK needs Python 3.13 or later (3.12 fails with
`NO_CIPHERS_AVAILABLE`). The devvm playbook builds `/opt/ios-rig/venv` on a
uv-managed 3.13 and pins pymobiledevice3, because the service reaches into its
userspace-tunnel internals. Bump the pin on purpose and re-run `homelab ios
doctor`.

## At a glance

| Component | Where | What |
|---|---|---|
| iPhone 13 Pro `00008110-001614D03442801E` | London, on the cable | the device under test, iOS 26.5.2 at setup |
| `me.viktorbarzin.appium` | Mac LaunchAgent | Appium 3.5.2 + `xcuitest` 11.17.1, bound to `127.0.0.1:4723` |
| `me.viktorbarzin.ios-rig-build` | Mac LaunchAgent, on demand | builds an Xcode project with the free team and installs it |
| `me.viktorbarzin.ios-rig-awake` | Mac LaunchAgent, KeepAlive | `caffeinate -s`, stops the laptop sleeping the rig away |
| `ios-rig-wifi.service` | devvm, `systemd --user`, started by verbs, stops after 10 idle minutes | the Wi-Fi path: RemotePairing tunnel to the phone, loopback API on 8102 |
| SSH forward of Appium 4723 | devvm, opened by `ios doctor` for its own length | no verb drives the phone through Appium since 2026-12-05; `homelab ios tunnel-fg` holds one open by hand |
| `homelab ios` | this repo, `cli/` | every verb; the Mac-side assets are embedded in the binary |

```mermaid
flowchart TD
  CLI["homelab ios<br/>devvm, Sofia"]
  SVC["ios-rig-wifi.service<br/>devvm, loopback :8102"]
  BUILD["ios-rig-build agent<br/>Mac, on demand"]
  P["iPhone 13 Pro<br/>WebDriverAgent :8100"]

  CLI --> SVC
  SVC -->|RemotePairing tunnel, over WireGuard and Wi-Fi| P
  SVC -->|re-signs WDA on the devvm, 3 days before it lapses| P
  CLI -->|Wi-Fi, WebDriver protocol| P
  BUILD -->|USB, CoreDevice: Xcode builds| P
```

```stats
7 | days a free certificate lasts
4 | days between WDA re-signs
3 | sideloaded apps at once
2 | slots left after WebDriverAgent
```

For apps the Mac builds, the USB cable carries signing and installs through
CoreDevice. Everything else, WebDriverAgent included, goes over **Wi-Fi** from
the devvm. That split is forced
rather than chosen, and the next section explains what forces it.

## Constraints that shape everything else

> [!IMPORTANT]
> The rig deliberately does not use usbmuxd. Everything below follows from
> that, and it is the first thing to understand before changing anything.

**The lockdown pairing could not be established when the rig was built, and
the design still assumes it is absent.** On 2026-09-12 Stolen Device
Protection gated "Trust This Computer" behind Face ID with no passcode
fallback, the enrolled face belonged to the phone's previous owner, and every
`idevicepair pair` returned `user denied the trust dialog`. Turning Stolen
Device Protection off is itself Face-ID gated, with a one-hour delay away from
familiar locations.

**On 2026-09-19 that pairing was present**: `idevicepair validate` returned
`SUCCESS`, `idevice_id -l` listed the device and `idevicename` answered. It
appeared during a session where the phone was re-cabled and a passcode was
entered to trust a developer certificate. Which of those established it was
not isolated, and nothing has confirmed it survives a reboot or an unpair, so
treat it as present rather than dependable.

Nothing in the rig was changed to use it, and that is deliberate: everything
load-bearing goes through CoreDevice, which is the record we have kept
continuously. While the lockdown pairing holds it additionally makes
`idevicesyslog` device logs, `ideviceinstaller`, `idevicescreenshot` and
`iproxy` available, which are useful for debugging by hand. Taps, gestures,
screenshots, page source and `mobile: deepLink` never needed it. Installing
builds still goes through `devicectl device install app`.

> [!NOTE]
> A **default** Appium session does need that pairing and fails with `Could
> not find a pair record for device`. This rig never takes that path. It
> passes `appium:webDriverAgentUrl`, which makes the driver proxy straight to
> a WebDriverAgent already running on the device and skip the usbmux attach
> entirely.

**iOS 17+ keeps two independent pairing records.** CoreDevice has its own
RemoteXPC pairing, created by `devicectl manage pair`, alongside the classic
lockdown pairing that usbmuxd uses. They break independently, so `devicectl`
can report `pairingState: paired` with a live tunnel while `idevicepair
validate` fails. Everything that has to work unattended goes through
CoreDevice, because that record is the one we can actually keep.

**Signing has to happen in the Aqua GUI session.** `xcodebuild` over SSH fails
at `CodeSign ... errSecInternalComponent`, because the login keychain holding
the signing key is not reachable from a Background session. `launchctl
managername` prints `Background` in an SSH session and `Aqua` in a login
session. That is why the Xcode build job is a LaunchAgent with
`LimitLoadToSessionType: Aqua` rather than something the devvm runs over SSH.
`homelab ios install <dir>` starts it on demand.

**The phone cannot be wiped.** Activation Lock is held by a different Apple ID
than the one that signs the builds. Erase All Content and Settings would need
that account's password to reactivate, so "wipe and start over" is not
available as a recovery step, and nothing below assumes it.

**Free personal team limits.** Certificates last 7 days, at most 3 sideloaded
apps are installed at once, and at most 10 App IDs can be registered per week.
WebDriverAgent permanently occupies one of the 3 slots, leaving 2 for apps
under test. A free team also cannot sign push notifications, App Groups, Live
Activities, Wallet, HealthKit, iCloud or associated domains; builds needing
those install and run but lose the feature.

**The build host is a corporate machine, and it travels.** It is DEP-enrolled
and MDM-managed, runs an internally packaged Xcode, and `xcode-select` points
at CommandLineTools. Changing that needs sudo we do not have, so every Xcode
call sets `DEVELOPER_DIR` explicitly, defaulting to the newest
`/Applications/Xcode*.app` because device management replaces Xcode versions
in place (26.6 was swapped for 27.0 and 27.1 on 2026-10-12, which broke a
pinned path). Each new Xcode needs its license accepted once with `sudo
<Xcode>/Contents/Developer/usr/bin/xcodebuild -license accept`; until then
`xcodebuild` refuses to run, though `devicectl` still works. When the laptop
leaves, building and re-signing wait for it; the Wi-Fi path carries on.

## Signing WebDriverAgent on the devvm

Since 2026-10-15 the devvm signs WebDriverAgent itself, so taps keep working
while the Mac is away. The Wi-Fi service runs on demand, so it checks once a
request has opened the tunnel. It re-signs when the 7-day free-team profile
has 3 days or less left, then installs the new build over Wi-Fi. It tries at
most once per 6 hours, across restarts (`~/.local/state/ios-rig/resign-attempted`),
so a failing re-sign does not log in to Apple on every session. If nobody
uses the rig for more than 7 days, the next session re-signs before taps
work. `homelab ios doctor` shows the expiry as `wda-signature`.

```mermaid
flowchart TD
    zip["Appium's unsigned runner<br/>/opt/ios-rig/wda"] --> wdasign
    vault["Vault id.apple.com"] --> wdasign
    wdasign["wdasign (isideload)<br/>login, certificate, App IDs, 7-day profile"] --> rcodesign
    rcodesign["rcodesign<br/>re-signs the bundle"] --> install["service installs it over Wi-Fi"]
    install --> wda["keep_wda launches it"]
```

The pieces, all installed by `playbooks/devvm.yml`:

| piece | what it does |
|---|---|
| `/opt/ios-rig/bin/wdasign` | built from `cli/ios_assets/wdasign` on [isideload](https://github.com/nab138/isideload); Apple ID login, device registration, certificate, App IDs and the profile |
| `/opt/ios-rig/bin/rcodesign` | re-signs the bundle wdasign produced |
| `/opt/ios-rig/wda/WebDriverAgentRunner-Runner.zip` | Appium's prebuilt runner, same version as the Mac's driver |
| `~/.local/state/ios-rig/isideload/` | the anisette identity Apple trusts after one 2FA code, and the signing key |

The runner's bundle id is `com.facebook.WebDriverAgentRunner.xctrunner.26NB4W97WL`
(isideload appends the team id). It is the only WebDriverAgent on the phone since
2026-12-05; `IOS_RIG_WDA_RUNNERS` overrides it.

Why two signers: isideload signs the test bundle under its own App ID
(`….tests`), and only the main app's profile is installed on the phone, so
amfid refuses to load the test bundle (`No matching profile found`, seen in
the phone's syslog). rcodesign re-signs the test bundle with the main app's
entitlements, which that profile covers. The certificate is never revoked to
make room: apps the Mac builds are signed with another one.

### When Apple asks for a 2FA code

Apple trusts the anisette identity in `~/.local/state/ios-rig/isideload/`
after one code. It asks again if that directory is lost, and possibly after
the Apple ID password changes. The service then reports "Apple asked for a
2FA code" in doctor. Sign once by hand, typing the code when prompted:

```sh
d=$(mktemp -d) && unzip -q /opt/ios-rig/wda/WebDriverAgentRunner-Runner.zip -d "$d"
ISIDELOAD_PASSWORD="$(homelab vault get id.apple.com --field password)" \
  /opt/ios-rig/bin/wdasign <apple-id> "$d"/*.app 00008110-001614D03442801E ~/.local/state/ios-rig/isideload
rm -rf "$d"
systemctl --user start ios-rig-wifi.service
curl -s -X POST http://127.0.0.1:8102/resign   # sign and install for real
```

### History

On 2026-10-12 every third-party Apple ID login failed with `-80045`, from the
devvm and from the Mac. On 2026-10-14 Apple changed GrandSlam login again and
rejected clients that sent a macOS or Android client identity
([iloader#921](https://github.com/nab138/iloader/issues/921)). isideload's
fix the same day (commit `d424b17`) takes the client identity from the
anisette server, and its default server (`ani.jkcoxson.com`) reports a
Windows iTunes one. Impactor/plumesign 2.7.0 still sent a hardcoded identity
and got HTTP 401 at the first login step. Expect this part to break again when
Apple changes the login; doctor shows the failure. There is no second WebDriverAgent to fall
back on: taps stop until the signer works again, while screenshots, Safari,
launch and installs keep working.

## Where the code lives

Everything is `homelab ios`. The Go half (`cli/ios.go`, `cli/cmd_iosrig.go`)
owns the devvm side; the Mac side stays shell and plists in `cli/ios_assets/`
because it has to run under `launchd`, and it is embedded in the binary so
`bootstrap` works without a checkout.

> [!NOTE]
> The command file is `cmd_iosrig.go`, not `cmd_ios.go`. Go reads a trailing
> `_<GOOS>` in a file name as an implicit build constraint and `ios` is a real
> GOOS, so the obvious name excluded the file from every build here while
> compiling cleanly on its own. The symptom is `undefined: iosCommands` with no
> error reported in the file itself.

The capability catalog (`homelab how`) knows about the rig, and a test asserts
that no entry still claims no iOS instrument exists — that claim was what kept
agents from reaching for it.

## What autonomous operation needs

Everything below was measured on 2026-09-12. The rig runs unattended only
while all of it holds, and two of them are human-dependent by design.

| Link | Held by | Fails when |
|---|---|---|
| WireGuard Sofia to London | OPNsense and the Flint | tunnel down |
| Phone on Wi-Fi | Flint static lease `iphone-london`, `ios-rig-wifi.service` | it changes SSID or its private address, or drops off Wi-Fi |
| Phone on the charger | the charger | unplugged; `doctor` reports `power` |
| Mac reachable (building and re-signing only) | Flint static lease, Technitium record | it leaves the London LAN |
| Mac **awake** | `me.viktorbarzin.ios-rig-awake` running `caffeinate -s` | on battery, where the assertion deliberately does not apply |
| Mac **logged in** | a human, once per boot | **any reboot**, see below |
| Phone cabled and booted | the cable | unplugged |
| Phone **unlocked** | Auto-Lock setting | **the screen locks**, see below |
| Developer Mode on | survives reboots | a factory reset |
| Certificate under 7 days old | the Wi-Fi service, for WDA only, in a session that opens the tunnel with 3 days or less left | your own apps, which need a reinstall; or nobody uses the rig for 7 days, after which WDA needs a re-sign **and** a trust tap |

### The phone must stay unlocked

A locked phone can still be screenshotted, and nothing else. Measured: a
`deepLink` on a locked device fails with
`FBSOpenApplicationServiceErrorDomain Code=1`, WebDriverAgent's listener on
port 8100 stops answering, and `POST /wda/unlock` times out without unlocking,
because WebDriverAgent cannot get past a passcode.

So **set Auto-Lock to Never**, in Settings, Display & Brightness, Auto-Lock.
The phone is permanently on the cable, so there is no battery cost. Without
it the rig stops the first time the screen times out and stays stopped until
someone picks the phone up.

The screen stays on but dark: brightness 0%, Auto-Brightness off (Settings,
Accessibility, Display & Text Size). A Shortcuts personal automation sets
brightness back to 0% every day at 22:00, without asking, in case someone
turned it up. Screenshots and WebDriverAgent work the same at 0%, because
screenshots read what the screen shows, not its light. Measured on 2026-12-06
on the 8 W MagSafe charger, screen at 0% and WebDriverAgent stopped: the phone
draws about 1.1 W (`SystemLoad` in `PowerTelemetryData` of the
`IOPMPowerSource` ioregistry entry, read with pymobiledevice3's
`DiagnosticsService`).

**After the phone restarts or locks**, a person in London has to:

1. Unlock the phone with its passcode. Until then the service logs
   `DeviceLocked` or `the phone is locked` (iOS answers the tunnel request
   with "The device has not been unlocked recently"). A locked phone also
   dozes its Wi-Fi, so connecting to it can take more than a second.
   pymobiledevice3's own bound is 1 s and the service raises it to
   `PHONE_TCP_CONNECT_TIMEOUT` (5 s). Without that, a locked phone was
   reported as `no RemotePairing answer ... 49152: TimeoutError` (infra#276).
   Doctor's `phone-unlocked` reads the lock state through devicectl on the
   Mac. When devicectl cannot read it (for example with `ddi-services`
   unavailable) the check says `unknown`. It does not say `unlocked`, so
   believe `phone-wifi`.
2. Type the passcode if the phone shows "Enable UI Automation" for XCTest.
   See "WebDriverAgent fails with 'Timed out while enabling automation mode'".

If WDA then reports "Developer services are missing: the developer disk image
is not mounted" right after the service logged `mounting the developer disk
image`, the service's list of developer services is out of date. Run
`curl -X POST 127.0.0.1:8102/reconnect` to rebuild it. Seen on 2026-12-06.

`doctor` checks this first and fails in about 10 seconds rather than spending
the WebDriverAgent retry window on something no restart can fix.

### FileVault means a reboot needs a human

FileVault is on, so after any reboot the Mac sits at the pre-boot login screen
with the disk still encrypted. No SSH, no Aqua session, no LaunchAgents. There
is no unattended path through that, and disabling FileVault on a
corporate-managed laptop is not the answer. A Mac reboot simply ends autonomous
operation until someone types the password.

### Sleep

The Mac is configured to sleep one minute after the display sleeps, and the
display sleeps at ten, even on AC. Left alone, it would take the rig down about
eleven minutes after the last keypress. `caffeinate -s` holds
`PreventSystemSleep` for as long as the agent runs, which needs no `sudo` and
still lets the laptop sleep normally on battery. `doctor` reports whether the
assertion is actually held rather than whether the agent is merely loaded.

## Normal operation

```sh
homelab ios doctor          # check every link in the chain
homelab ios wda-url         # where WebDriverAgent is listening now
homelab ios apps            # what is installed, against the 3-app cap
homelab ios shot /tmp/shot.png
homelab ios shot /tmp/shot.png --url https://example.com
homelab ios shot /tmp/shot.png --tap 200,400
```

## Sideloading an app

```sh
homelab ios install <project-dir> [--scheme S] [--bundle-id B] [--no-launch]
```

It copies the project to the Mac, builds it there in the Aqua session with the
free team, installs with `devicectl device install app`, and launches it.
`--scheme` defaults to the directory name and `--bundle-id` to
`me.viktorbarzin.<dirname>` lowercased.

The project can carry its own `.xcodeproj`, or a `project.yml` for xcodegen,
which is regenerated on every build so no generated file has to live in git.
`cli/ios_assets/testapp/` is a minimal app that exists to verify this path
works; it is not a template to copy.

> [!IMPORTANT]
> Each **new** bundle identifier consumes one of the 10 App IDs a free account
> may register per week, and each installed app one of the 3 slots, of which
> WebDriverAgent permanently holds one. Reusing a bundle id costs neither.
> `homelab ios apps` shows what is currently taking up space.

Builds go through `devicectl`, not `ideviceinstaller`, because the lockdown
pairing `ideviceinstaller` needs is blocked on this phone.

> [!IMPORTANT]
> **Nothing checks the rig until someone uses it.** There is no doctor timer
> since 2026-12-05: it connected to the phone and swept the London LAN four
> times a day. Run `homelab ios doctor` before a session. Viktor decided on
> 2026-09-19 that the rig does not need alerting, since it is driven on
> demand rather than relied on continuously. If alerting is wanted later,
> `secret/viktor` in Vault already holds `slack_bot_token`, and
> `scripts/cluster_healthcheck.sh` has the established pattern.
>
> The devvm user journal is not persisted, and Loki's `devvm-journal` job does
> not carry user-slice units. So `journalctl --user` and a Loki query both come
> back empty. The Wi-Fi service also logs to
> `~/.local/state/ios-rig/service.log`.

`doctor` is the first thing to run for any symptom. It starts the Wi-Fi
service if it is stopped. It reports each link separately, so it
distinguishes "the laptop is away" from "the certificate expired". Healthy means 0 failing. Measured on 2026-12-05 with
WebDriverAgent up and the phone on Wi-Fi only, off the Mac's cable and the
charger: 12 ok, with warnings for power, the two cable-only checks (`device`,
`ddi-services`), the iOS version and the lockdown pairing.

`doctor` reports Appium twice, because there are two separate things to know.
The `appium` check curls the Mac's own loopback over SSH, which says the server
is running. The `appium-forward` check opens an SSH forward to
`127.0.0.1:4723` on the devvm and asks Appium through it, the same way
`homelab ios tunnel-fg` does. No verb drives the phone through Appium since
2026-12-05. A green `appium` alongside a red `appium-forward` means the
server is fine and the forward is not.

The phone takes a DHCP lease and WebDriverAgent rebinds on every restart, so
its address is never hardcoded. The Wi-Fi service reports the address WDA
answers on in its `/status`, and `homelab ios wda-url` prints it.

## SideStore on the phone

SideStore 0.7.0-alpha re-signs sideloaded apps on the phone itself, so an app
such as the TripIt shell keeps working past its 7 days without the devvm or
the Mac. It takes one of the 3 free-team slots, next to WebDriverAgent. Our own
anisette server (`stacks/anisette`) is scaled to 0, so SideStore uses the
public `ani.jkcoxson.com` instead (infra#229).

How it was installed, in the order it has to happen:

1. **Sign it with WebDriverAgent's certificate.** Run `wdasign` on the
   extracted `SideStore.app`, as in "When Apple asks for a 2FA code" above.
   isideload recognises SideStore, embeds that certificate as
   `ALTCertificate.p12` and adds the app group, so SideStore reuses the
   certificate and revokes nothing. Then `homelab ios install <ipa>`.
2. **LocalDevVPN** from the App Store (`com.jkcoxson.LocalDevVPN`). Set
   Tunnel IP `10.7.0.2/30` and Device IP `10.7.0.1/32`, and turn on
   auto-connect. With the default `10.7.1.1/32` SideStore reports that the
   device is not reachable.
3. **Pairing file.** SideStore reads only
   `Documents/ALTPairingFile.mobiledevicepairing` in its own container. A copy
   inside the app bundle or in `Info.plist` is ignored. Build the plist from
   the rig's RemotePairing record `~/.pymobiledevice3/remote_<UDID>.plist`:
   `identifier` is its `host_identifier`, plus `public_key` and
   `private_key`. Write it with pymobiledevice3's `HouseArrestService` for
   `com.SideStore.SideStore.26NB4W97WL` over `ios_rig_wifi.Rig`, with the
   Wi-Fi service stopped. Never commit the file: it holds the pairing's
   private key.
4. **Anisette**, in SideStore Settings: on-device anisette off (restart the
   app after changing it), server `https://ani.jkcoxson.com`, and client info
   override
   `<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>`.
5. **Health Check**, under Settings, Techy Things, must read "SideStore Ready":
   Wi-Fi, VPN tunnel, device reachable, pairing file verified.
6. **Sign in** with `vbarzin@gmail.com`. Apple sends a 2FA code to Viktor's
   devices, and SideStore's prompt waits only a few minutes, so someone at the
   phone or holding a code must be ready. Keep Apple logins to one at a time,
   about 15 minutes apart: more than 3 in 10 minutes returns `-22406`.

To refresh, open My Apps and tap the days button next to an app. SideStore's
own log is in `Documents/ConsoleLogs/` in its container, readable the same way
as step 3; the phone's system log redacts it. A good refresh logs
`Operation: refresh ... Status: SUCCESS`, keeps the same certificate serial,
and installs a new profile that expires 7 days later. `MisagentService` lists
the installed profiles and their expiry dates.

## Rebuilding from nothing

```sh
homelab ios bootstrap --dry-run     # see what would change
homelab ios bootstrap               # tooling, all three LaunchAgents, the devvm unit
homelab ios bootstrap --units-only  # this box's systemd unit alone, no Mac needed
```

A full `bootstrap` starts by checking it can SSH to the Mac and stops there if
it cannot, since almost everything it does happens on the Mac. The devvm unit
is the exception: it is written locally from the embedded assets and the Mac
plays no part, so `--units-only` works while the laptop is away. It writes
`ios-rig-wifi.service` and enables nothing, because verbs start it. It also
stops and deletes the units that ran all the time until 2026-12-05:
`ios-rig-tunnel.service`, `ios-rig-doctor.timer` and `ios-rig-doctor.service`.
On the Mac, a full `bootstrap` also boots out and deletes the retired
WebDriverAgent jobs `me.viktorbarzin.wda-run` and `me.viktorbarzin.wda-resign`
and their scripts, so they cannot reinstall the Mac's WDA into an app slot.

Three steps need a human holding the phone, because Apple requires physical
confirmation:

1. **Pair.** `devicectl manage pair --device <udid>`, then tap Trust and enter
   the passcode. This is the CoreDevice pairing, and it is the one that works.
2. **Developer Mode**, in Settings, Privacy and Security. The device restarts,
   then asks for the passcode again.
3. **Trust the developer certificate**, in Settings, General, VPN and Device
   Management, under Developer App. Passcode, not Face ID. Until this is done
   WebDriverAgent installs but will not launch.

## What it cannot do yet

**Reach anything behind Authentik forward-auth.** `homelab ios shot --url` opens
a URL and taps; it cannot set a request header or run JavaScript, so it cannot
plant a bearer token the way the Playwright-based tooling does. A blind agent
sent to reproduce a logged-in bug on `tripit.viktorbarzin.me` on 2026-09-12 got
the landing page and correctly reported "reproduced the platform, not the bug".
Most of what we host is gated, so this is the limitation most likely to stop a
real task.

Two ways round it, neither built:

- type the credentials on the phone once through the real login flow, and let
  the session cookie persist, or
- drive Appium directly (it is already up on the Mac at `127.0.0.1:4723`) and
  use a script that plants the token before the page loads, rather than the
  `shot` verb.

**Read device logs.** `idevicesyslog` needs the lockdown pairing that Stolen
Device Protection blocks. There is no workaround while that holds.

## Symptoms

### WebDriverAgent will not launch

```
Unable to launch com.facebook.WebDriverAgentRunner.xctrunner.26NB4W97WL because
it has an invalid code signature, inadequate entitlements or its profile has
not been explicitly trusted by the user
```

doctor's `wda-wifi` then says "iOS refused to launch WDA". On the phone:
Settings, General, VPN & Device Management, Developer App, tap the
`Apple Development: vbarzin@gmail.com` entry, Trust. Passcode, not Face ID.
The phone needs internet access to verify it.

### WebDriverAgent fails with "Timed out while enabling automation mode"

The phone shows "Enter iPhone Passcode for XCTest, Enable UI Automation".
iOS asks for this when the phone has a passcode, and only a person at the
phone can type it, because WebDriverAgent is what would do the typing. Do not
remove the passcode to avoid this prompt: that breaks the Wi-Fi path (see the
warning in "Wi-Fi path"). The prompt does not come with every start. On
2026-12-06 it appeared in the morning, appeared again at 12:54 after the
phone had locked and been unlocked, and a start at 16:45 went through
without it. Take a screenshot with `homelab ios shot` before you ask
someone to type it. If nobody types it within a minute, the service logs
`initializationForUITestingDidFailWithError` and the next attempt fails with
`Runner DTX connection closed`. Once the passcode is in, `homelab ios wda-url`
starts WebDriverAgent normally.

### A session dies with `EHOSTUNREACH`

Usually the phone's Wi-Fi is asleep. An idle iPhone shows this as spiky
latency: 8.9ms to 79.7ms with 35ms stddev on a two-packet ping. Wake the
screen and retry. Guest-network client isolation would look the same, so if it
persists, check `uci show wireless | grep isolate` on the Flint, where `0`
means isolation is off.

### WebDriverAgent's certificate lapsed after a week unused

The free-team certificate lasts 7 days. The Wi-Fi service renews it with 3 days
left, but only in a session that opens the tunnel, so a rig nobody uses for a
week lets it lapse. Seen 2026-12-05, after the phone had been off since
2026-11-05.

The next session re-signs on the devvm by itself, with no 2FA code while the
anisette identity in `~/.local/state/ios-rig/isideload/` holds. doctor then
shows a fresh `wda-signature`. A lapsed certificate is replaced by a new
identity, though, and iOS refuses to launch WDA until someone trusts it on the
phone: see "WebDriverAgent will not launch" above. After the tap, the service
picks it up on its next retry. The retry delay grows to at most 30 minutes;
`curl -X POST 127.0.0.1:8102/reconnect` tries again at once.

### A screenshot after `--url` comes back blurred

That is the iOS app-switch animation, caught mid-transition. The client polls
WebDriverAgent's `/wda/activeAppInfo` until Safari is frontmost, then waits 2
seconds before capturing. If Safari never comes to the front within 30 seconds,
the verb fails with `Safari never came to the front`.

### `doctor` says `ssh` failed

The Mac is addressed as `mbp-london.viktorbarzin.lan`. Since 2026-10-13 the
name follows whatever address the Mac currently leases, as long as the MAC it
presents carries the name `mbp-london` on the wifi app's manager page
(`devices.viktorbarzin.me/admin`; `docs/architecture/london-site.md`, "Device
names"), with the fixed address 192.168.8.199 so the name is published even
when the Flint's lease file lacks the Mac's lease. A Mac that joins another SSID presents a new
private MAC, and the name stays on the old one (seen 2026-12-05): move the name
to the new MAC on the manager page. Until the name is fixed, point the rig
somewhere else without touching code:

```sh
IOS_RIG_MAC_HOST=192.168.8.42 homelab ios doctor
```

Every field has an `IOS_RIG_*` override: `MAC_HOST`, `MAC_USER`, `UDID`,
`TEAM_ID`, `DEVELOPER_DIR`, `APPIUM_PORT`, plus `SSH_PORT`,
`MAC_SUBNET`, `MAC_HW_ADDR` and `DISCOVERY_COOLDOWN` for the discovery
described next. A second phone needs no code change.

### The rig finds the Mac when the name stops answering

Since 2026-09-19 an override is a convenience rather than the only way
through. When the configured name does not answer on port 22, the rig sweeps
`MAC_SUBNET`, asks every host with SSH open for `networksetup -getmacaddress
en0`, and uses the one whose **hardware** address matches `MAC_HW_ADDR`. The
hardware address is the single identifier a private-address rotation cannot
change, which is what makes the match trustworthy: an open port 22 on the LAN
is not on its own a reason to start driving a machine.

Measured on the stranded Mac that prompted it: 14s for a cold sweep of a /24,
then 4s once the result is cached in `~/.ios-rig-mac-host`. The cache is only
ever a hint, re-checked on every read, and the configured name always wins
when it answers, so a healthy rig never pays for any of this.

Discovery runs only inside a verb that needs the Mac. A failed sweep is
remembered for five minutes in `~/.ios-rig-discovery-failed`, and a sweep
inside that window is skipped. Without it a Mac that is genuinely away turned
the old always-on tunnel unit into a scanner: measured on 2026-09-19, 137
restarts in the hour after the laptop left, each sweeping all 254 addresses,
about 35,000 connection attempts for a machine that was not going to answer. The cooldown suppresses only the sweep, and the
two direct probes still run every cycle, so a Mac returning to either the
configured name or the cached address is picked up at once (14s falls to 6s
with the sweep skipped). Only a Mac appearing at a third address waits out the
window. `IOS_RIG_DISCOVERY_COOLDOWN` changes it, and a success deletes the
marker.

`doctor` reports a `mac-address` warning whenever discovery fired, naming both
addresses, so the underlying drift stays visible instead of being quietly
papered over. That warning is the cue to put the reservation right rather than
to leave discovery carrying it.

This mirrors what `wdaURL` already does for the phone, whose WebDriverAgent
address moves with its DHCP lease. The two failures have the same shape, and
now the same answer.

**Check which SSID it is on first.** Since 2026-11-22 the flat has one
network: `5G-Tower` and `2.4G-Tower` both land on lan, `192.168.8.0/24`, and
`5G-Tower Admin` and the guest network are gone. Join `5G-Tower`. What a
device may reach in Sofia now depends on its role on devices.viktorbarzin.me
(`docs/architecture/london-site.md`, "Device roles"), not on the SSID; the
devvm reaches every London device either way.

### `doctor` says `phone-wifi` has no tunnel

The service cannot complete RemotePairing with the phone. Check, in order:

1. `getent hosts iphone-london.viktorbarzin.lan` gives `192.168.8.205` (192.168.9.205 until 2026-11-22), and
   `ssh root@10.3.2.6 'grep -i 6e:b1:68:39:7b:22 /tmp/dhcp.leases'` shows the
   phone holding that lease. If the MAC is missing, the phone changed its
   private Wi-Fi address or joined another SSID; set it back to Fixed on
   `5G-Tower`, or give the new MAC the name `iphone-london` and the address
   192.168.8.205 on `devices.viktorbarzin.me/admin` (clear them from the old
   MAC first).
2. `tail -50 ~/.local/state/ios-rig/service.log`. `PairVerify ... kNotFoundErr`
   on the phone side, or a reset right after the handshake, means the pairing
   record is wrong: check `host_identifier` in
   `~/.pymobiledevice3/remote_<UDID>.plist` (see the Wi-Fi section).
3. If the phone moved its pairing port off 49152, the service scans
   49152-65535. It scans only when the phone answered on 49152 with a
   refusal or with something that is not RemotePairing. Silence or "no route
   to host" means the phone is off the network, and a scan would not find it.
   A scan starts a 1-hour cooldown (`IOS_RIG_SCAN_COOLDOWN_SECONDS`, marker
   `~/.local/state/ios-rig/last-scan`), even when it is cut short.
   `curl -X POST 127.0.0.1:8102/reconnect` forces a fresh attempt while the
   service runs.

### `doctor` says `wda-wifi` is not running

Screenshots, Safari, launch and installs still work; only taps need WDA. The
detail names the cause. "signature has most likely expired" means WDA's 7-day
free-team profile lapsed. Check `wda-signature` in doctor: the devvm renews it
in the first session that finds 3 days or less left, and its detail names why
a renewal failed. `systemctl --user start ios-rig-wifi.service`, then
`curl -s -X POST http://127.0.0.1:8102/resign`, retries at once. The
service retries the launch with a growing delay, capped at 30 minutes, and
picks up the fresh signature without a restart.

## Security notes

The Wi-Fi service listens on the devvm's loopback only (`127.0.0.1:8102`), so
it is reachable by any account on the devvm and nothing off the box. The
pairing records it uses grant full developer access to the phone; they are
mode 600 in `~/.pymobiledevice3/` and in Vault at `secret/ios-rig`.

Appium listens on `127.0.0.1` only. It bound to `0.0.0.0` until 2026-09-12,
which exposed full device control to anyone on the shared guest network the
laptop sits on. The devvm reaches it through SSH forwarding rather than an
exposed port, so the rig adds no open listener to a machine on an untrusted
network.

> [!WARNING]
> WebDriverAgent listens on the phone's Wi-Fi address on port 8100 with no
> authentication, which the pairing constraint leaves no way around. While the
> rig is up, anyone on the London LAN can drive the phone. WDA lives only as
> long as the Wi-Fi service, which runs on demand, so that window is a test
> session plus 10 minutes. That is a
> reasonable trade for a dedicated test device holding nothing we care about,
> and worth re-examining before applying the same pattern to a phone that
> holds real data.
