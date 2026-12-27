# London robot vacuum "Yiko": camera and Ecovacs access

Yiko is the Ecovacs DEEBOT X8 PRO OMNI in the London flat (class `n0vyif`, on
the London LAN at 192.168.8.175). Home Assistant London controls it through the
core `ecovacs` integration. Its camera is shown on demand through a bridge in
the cluster (`stacks/ecovacs-video-proxy`).

## How the camera works

```mermaid
sequenceDiagram
    participant U as Person on the Yiko dashboard
    participant HA as HA London
    participant K as k8s API 10.0.20.100:6443
    participant B as ecovacs-video-proxy pod
    participant E as Ecovacs cloud + AWS Kinesis
    participant R as Yiko
    U->>HA: turn on input_boolean.yiko_camera
    HA->>K: PATCH deployments/scale replicas=1 (camera-switch token)
    K->>B: start pod
    B->>E: login (stored token), start live view, WebRTC signaling
    E-->>R: open camera
    R-->>B: H.264 over WebRTC (direct UDP, or Kinesis TURN)
    B-->>HA: RTSP 10.0.20.200:8554/live
    HA->>B: poll /snapshot.jpg every 5 s (only while the toggle is on) until 200 = video is live
    HA-->>U: conditional live card appears
    Note over HA,K: off, 10 min auto-off, or HA start -> replicas=0
    Note over K: camera-cap CronJob (every 15 min) forces 0 once a pod has run 15 min
```

- The bridge is the unmodified third-party image
  `ghcr.io/c4talyst/ecovacs-deebot-video-proxy`, pinned by digest to release
  1.1.1 (commit `1b08ccb`). Before adoption, every file in the image was compared
  with the audited source, and the bundled MediaMTX binary with the official
  v1.21.2 release. Both matched.
- `ACTIVE_ONLY_VIDEO=false`: the bridge streams for as long as the pod runs. The
  Deployment sits at 0 replicas, so the robot's camera and headlights are off
  unless someone has turned the camera on.
- HA London holds a ServiceAccount token (`camera-switch`) whose Role allows only
  `get`/`patch` on this one Deployment and its scale subresource.

## Pieces and where they live

| Piece | Where |
|---|---|
| Bridge Deployment, LB Service (10.0.20.200:8554 RTSP, :8080 HTTP), RBAC, camera-cap CronJob | `stacks/ecovacs-video-proxy/main.tf` |
| Bridge secrets (env vars, one key per variable) | Vault `secret/ecovacs-video-proxy` |
| Alerts `YikoCameraLeftOn`, `YikoCameraStartFailed` | `stacks/monitoring/modules/monitoring/alert_rules/yiko-camera.yaml` (group "Yiko camera") |
| HA side, YAML (needs an HA restart to change) | `/config/configuration.yaml`: `rest_command.yiko_camera_scale` (PATCH replicas), `command_line` `binary_sensor.yiko_camera_ready` (curl /snapshot.jpg, on when 200; its own `scan_interval` is 3600 s, and the automation below refreshes it every 5 s while the camera is on). Secrets in `/config/secrets.yaml`: `k8s_yiko_camera_bearer`, `yiko_rtsp_password`, `yiko_camera_ready_cmd` |
| HA side, UI-managed | `input_boolean.yiko_camera`; automation `automation.yiko_camera` (id `yiko_camera`: on → replicas 1; off, 10 min on (5 until 2026-11-14), or HA start → replicas 0); automation `automation.yiko_camera_ready_poll` (id `yiko_camera_ready_poll`: `homeassistant.update_entity` on the ready sensor every 5 s while `input_boolean.yiko_camera` is on, and once 30 s after it turns off; added 2026-11-04 so the Pi 3 no longer runs a failing curl and logs an error every 5 s while the bridge is at 0 replicas); generic camera `camera.yiko` "Yiko camera" (stream `rtsp://10.0.20.200:8554/live` over TCP, still image `/snapshot.jpg`, user `yiko`); Camera card + conditional live `picture-entity` in the first section of the `vacuum-yiko` dashboard |

## Common tasks

### Turn the camera off by hand

```sh
kubectl -n ecovacs-video-proxy scale deploy ecovacs-video-proxy --replicas=0
```

This is a transient step; the Terraform state ignores the replica count, so
nothing reverts it.

### Send Yiko to one room, for example to take a photo there

