# Runbook — PVE R730 fan control

**The control logic lives in Home Assistant; the PVE host runs only a thin
actuator.** A PID controller in HA turns the CPU temperature into a fan duty, and
HA publishes ONE number, `sensor.r730_fan_command_pct`. The host daemon reads that
number each loop and applies it over IPMI — it does **no** math. Design + history:
`infra/docs/plans/2026-06-04-pve-fan-control-design.md`.

> **History:** (1) 2026-06-04/05 presence-aware two-curve controller (COOL/QUIET
> by garage door). (2) 2026-06-07 single linear curve, presence removed.
> (3) 2026-06-08 **all control moved into HA**, host became a thin actuator,
> additive **bias** replaced the ease-down hysteresis. (4) 2026-06-15 daemon
> **anti-flap**: holds the last command through transient HA losses instead of
> dumping to Dell auto. (5) 2026-10-05 **5-minute mean** as the curve input,
> freshness guard, minute pulse, HA hysteresis removed; **Simple PID Controller**
> tuned from a step test and active the same day (setpoint 60 °C), the curve kept as
> the fallback. (6) 2026-10-07 **curve removed**: the PID is the only automatic mode,
> and Dell auto (through the daemon's hold-then-fallback path) takes over when the
> PID is off or has no output. Deleted: the curve sliders (`r730_fan_temp_min/max`,
> `r730_fan_duty_min/max`, `r730_fan_bias`, `r730_fan_hysteresis`),
> `input_boolean.r730_fan_use_pid`, `sensor.r730_expected_equilibrium_temp`,
> `input_select.r730_fan_mode` and the "R730 fan mode auto-revert" automation. Their
> last configuration is in `Claude shared/2. spravochnici/r730-fan-pid/backup-before-cleanup-2026-10-07.json`
> on the NAS.

## What it is

- **HA (brain), on ha-sofia — NOT in this repo:** the Simple PID Controller
  instance, the command template sensor, the Lock/Override helpers, the two
  faceplate scripts, and the dashboard cards. Auto-git-tracked on ha-sofia by the
  version-control add-on.
- `/usr/local/bin/fan-control` — bash **actuator** (source: `infra/scripts/fan-control.sh`).
- `fan-control.service` — systemd unit (`Type=simple`, restarts on failure).
- `/etc/fan-control.env` — config incl. the ha-sofia token (chmod 600, not in git).

## HA brain (dashboard-it → "Server" view → "R730 Fan PID" faceplate)

**Faceplate (since 2026-10-07)**, in the style of a DCS loop faceplate: PV / SP / OP
values on top (the raw reading as small text under PV), a PV bar (40–90 °C; amber =
5-min mean, white line with the white pointer on its level = SP, grey marks = SP min /
SP max, red line = the daemon's 83 °C ceiling), an OP bar (0–100 %; blue = the
controller's command, white line = % the daemon applied, which trails the command in
`MIN_STEP` steps; grey marks = Output min/max), mode buttons AUTO and MAN stacked with a half-width DELL below them, SP
±0.5 °C and OP ±1 % arrows, and a footer with the applied %, the measured rpm and
whether the daemon is on the HA command or Dell auto. MAN is the Lock (OP is the
Override %). DELL (asks for confirmation) turns the PID's Auto mode and the Lock off,
so the daemon holds the last % for up to 5 minutes and then hands the fans to Dell
auto; the badge reads "DELL след ≤5 мин" until the daemon reports Dell auto, then
"DELL". If the daemon falls back to Dell auto on its own while AUTO is selected (a data
gap), the badge reads "DELL AUTO · резерв". In AUTO the SP value can be typed in place,
in MAN the OP value;
a typed value is sent only on Enter and only inside the limits (SP min..SP max, OP from
Output min to 100 %), otherwise the field turns red and nothing is sent; Escape or
leaving the field restores the shown value. The ⚙ and ? buttons in the faceplate header
toggle `input_boolean.r730_fan_pid_show_settings` / `_show_help` (shared, like the AC
Infinity card's "Настройка параметри" / "Помощ"), which show two conditional cards next
to it: "PID tuning" with Kp, Ki, Kd, SP min / SP max (`input_number.r730_fan_pid_sp_min`
/ `_sp_max`, 45 / 75 °C at creation on 2026-10-07) and Output min/max, then "Разширени"
(sample time, windup protection, proportional on measurement, start mode, startup value)
and read-only "Диагностика" (the integration's P and I contributions and its error
sensor, which reports PV − SP, the opposite sign of simple-pid's SP − PV), and "R730 FAN
PID: помощ", a markdown card that explains the faceplate, the modes, typed input, the
tuning and advanced values (filled in live), the daemon's settings and the built-in
constants, ending with a live status line. Changing an SP limit moves the setpoint inside
it when it falls outside (automation "R730 fan PID — keep SP within SP min / SP max").

**Reload / restart.** Reloading the Simple PID Controller config entry (which HA also
does when one of its disabled entities is enabled) restarted the PID at Output min on
2026-10-07, because the last output was not restored, and the fans dropped from 31 % to
25 % until it was re-seeded by hand. The automation "R730 fan PID — re-seed after HA
start or integration reload" now handles this: when HA starts or the PID output sensor
comes back from unavailable/unknown, it waits for PV, the PID output and the daemon's
applied % (`sensor.r730_fan_control_target`), and in AUTO calls
`set_output(applied − Kp × (SP − PV))`. Verified with a second reload: the command was
`-1` for 10.6 s (the daemon held), then 30.1 % and, a second later, 31.0 %, with no IPMI
write.
Built from button-card cards inside a stack-in-card;
the generator and the last card JSON are in the private Forgejo repo
`ebarzin/dom-skriptove` (`r730-faceplate-generator/`).

**Bumpless MAN → AUTO (output tracking, since 2026-10-07).** simple-pid starts the
integral at the value handed to `simple_pid_controller.set_output` and adds the P term
on top, so initialising it with the manual % made the first AUTO output jump by
Kp × (SP − PV): measured −1.1 % at a 2.1 K error and +0.9 % at −1.9 K. Now, while in
MAN, the automation "R730 fan PID — track the manual OP while in MAN (bumpless)"
calls `set_output(manual − Kp × (SP − PV))` every 30 s and on any change of the
manual %, SP or Kp, so the PID's computed output equals the manual %. Verified: 4
minutes of MAN at 35 % built a 2.33 K error, and AUTO kept the command at 35.0 %, then
moved it by 0.07–0.15 % per sample.

Scripts behind the buttons: `script.r730_fan_pid_auto` (AUTO; from MAN it turns the
PID's Auto mode on, forces a compute with `homeassistant.update_entity` on the PID
output sensor (the integration otherwise reads the switch only once per sample), does
a last `set_output` as above, waits until the PID output is within 0.3 % of the manual %
and only then unlocks; from DELL it just turns Auto mode back on and the PID resumes
from its last output), `script.r730_fan_pid_man` (MAN: Lock on and PID Auto mode on, so
tracking also works after DELL), `script.r730_fan_pid_dell` (DELL) and
`script.r730_fan_pid_nudge` (fields `target` sp/op, `delta` or `value`; SP kept within
SP min..SP max, OP within Output min..100 % and only in MAN).

`sensor.r730_fan_command_pct` (template) computes, in order:

1. **Lock** on → the Override % directly (no freshness check).
2. **PID** — `switch.r730_fan_pid_auto_mode` on, `sensor.r730_fan_pid_pid_output`
   available, and a fresh CPU reading (see the freshness guard) → the PID output.
3. Otherwise `-1`. HA accepts it as a number, the daemon's regex rejects it, so the
   daemon holds the last applied % for `HA_GRACE_SECS` (300 s) and then hands the
   fans to **Dell auto**. Turning the PID's Auto mode off therefore means Dell auto
   after five minutes.

**Output format:** one decimal plus 0.01 on odd minutes. The pulse keeps
`last_updated` moving, so the daemon's `STALE_SECS` check never trips on a value that
is legitimately constant (smoothed output, or Lock, which previously fell to Dell auto
after ~35 min). The daemon truncates decimals, so the pulse never causes an IPMI write.
The daemon's `MIN_STEP` is the only deadband: 3 % since 2026-10-12 18:04, set
explicitly in `/etc/fan-control.env` (3 is also the script default). From 2026-10-07 to
2026-10-12 it was 2 %: with the first tuning, a replay of the two measured days put the
5-min mean within ±1 K of the setpoint 61 % / 51 % of the time at 2 %, against
50 % / 40 % at 3 %, for 3–4 writes per hour instead of 1.5. With the doubled gains of the
2026-10-11 retune that difference went away (see "24-hour check" below), so the step
went back to 3 %. A 1 % step added little more and made the duty flip between
neighbouring values (77–93 quick reversals a day), because the daemon truncates and has
no other deadband.

**Freshness guard:** when not locked, if `sensor.r730_cpu_temperature` has no value or
its `last_reported` is older than 150 s, the command is `-1` (step 3 above). This
matters because the REST value template renders the text `unavailable` when the CPU
series is missing from Prometheus; HA rejects that for a numeric sensor and keeps the
previous value, so without the guard the controller would keep running on a frozen
temperature. The only such gap in the 30 days to 2026-10-06 came from a node reboot
that moved the single `snmp-exporter` pod: 8 minutes without iDRAC data, then 38 s
of Dell auto before the readings returned.

**PID controller:** Simple PID Controller (HACS `bvweerd/simple_pid_controller`,
v1.6.2 since 2026-10-08; the v1.6.1 files are archived on the NAS in
`Claude shared/2. spravochnici/r730-fan-pid/`), instance "R730 Fan PID". v1.6.2 uses probatio schemas on
HA 2026.10 and later, so it has to be in place before that core update, and it refreshes
the controller as soon as one of its inputs changes (Kp, Ki, SP, limits, auto mode,
start mode): a single SP step reached the output at once, a second one 5 s later after
6 s, because the coordinator debounces requests for 10 s. v1.6.1 matched those inputs by
a wrong entity_id and picked changes up only at the next 30 s sample. The HA restart that
loaded it (2026-10-08, about 80 s) went through cleanly: the daemon held 27 %, the PID
came back at its last value and the re-seed automation set it to the applied 27.0 %.
Process value: `sensor.r730_cpu_temperature_5min`
(Statistics helper, `mean`, 5 min, no `keep_last_sample`). Setpoint 60 °C, output
25–90 %, sample time 30 s, Kd 0, windup protection on, start mode "Last known value".
Cooling needs **negative** Kp and Ki. Tuning entities:
`number.r730_fan_pid_{setpoint,kp,ki,kd,output_min,output_max,sample_time,startup_value}`;
setpoint on the faceplate, Kp/Ki/Kd and the output limits on "PID tuning", sample time
and startup value on the "R730 Fan PID" device page. To set the controller's output
without a jump, call `simple_pid_controller.set_output` on `sensor.r730_fan_pid_pid_output`
with a `value` inside the output limits (what the AUTO script does).

**Tuning basis (2026-10-05):** a step test (Lock at 30 → 38 → 30 → 38 → 30 %, 15 min
each, garage closed) showed the CPU temperature falling about 0.40 K per % duty, a time
constant of about 160 s, a dead time of about 90 s, and a rise of about 0.15–0.20 K per %
of CPU load. Chosen then: Kp −0.5 %/K, Ki −0.001 %/(K·s) (Ti ≈ 500 s); retuned on
2026-10-11, see below. A closed-loop model
calibrated to the old curve controller (24.7 writes/h, σ 2.3 K) predicted about 2 IPMI
writes per hour, an average duty of ~30 %, and the CPU held at 60 °C with a 99th
percentile around 66 °C.

**Measured** (daemon journal + HA history):

| | Curve, 2026-10-02..05 (68 h) | PID, 10-05 14:00 → 10-06 13:00 | PID, 10-06 10:49 → 10-07 10:49 |
|---|---|---|---|
| IPMI writes per hour | 24.7 | 1.6 | 1.5 |
| Reversals within 5 min | 64 % | 0 | 1 |
| Average duty | ~37 % | 28 % | 28 % |
| Average fan speed | 7450 rpm | 6030 rpm | 6190 rpm |
| CPU average | 57.1 °C | 59.7 °C | 59.8 °C |
| CPU 5-min mean, p99 / max | – | 65.9 / 68.4 °C | 66.5 / 69.0 °C |
| CPU raw max | 69 °C | 74 °C | 74 °C |

The duty autocorrelation stayed positive at 10–60 min lags on both days, so there is no
slow oscillation. The raw peaks are single 30–60 s readings during load bursts (around
03:00–04:00, 06:00 and 13:00, load up to 63–74 %). A counterfactual replay of the
measured days (actual temperature plus the modelled fan-path response to the change in
duty) reproduces the measurements and shows that higher Kp/Ki lower the 5-min peak by
1–2 K at 2.6–7 writes per hour without moving the raw peak; a lower setpoint does move it
(58 °C: raw ≈ 73 °C, 5-min ≈ 67 °C, duty about 5 % higher). The iDRAC upper non-critical
threshold for CPU1 is 88 °C; the daemon's own ceiling is 83 °C.

**Retune (2026-10-11): Kp −1.0 %/K, Ki −0.002 %/(K·s), Ti still ≈ 500 s.** The CPU load
grew day by day after the first tuning (daily mean 29.7 → 34.7 → 46.3 → 51.7 % on
10-08..10-11), and the share of time the 5-min mean spent outside 60 ± 2 °C grew with it
(15 → 24 → 36 → 43 %), while the daily average stayed at 60.0–60.2 °C. On 10-11 the
host went from about 16 to 27–32 busy cores when benchmark pods (`embed-bench-cpu`,
`embed-bench-cpu8`) ran from about 10:30 to 15:10 local; the 5-min mean peaked at
70.3 °C (raw 72 °C) at 10:44 and the duty took about 75 minutes to climb from 33 to
57 %; when the pods stopped it dipped to 53.7 °C at 15:34 while the duty came back from
65 to 51 %. A replay of that day (the PV replica matched the Statistics sensor exactly
and the simple-pid replica matched the PID output within 0.14 % on average) estimated,
for Kp −1.0 / Ki −0.002: about 20 % less time outside the band (182 instead of 228 min
above 62 °C, 161 instead of 193 min below 58 °C), a peak 0.6 K lower, and about twice
the IPMI writes (10.6 instead of 5.4 per hour). Emil chose to try it. The change was
made in AUTO without a bump: set Kp and Ki, then `set_output(out_before − Kp_new ×
(SP − PV))` within the same PID sample, so the next computed output equalled the
previous one (52.11 % before and after, P 1.9 at a −1.9 K error).

**24-hour check (2026-10-12).** The 24 hours before and after the change, with a
similar CPU load (mean 53.1 / 52.4 %, σ 17.3 / 16.9):

| | Before (Kp −0.5, Ki −0.001) | After (Kp −1.0, Ki −0.002) |
|---|---|---|
| Time outside 60 ± 2 °C | 41.8 % | 27.2 % |
| σ of the 5-min mean | 2.84 K | 1.84 K |
| 5-min mean, max / min | 70.3 / 52.2 °C | 66.3 / 55.1 °C |
| IPMI writes per hour | 5.4 | 10.6 (predicted 10.6) |
| Reversals within 5 min | 8 | 53 |

The load had the same mean but a different shape (the benchmark pods fell in the day
before), so most of that difference comes from the load. Replaying both tunings on the
same day puts the tuning's share at about 4 percentage points (31.1 → 26.9 % on the day
after, 42.2 → 35.6 % on the day before), pairing hours of similar load gives −3.9 points,
and the 5-min peak stays within 0.7 K. The replay matched the measured day after within
0.4 points on the band, with 9.7 writes per hour against the measured 10.6; it counts
fewer quick reversals than the journal (35 against 53). There is no oscillation: neither
the 5-min mean nor the PID output shows a spectral peak or a periodic autocorrelation
between 5 and 20 minutes, and the 5-min mean carried about 0.9 K rms in that band on
both days. Emil kept the new gains, and `MIN_STEP` went back from 2 to 3 % on
2026-10-12 at 18:04. The replay puts that at 27.5 % outside the band on the day after,
the same time within ±1 K (46 %), and 4.9 writes per hour; applying a 3 % step to that
day's recorded command gives 119 writes and 13 quick reversals instead of 252 and 42.
The previous values (Kp −0.5, Ki −0.001, `MIN_STEP` 2) are the way back.

**24-hour check of `MIN_STEP` 3 (2026-10-13).** The 24 hours after the restart at 18:04
against the 24 hours before it, both with Kp −1.0 and Ki −0.002. The day after had a
lighter, calmer load (mean 39.4 against 50.6 %, σ 11.5 against 16.8), so the replay
column compares the two steps on the same day:

| | `MIN_STEP` 2, day before | `MIN_STEP` 3, day after | Replay of the day after, 2 % / 3 % |
|---|---|---|---|
| Time outside 60 ± 2 °C | 25.9 % | 17.2 % | 18.2 / 18.8 % |
| Time within ±1 K | 47.9 % | 50.7 % | 51.0 / 51.6 % |
| σ of the 5-min mean | 1.79 K | 1.63 K | 1.60 / 1.63 K |
| 5-min mean, max / min | 66.3 / 55.1 °C | 66.1 / 55.2 °C | 66.0 / 55.1 and 66.0 / 55.0 °C |
| IPMI writes per hour | 10.5 | 6.2 | 10.0 / 5.3 |
| Reversals within 5 min | 52 | 16 | 39 / 17 |

On the same day the step moves the band figure by 0.6 points, less than the replay's own
error (18.8 % against the measured 17.2 %). Applying the daemon's rule to that day's
recorded command gives 246 writes and 35 quick reversals at 2 %, and 147 and 14 at 3 %;
the journal has 147 regular writes (146 of 3 %, one of 4 %) and 16 quick reversals. The
4.9 writes per hour predicted on 2026-10-12 was for the busier day before, where the same
rule at 3 % gives 4.8. In the calmest 4 hours of 2026-10-13 (10:04–14:04) the 5-min mean
varied more than in the calmest 4 hours of the day before at a similar load (σ 1.37
against 0.76 K). Those hours had more short CPU temperature peaks (15 against 2 minutes
at 64 °C or more), and the replay at 2 % gives about the same σ there (1.33 K). A 4 % step
would bring the writes to 3.9 per hour and the time within ±1 K down to 45 %. After the
restart there were no misses, no Dell auto and no unavailable sensor values; the only
Dell auto was the 4 s restart itself. The check supports keeping 3 %.

**Manual override (MAN on the faceplate):** `input_boolean.r730_fan_lock` +
`input_number.r730_fan_manual_pct` (Override %). While unlocked, the automation
"R730 fan override — track live speed while unlocked" keeps Override % equal to the
live applied % (`sensor.r730_fan_control_target`); "R730 fan lock — freeze current
speed" snapshots it once more when Lock turns on, and the command template then
outputs it, so entering MAN does not move the fans. While the daemon is on Dell auto it
reports 0 % applied, so the tracking ignores 0 and the snapshot then takes the PID's
last output (within Output min..100) instead. Leave MAN with the faceplate's AUTO
button; thanks to the tracking, turning the Lock off another way now jumps at most by
the change of the P term since the last 30-second tracking update.

**Readout sensors:** `sensor.r730_fan_command_display` ("X % (Y rpm)", rpm estimated as
160 × % + 1520; no longer on a dashboard), `sensor.r730_cpu_load`,
`sensor.r730_fan_speed_avg` (mean of 6 fans),
`sensor.r730_fan_power_avg` (cube-law estimate). The Prometheus-backed REST
sensors live in `rest_resources/idrac_redfish_exporter.yaml` on ha-sofia and have
value-template fallbacks so they don't blink `unavailable` on a transient empty. The
daemon's own state comes from the Pushgateway through `rest_resources/fan_control.yaml`:
`sensor.r730_fan_control_target` (applied %) and `sensor.r730_fan_control_mode`, where
the daemon pushes 2 while it applies or holds the HA command (labelled "Cool", a name
kept from the June design) and 0 for Dell auto.

**History.** Since 2026-10-17 HA's recorder leaves out `sensor.r730_fan_pid_pid_output`
and `sensor.r730_fan_command_display` to reduce writes to the ha-sofia database; their
live states work as before. While the PID is in charge, `sensor.r730_fan_command_pct`
carries the same output to one decimal, so its history covers the PID output as well.

**Chart "R730 — CPU & Fans"** (same view, apexcharts-card inside a config-template-card
with 1 h / 12 h / 1 week buttons): since 2026-10-07 the four header numbers are the
live entity states (`show.in_header: raw`), the lines draw the recorded states as steps
for 1 h and 12 h (`group_by.func: raw`), and the week view averages 5-minute intervals,
because a week holds about 45 000 records across the four lines (the history fetch
alone took 18 s) and that is more points than the chart has pixels. Legend values are
hidden so no averaged number appears next to the live ones. The chart's "Fan Speed" is
the measured mean of the six fans; the fans run at the last value the daemon wrote,
which can differ from the command (OP) by up to `MIN_STEP`; the faceplate shows both.

## Actuator (host) — what the daemon does

Loop every ~15 s, using only the existing IPMI + HA-REST methods:
1. read `command%` from HA (`/api/states/$COMMAND_ENTITY`), validate (numeric + not stale > `STALE_SECS`);
2. apply it via `ipmitool raw 0x30 0x30 0x02 0xff 0x<NN>` (writes only if the change clears `MIN_STEP`);
3. read CPU temp + fan rpm for safety + telemetry (Pushgateway).

**iDRAC load.** The temperature and fan reads go through a cached copy of the
iDRAC's sensor table, `SDR_CACHE` (default `/var/cache/fan-control/sdr.cache`).
A plain `ipmitool sdr type …` downloads all 187 sensor records before reading
any of them, which on 2026-10-17 measured 549 IPMI requests and ~1.4 s per read,
about 217,000 requests an hour from this daemon alone. Through the cache the two
reads take 17 requests and 0.06 s per loop. The iDRAC's one processor also
answers the SNMP and Redfish exporters: with nonstop live reads added, the SNMP
scrape p50 went from 4.4 s to 6.7 s and its slowest from 8.8 s to 27.4 s, past
the 15 s scrape timeout. The daemon writes the cache at start and rewrites it
once whenever a cached read finds no matching sensor (the table only changes
with hardware or iDRAC firmware). If the dump fails it reads live, as before.
`SDR_CACHE=` (empty) in `/etc/fan-control.env` turns the cache off.

Regular iDRAC clients, as counted on 2026-10-15 (HA and Uptime Kuma do not reach it;
HA reads through Prometheus):

| Client | Path | Interval | Per run |
|---|---|---|---|
| snmp-exporter (`snmp-idrac`) | SNMP v2c, network | 30 s | ~20 packets, 201 series, p50 ~3.6 s |
| idrac-redfish-exporter (`redfish-idrac`) | Redfish HTTPS, network | 10 min | p50 ~23 s |
| Synology "Check server power state" | Redfish HTTPS, network | 10 min | 1 GET |
| this daemon | in-band IPMI (`/dev/ipmi0`) | ~15 s | 17 requests (1,097 before the cache) |

**Anti-flap:** on a missing/stale command it **holds the last applied %** for up
to `HA_GRACE_SECS` (300 s) instead of falling back; only sustained loss hands the
fans to Dell auto. `HA_GRACE_SECS` stays at the 300 s default by Emil's choice
(2026-10-12): 600 s would have ridden out the three Prometheus-restart gaps on
2026-10-10 and 2026-10-12, when the CPU reading was missing for 6–7 minutes and the
fans spent 21–74 s on Dell auto, but he prefers Dell auto after five minutes without a
valid command.

## Safety (on the host, independent of HA)
`CPU ≥ CEILING (83 °C)`, repeated IPMI failures, sustained HA loss, or daemon
stop/crash → hand the fans back to **Dell auto** (`raw 0x30 0x30 0x01 0x01`;
EXIT trap + systemd `ExecStopPost`). The 83 °C ceiling uses the daemon's own
IPMI temp read, so it protects even if HA is wrong/unreachable.

## Quick status
```bash
ssh root@192.168.1.127 systemctl status fan-control
ssh root@192.168.1.127 'journalctl -u fan-control -n 30 --no-pager'
```
Log line: `temp=64C cmd=49% rpm=9380 (was -1%)` (`cmd` = the % read from HA and
applied). `HA command miss — holding 49%` = a transient HA blip being ridden out;
`HA command lost (...) — Dell auto` = sustained loss.

The host journal is on disk again since 2026-12-26 (`Storage=persistent`, capped at
256M), and `journalctl -b -1` reads the previous boot. Loki keeps the same lines for 26 weeks:
```bash
homelab logs query '{job="pve-journal", identifier="fan-control"}' --since 7d --limit 2000
```

## Tune
The PID (setpoint, Kp, Ki, Kd, output min/max) is tuned **live from the HA
dashboard** — no host access needed. `/etc/fan-control.env` only holds the
actuator plumbing + safety knobs (`COMMAND_ENTITY`, `STALE_SECS`, `HA_GRACE_SECS`,
`MIN_STEP`, `CEILING`); edit it then `systemctl restart fan-control`. The unit
reads it as a systemd `EnvironmentFile`, which keeps everything after `=` as the
value, so put comments on their own line: `MIN_STEP=2  # note` reached the script
as `2  # note` on 2026-10-07 and broke its arithmetic test until the line was fixed.
A restart hands the fans to Dell auto for a few seconds (`ExecStopPost`) before the
new process writes the HA command again.

## Deploy / update (daemon source)
`playbooks/pve-host.yml` installs `scripts/fan-control.sh` as
`/usr/local/bin/fan-control` and `scripts/fan-control.service` as the unit, and
restarts the daemon when either changes (since 2026-09-24; it was copied by hand
before that). Dry-run first:
```bash
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml
```
`/etc/fan-control.env` holds the ha-sofia token, stays out of git, and the
playbook leaves it alone. The script hands the token to curl through a file
descriptor (`-H @<(printf ...)`) rather than the command line, because snoopy
records every command line on this host and ships it to Loki.

## Symptoms & checks
| Symptom | Check |
|---------|-------|
| Fans surge then crash to ~7100 then surge | flapping to Dell auto — `journalctl -u fan-control \| grep -E 'holding\|Dell auto'`; pre-2026-06-15 this was the stale-command bug (now fixed). |
| Fans stuck loud | `journalctl` — `CEILING` breach or `HA command lost`? Check CPU temp + HA reachability, and whether the faceplate is on DELL (PID Auto mode off). |
| A readout blinks `unavailable` | the REST value-template fallback should hold it; a 1×/8h blip at ~02:00 (backup window) is a benign fetch hiccup. |
| PID setting changes ignored | does `sensor.r730_fan_pid_pid_output` move, and does `sensor.r730_fan_command_pct` follow it? token valid? |
| Command shows `-1` | the PID's Auto mode is off, its output is unavailable (e.g. right after an HA restart), or the freshness guard fired because `sensor.r730_cpu_temperature` has no fresh reading (Prometheus / SNMP iDRAC scrape). The daemon holds 300 s, then Dell auto; it resumes on its own when the command returns. |
| Temp or rpm reads empty after a hardware or iDRAC firmware change | the daemon re-dumps the sensor table on its own (`SDR cache refreshed` in the journal). To force it, `rm /var/cache/fan-control/sdr.cache` and restart. |
| Box left in manual after crash | `ipmitool raw 0x30 0x30 0x01 0x01` to force Dell auto. |
| Faceplate field does not take a click or loses typed text | the input needs `pointer-events:auto` (button-card disables pointer events on its content), and it must live in its own card: a button-card re-creates nested cards when it re-renders, which drops focus. Both are handled in the generator on the NAS. |

## Verify wiring
```bash
ssh -i ~/.ssh/pve_root root@192.168.1.127 'set -a; . /etc/fan-control.env; set +a; DRY_RUN=1 RUN_ONCE=1 /usr/local/bin/fan-control'
```
The log `cmd=%` should equal `sensor.r730_fan_command_pct`. Switch the faceplate to
MAN and type a different OP so the HA sensor changes, re-run, and the applied `cmd=%`
should follow; return with AUTO.

`DRY_RUN=1` keeps this one-shot run off the fans while the service is running; it
still reads HA, the temperature and the fans, and logs `DRY set fan …%`. Without
it, the run writes the command and its exit handler then hands the fans to Dell
auto. The service still counts manual mode as on, so it re-sends only the duty and
not manual mode, and the fans can stay on Dell auto until the service restarts or
passes through its own Dell auto fallback. Every applied write is in the service's
journal anyway (`cmd=` lines).