Run `homelab ha yiko photo <room>` (v0.40). It starts the HA London script
`script.yiko_photo` (fields `room`, `shots`), waits for it, and downloads the
photos this run wrote from `/media/yiko/<room>-<n>.jpg` through HA's
authenticated `/media/local/` URL. `homelab ha yiko clean <room>` and `dock`
send the raw commands below. `photo` and `clean` refuse 22:00-08:00 London
time without `--night`. The script is in `/config/scripts.yaml`
(ha-london-config `38734dd`). It does these steps:

1. Sets `select.yiko_work_mode` to `vacuum`, so the floor stays dry.
2. Starts a clean of the room with a raw `clean_V2` command (table below).
3. Turns on `input_boolean.yiko_camera`.
4. Waits up to 60 s for `sensor.yiko_area_cleaned` to change. A new job resets
   it to 0, so no change means the robot rejected the start.
5. Waits up to 4 min for that sensor to reach 1 m². The robot cleans only the
   target room, so this means it is inside the room.
6. Waits for `binary_sensor.yiko_camera_ready`, then for each photo: pause,
   `camera.snapshot`, resume, 8 s.
7. Stops the job, sends Yiko to the dock, restores the work mode and turns the
   camera off. It returns `{room, job_started, arrived, camera_ready, files}`.

Measured 2026-11-13: about 70 s from the start to inside the corridor, and
2 min 20 s for a whole run with 6 photos.

Raw commands (`vacuum.send_command`, command `clean_V2`). HA's own `spot_area`
does not work on firmware 1.134.0: the robot answers `20011 unknown type` to
the `spotArea` clean type.

| Action | `params` |
|---|---|
| Clean one room | `{"act":"start","content":{"type":"freeClean","value":"1,<room id>"}}` |
| Pause | `{"act":"pause","content":{"type":""}}` |
| Resume | `{"act":"resume"}` |
| Stop | `{"act":"stop","content":{"type":""}}`, then `vacuum.return_to_base` |

- Room ids are in the `rooms` attribute of `vacuum.yiko` (corridor 1, balcony 3,
  kitchen 4, bedroom1 6, kids_room 7). The dock is in the living room.
- In an HA template, render `params` as one dict
  (`{{ {'act': 'start', 'content': {...}} }}`). A template that renders the
  bare text `1,1` becomes a list, and the robot answers `20011 format error`.
- During a `freeClean` job HA can show `docked` or `idle`. The raw command
  `getWorkState` gives the real state (`robotState.state`, `paused`). HA shows
  raw replies only with `logger.set_level` `deebot_client: debug`, in
  `docker logs homeassistant`.
- `getPos` always answers `invalid: 1`, and the `mapPoint` go-to command answers
  `ok` but the robot does not move.
- Photos taken while the robot moves are blurred and show its laser lines.
  Photos taken while it is paused are sharp.
- A start sent while the robot docks and empties its bin did nothing. Wait about
  30 s after it docks.
- The camera failed with `20303` while the robot was idle on the dock. The
  stream started once the robot was out cleaning.

### Daily clean of the kitchen and living room

Viktor asked on 2026-11-21 for one clean a day of the kitchen and living
room, on weekdays or when everyone is out, and on 2026-12-26 for the bedroom
too, and the bedroom was taken out again the same day after Yiko got stuck
on bags in the bedroom1 hallway with nobody home; add it back once that
floor is clear. HA London automation
`automation.yiko_daily_kitchen_and_living_room_clean` (id `yiko_daily_clean`,
UI-managed, in `/config/automations.yaml`; the entity id keeps its old name)
does it.

| Part | Value |
|---|---|
| Triggers | 12:30 every day; `zone.home` below 1 for 10 min |
| Runs when | the 12:30 trigger on Monday to Friday, or nobody is home (any day) |
| Skips when | outside 08:00-21:00, it already ran today (its own `last_triggered`), `vacuum.yiko` is not `docked`, battery under 50%, `sensor.yiko_error` is not 0 or 322, or `script.yiko_photo` is on |
| Action | for each room in turn (a phone push and a stop when Yiko is stuck, see below), kitchen (4) then living room (8): `clean_V2` freeClean `"1,<room>"`; wait for `vacuum.yiko` `cleaning` (5 min), then `docked` with `sensor.yiko_station_state` `idle` or `drying_mop` held for 3 min (60 min); the next room starts only if Yiko is docked and the error is 0 or 322 |
| Work mode | whatever `select.yiko_work_mode` is set to (vacuum and mop on 2026-11-21). With error 322 set, a start first sets `vacuum`. If 322 appears after the start instead (in mop mode Yiko first goes to wash its mop, and the empty tank raises it), the room is stopped and started again in `vacuum`. Yiko returns to its previous work mode after each job, so mopping comes back once the tank is refilled |

Error 322 is "Clean Water Tank is empty or not installed", a station error.
Before 2026-12-26 the automation skipped on any error, so an empty tank
stopped every daily clean from 3 Dec to 26 Dec without anyone noticing.
The bedroom runs last because bags on its floor are the likeliest place for
Yiko to get stuck; a stuck job then stops only the last room.

The rooms run as separate jobs because one job with several rooms cleaned only the
first. On 2026-11-21 `"1,4,8"` was accepted, but Yiko cleaned 4 m2 of the
kitchen and docked to dry its mop. deebot-client `CleanAreaV2` builds
`freeClean` as `<passes>,<room id>,...`, and this firmware takes one room.
During a job Yiko docks to wash its mop (`washing_mop`). Each time it docks,
the station shows `idle` for a few seconds before `emptying_dustbin`, so the
wait needs the 3 min hold: a first version without it started nothing for the
second room. `drying_mop` (mop mode) or a lasting `idle` (vacuum mode) marks
the end of the job.

Room 8 is the living room; it has no name on the map. To change the rooms, edit
the `value` of each start in the HA automation editor. If Yiko reports an
error other than 322 for 2 min during a room (for example 103 "WheelAbnormal"
when a wheel catches on a bag, cable or rug edge), or a room takes over an
hour, it sends a push to `notify.mobile_app_viktor_barzins_iphone_17` naming
the room and the error, and the run stops; a person clears the floor and docks
it (`homelab ha yiko dock` often works). Its trace in the HA automation editor shows why a run was
skipped or where it stopped. Bank holidays count as weekdays. If HA restarts
during a run, the run stops and the remaining rooms are skipped that day.

### Change settings HA cannot reach: no-go zones, obstacle sensitivity

HA's Ecovacs integration cannot draw no-go zones, and the firmware refuses
area cleans (`customArea` and `spotArea` answer `20011 unknown type`), so a
room clean that skips a spot needs a no-go zone set in the Ecovacs Home app.
Done on 2026-12-26 from the shared Android emulator
(`stacks/android-emulator`):

1. `presence claim service:android-emulator`, wake it through the gate, `adb connect 10.0.20.200:5555`.
2. Install the arm64-v8a bundle from APKMirror (`com.eco.global.app`;
   APKPure ships only armeabi-v7a, which this Android 16 x86_64 image cannot
   run). Install `base.apk` with the `arm64_v8a`, `en` and `xxhdpi` splits.
3. The app crashes on `libreactnative.so`: it does not extract its native
   libraries and SoLoader looks only under `lib/x86_64`. With `adb root`,
   push the `lib/arm64-v8a/*.so` files of the arm64 split into the app's
   `/data/app/.../lib/arm64/`, `chown system:system`, `restorecon`.
4. Region United Kingdom, sign in with Vaultwarden `ecovacs.com`; Ecovacs
   emails a code to the account (Gmail `from:ecovacs`).
5. Map: Map, Virtual Boundary, Rectangular, "No Entry Area". Each green
   check saves that zone on the robot; HA's `image.yiko_map` then shows it
   as a `class="v"` path, which is the check that it saved.
6. Afterwards `pm clear com.eco.global.app` (signs out), `adb unroot`,
   release the claim.

Live since 2026-12-26: AIVI 3D 3.0 set to High Sensitivity (Robot Advanced
Settings; was Standard), and one no-entry zone, in map units of 5 cm: the
living-room strip along the balcony wall west of the dock with the fan and
cables, where Yiko stopped with error 103 on 2026-12-26 (x -24.1 to 0.7,
y -8.5 to 10.9, about 1.25 x 1 m, 0.6 m clear of the dock).

The bottom half of `bedroom1` on the map is a hallway (about 1.6 m wide,
with a bike parked in it); the bedroom proper is the wide part at the far
end. A zone over the hallway's right half (x 41.0 to 58.6, y -151.7 to
-114.6) sealed the only way in: the bedroom job cleaned 2 m2 and went home.
It was removed the same day. Bags lie on the hallway's left side around
x 24 to 40, y -150 to -140; Yiko stopped there on 2026-12-26 with error 103,
then 104 (anti-drop sensors, it was partly lifted). A zone there must leave
the right side free.

### Yiko stuck off the dock with nobody home

HA London automation `automation.yiko_alert_when_it_is_free_to_move_again`
(id `yiko_free_again_alert`, added 2026-12-26) pushes to
`notify.mobile_app_viktor_barzins_iphone_17` when `sensor.yiko_error` goes
from an error to `0` or `322` for 1 min while Yiko is not docked; a normal
clean does not fire it. Then drive it out by hand on clear floor, and send
it home only once the path is open: on 2026-12-26 a dock command sent it
straight onto the next bag.

While Yiko reports `102` ("off the floor", wheels lifted) or `104`
(anti-drop sensors), the robot answers `ok` to `move` but the wheels do not
turn; `clean_V2 stop`, `return_to_base` and the relocate button do not clear
it. Off the dock and in error it used about 5% battery an hour; a flat
battery does no harm, it charges once docked.

About 10 hours after the error started it switches itself off with charge
left (2026-12-26: error `102` from 13:28, off at 23:35 with 35%). Every Yiko
entity except `sensor.yiko_error` goes `unavailable`, the camera has no feed,
and the free-again alert can no longer fire. To tell this from a Wi-Fi drop,
probe from the London LAN: `homelab ha ssh --instance london -- "ping -c3 -W2
<ip>; ip neigh show <ip>"` with the last `sensor.yiko_ip_address`;
`INCOMPLETE` means the robot is off. A person has to press its power button.

### Drive Yiko by hand

`homelab ha yiko drive forward|backward <cm>`, `turn left|right [deg]`, `stop`
and `look` (v0.41). They send the raw command the Ecovacs app's joystick sends,
found by decompiling the app (com.eco.global.app 3.17, class
`common_video_manager...data.Move`): `move` with
`{"act": "forward"|"backward", "a": 0}` or `{"act": "spinLeft"|"spinRight",
"a": 90}`, re-sent every 3 s while the button is held, then `{"act": "stop"}`.

Measured 2026-11-14:

| Fact | Value |
|---|---|
| Forward speed | about 20 cm/s (2 s moved 40 cm, 4 s moved 80 cm on the map) |
| Turn speed | 40-57 deg/s across runs; the CLI uses 50, so a turn lands within about 25 deg |
| `a` | not an angle: a=10, 30 and 90 turned alike; a over 90 is ignored |
| `turnLeft`/`turnRight` (with `a`) | accepted, but each is a U-turn of about 180 deg |
| `turnAround` | accepted, but did not change the heading |
| A new spin 0.4 s after `stop` | ignored, so long moves run as chunks 1.5 s apart |
| Re-sending a spin while it turns | cut a 180 deg turn to about 100 deg |
| Obstacles | the robot stops by itself |

- Position: `image.yiko_map`'s SVG holds the robot (`<use href="#d">`) and the
  dock (`<use href="#c">`); 1 unit is 5 cm. Use robot minus dock, because the
  image is re-cropped. `getPos` always answers `invalid: 1`.
- Camera: one session lasts 10 min (HA's auto-off; 5 until 2026-11-14). For 3-5 min after a session
  ends, and while the robot is idle on the dock, Ecovacs answers `start_watch`
  with `20303`. A `stop` or a small turn did not wake it. `look` restarts the
  camera once if a snapshot fails.

### Guardrails: protect the robot and the Ecovacs account

Viktor asked on 2026-11-14 that driving must not break the robot or get the
account banned. Ecovacs publishes no rate limits, so the rule is to stay near
what one person with the app sends.

| Risk | Guard |
|---|---|
| Stranded with a flat battery | `drive`, `turn`, `clean`, `photo` refuse under 20% |
| Driving a stuck robot | they refuse while `sensor.yiko_error` is not 0, except station error 322 (clean water tank empty), which does not stop the wheels |
| Fighting the photo script | `drive`, `turn`, `clean` refuse while `script.yiko_photo` runs |
| Left off the dock | `script.yiko_auto_dock` (mode restart): armed before every manual move, it calls `vacuum.return_to_base` 15 min after the last one, unless `sensor.yiko_area_cleaned` changed in that time (a clean). No arm, no move |
| Command flood | 120 move commands an hour per user (app joystick: about 20 a minute) |
| Login churn | 10 camera starts an hour per user; each start is one bridge login. Sessions last 10 min, so fewer starts are needed |
| Unknown commands | the CLI sends only commands the app sends. Do not probe raw commands |

Account health on 2026-11-14, after a night of probing (about 300 raw
commands, many rejected, and 17 bridge logins in 48 h): HA's Ecovacs entry
`loaded`, no auth or rate errors in HA or the bridge, and no Ecovacs email to
the account in 3 days. To check again: the HA config entry state, `homelab
logs query '{namespace="ecovacs-video-proxy"} |~ "verification|429|limit"'`,
and Gmail `from:ecovacs`.

Spinning on the dock can lift the robot off its charging contacts; drive
forward 30 cm first. `homelab ha yiko dock` puts it back.

### HA London: Ecovacs integration says "Device verification required"

Ecovacs sometimes asks a known client to verify again by email (it happened to
HA on 2026-10-31). HA opens a reauth flow; complete it:

1. WebSocket `config_entries/flow/progress` lists the `ecovacs` reauth flow.
2. `POST /api/config/config_entries/flow/<flow_id>` with `{"password": ...}`
   (Vaultwarden item `ecovacs.com`). Ecovacs emails a 6-digit code to the
   account address.
3. `POST` the same URL with `{"verification_code": "<code>"}`. The answer is
   `reauth_successful`.

### Bridge logs "Device verification required"

The bridge has its own Ecovacs client ID (`ECOVACS_DEVICE_ID` in Vault). If
Ecovacs re-challenges it, verify it again with the bridge's own auth code
(`src/ecovacs_auth.py` from the pinned image): `authenticate()` raises the
error, `request_email_verification_code()` sends the email,
`verify_device_code(code)` then `authenticate()` completes it. Write the new
`ECOVACS_ACCESS_TOKEN` and `ECOVACS_USER_ID` back to Vault; ESO refreshes the
Secret within the hour (or force it with an annotation on the ExternalSecret).

### Updating the bridge image

The digest pin is deliberate. To move to a newer release:

1. Review the upstream diff since `1b08ccb` (look for new network destinations,
   credential handling, and changes to `web_ui.py` auth).
2. Pull the new image by digest and compare `/app` with the reviewed commit and
   `/usr/local/bin/mediamtx` with the official MediaMTX release.
3. Change `local.image` in `stacks/ecovacs-video-proxy/main.tf`.

### Revoking HA's access

Delete the `camera-switch-token` Secret in the `ecovacs-video-proxy` namespace
and re-apply the stack to mint a new one, then update `k8s_yiko_camera_token`
in HA London's `secrets.yaml`.

## Measured behaviour (2026-11-01)

| Step | Time |
|---|---|
| Image pull, first start on a node (400 MB) | 61 s |
| Container start to Ecovacs login | 2-9 s |
| Login to first frame, robot free | 3 s |
| Tap on the card to "Live", image cached and robot free | 19 s |

- **Robot cooldown.** For roughly 3-5 minutes after a video session ends, the
  robot refuses a new one: Ecovacs answers `start_watch` with
  `20303 send cmd to mqserver error`. The bridge retries with a growing delay
  (up to 30 s), so the card stays on "Starting…" until the robot accepts. Ending
  the session cleanly first (`POST /api/robot/sleep`) made no difference. The
  robot answers ordinary commands normally during this time.
- **Image cache.** Nodes delete images unused for 7 days, so the first start
  after a quiet week, or on a different node, pulls the image again (about a
  minute).
- The direct WebRTC path works across the tunnel. The bridge logs a harmless
  `STUN transaction failed (403 - Forbidden IP)` from the Kinesis TURN
  fallback, which it does not need.
- HA plays the stream over WebRTC (`ha-web-rtc-player`, 1280x720) in a browser
  outside the London LAN.

## Known limits

- Start-up takes the pod start, an Ecovacs login and the WebRTC handshake. The
  live card appears only once `/snapshot.jpg` answers 200.
- HA's `rest_command` calls the k8s API with `verify_ssl: false`, over the
  site-to-site WireGuard tunnel, because the API server certificate is signed by
  the cluster CA, which HA London does not trust.
- Known weak points of the unmodified bridge, accepted because it is reachable
  only from the LAN and tunnel, with credentials, for minutes at a time: it runs
  as root, its web UI session key derives from the RTSP credentials, it accepts
  credentials in query strings, and it logs the one-time verification code.
- A camera re-opened within a few minutes of closing waits out the robot
  cooldown described above.
