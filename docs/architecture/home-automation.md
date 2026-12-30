# Home automation

Home Assistant (`ha-sofia`) runs Home Assistant OS as Proxmox VM 103 on the R730,
next to the Kubernetes nodes, at `https://ha-sofia.viktorbarzin.me`. It covers
the family home in Sofia, its garage and a second family property, and the
family shares it. A second, smaller instance (`ha-london`, a Raspberry
Pi 3) runs the London flat and is documented in `london-site.md`.

There is no Zigbee or Z-Wave coordinator. Devices arrive through vendor clouds
(Tuya, Hydrawise, MELCloud and others), Bluetooth (PAX fans, AC Infinity), Matter
(the front door lock) and ESPHome, with MQTT for the alarm interface.

## Disk and backups

VM 103's 64 GB disk is `ssd:vm-103-disk-0`, a thick LV in the `ssd` volume
group on the single Samsung 850 EVO 1TB (no RAID), since 2026-11-11
(infra#120). It moved off `local-lvm` on the shared HDD because each History
query does about one random read per row: a cold one-day read of
`sensor.ats_load_power` (about 6,000 rows) took 110 s there and 0.45 s on the
SSD. The SSD is rated for 150 TBW; 43.3 TB was used at the move.

**Writes.** The note at the move gave 99-130 KB/s (3-4 TB a year), but the
host counted 20-23 GB a day on this LV from 2026-11-11 to 2026-12-12, about
8 TB a year and two thirds of the SSD's writes, which fired
`DiskSSDWearPace`. A 10-minute sample of the guest's data partition
(privileged `--pid=host` container, `/proc/<pid>/io`) on 2026-12-12 found
journald at 125 KB/s and HA Core at 79 KB/s; the nightly backups added
about 2 GB each. Viktor kept the history in SQLite on the SSD and 30 days
of it, and cut the writes instead (2026-12-12):

- **The Paradox add-on logs at INFO, not DEBUG** (`LOGGING_LEVEL_CONSOLE`
  20). At DEBUG it logged 28,000 lines an hour, 83% of the journal, which
  journald turned into about 10.8 GB a day.
- **The recorder saves every 300 s** (`commit_interval`; 30 until
  2026-12-12, then 120 until 2026-12-29). Almost all of HA's disk writes
  are the recorder rewriting the index pages of every entity that changed
  since the last save: about 1,000 pages per save. A longer interval means
  fewer rewrites. The 5-minute statistics run forces an extra save, so the
  database saves every 2.5 minutes in practice. A crash loses up to 5
  minutes of history.
- **The recorder skips noise that nothing reads**:
  `sensor.shelly_p2s_printer_p2s_printer_current` (20,000 rows a day; the
  printer's power stays), the two alarm-panel clock sensors, and the
  `hikvision_next_event` events (Вълчедръм camera 02 reports motion every
  2 s in daylight; automations still get the live events).
- **The Tuya thermostat sync automations** (`packages/tuya_extras.yaml`)
  set a helper only when its value differs from the thermostat. Before
  2026-12-29 they re-set every value every minute, which wrote 34,000
  `call_service` events a day.
- The recorder and package settings live in `ha-sofia-config`, which the
  Version Control add-on commits automatically.
- **Backups skip the local disk** (below).
- **The journal is in RAM and goes to Loki** as
  `{job="systemd-journal", host="ha-sofia"}`, through the same
  `journal_upload` add-on as ha-london (`ha-addons/journal_upload`, option
  `ram_journal: 256M`). The on-disk journal still wrote about 2.7 GB a day
  after the Paradox change. A crash or power cut while Loki is unreachable
  loses the lines not yet sent; `HostJournalSilent` warns after 30 minutes
  without lines. With it running, the same sample read 57 KB/s (about
  4.9 GB a day), of which HA Core 50 KB/s and journald nothing.

Result, same 5-10 minute sample 30 minutes after the change: 107 KB/s, about
9 GB a day (journald 32 KB/s, HA Core 67 KB/s), and the host's 15-minute
rate for the LV agreed at 104 KB/s. A backup still writes about 0.6 GB of
temporary files to the VM's disk while the archive itself goes to the
mounts.

History is not moved to the shared Postgres as ha-london's is: Viktor wants
HA Sofia to keep running when the cluster or Postgres is down for an update.

Nothing images the VM; the SSD can fail and recovery is a rebuild:

- **HA's own daily backup** (about 05:20 local) covers Home Assistant with its
  database, every add-on and `ssl`. It keeps 3 copies on each of two
  Supervisor network-storage mounts: `synology`, the Synology NFS share
  `/volume1/Backup/HomeAssistant`, and since 2026-12-12 `proxmox`,
  `/srv/nfs/ha-sofia-backup` on the Proxmox host's hard disks
  (`playbooks/pve-host.yml`, tag `ha-sofia-backup`). It no longer writes
  to the VM's own disk, which is on the SSD, and `/backup` is empty. The
  manual `pre-updates-*` archives that lived only there were copied to
  `proxmox` first; the Supervisor's retention does not prune manual
  backups, so they stay until someone deletes them. Recovery point is up
  to 24 h, which Viktor accepted. The host's backup disk and the
  `pve-backup/` copy on the Synology get one automatic backup a week
  from `nfs-mirror` (Viktor, 2026-12-30): the configuration is also in
  the `ViktorBarzin/ha-sofia-config` repo, and most of each archive is
  the history database.
- **The backups are encrypted.** The key is in Vault at
  `secret/emo/ha-sofia-backup-key`; before 2026-11-11 it lived only inside
  HA, so a dead disk would have made the Synology copies unreadable.
- **Proof, 2026-11-11:** the 2026-11-10 Synology backup decrypted with that
  key (python `securetar` 2026.10.0), 5,266 files extracted, and its
  `home-assistant_v2.db` passed `PRAGMA integrity_check` with 8.7 M state rows.
- **Alert:** `HomeAssistantSofiaBackupStale` pages Slack when the last
  successful automatic backup is older than 36 h.
- **Guest agent:** Home Assistant OS runs `qemu-ga` itself. VM 103's
  `agent: enabled=1` is set by hand (`qm set 103 --agent enabled=1`, VM 103's
  config is outside Terraform, `playbooks/pve-host.yml`), so the Proxmox host
  and the break-glass host's `vmexec 103` reach it without its network, and
  `qm shutdown 103` shuts HAOS down through the agent. A change to the flag
  applies only at a cold start (`qm shutdown 103 && qm start 103` or a host
  restart); check with `qm agent 103 ping`.
- **To rebuild:** recreate VM 103 from the PVE config copy that `daily-backup`
  keeps, install HAOS, and restore the newest Synology backup with the key.

## Where the cluster meets the house

| cluster side | role |
|---|---|
| `stacks/monitoring` | Prometheus scrapes `/api/prometheus`; `HomeAssistantDown` alerts on it |
| `stacks/tuya-bridge` | HTTP bridge to the Tuya cloud; HA sends switch commands through it, and its poller pushes planter sensors in |
| `stacks/frigate` | NVR for the cameras, with a go2rtc endpoint HA uses for live view |
| `stacks/wealthfolio` | pushes net worth into HA for the watch face (ADR-0034) |
| the `ha-mcp` add-on | lets the AI assistants read and act on HA |
| `stacks/reverse-proxy` | the Traefik route to HA, and the `ha-tokens` Secret behind `homelab ha token` |

## Add-ons built from our repos

Three local add-ons are built on the box from a repo rather than pulled from an
add-on store. On ha-london, `local_airplay_spotify` makes the Pi an AirPlay
receiver named "pi-london", so phones and Macs play to
the Z537 and the Livia strip follows the music; its source, README and
`deploy.sh` are `ha-addons/airplay_spotify/`, and the Pi builds its image
itself, because it only installs Alpine packages. Also on ha-london, `local_led_strip` drives the "Livia" LED strip from
GPIO10 with the patterns in `patterns.py` (the first ones came from the
strandtest.py script rpi-london used to run); its source and
`deploy.sh` are `ha-addons/led_strip/` in this repo (README there), and
GitHub Actions builds its arm64 image, because a build on the Pi 3 froze it. On
ha-sofia, `local_intercom_watch`, emo's watchdog for the B4 intercom at the
Vermont complex. Its source is `ha-addon/` in `ebarzin/vermont-device-configs`,
and that folder's `deploy.sh` copies it to `/addons/intercom_watch` over the
SSH add-on, fills its secret options from Vault and Vaultwarden, and has the
Supervisor build and start it. It is a Debian container because the Hikvision
SDK it reboots the intercom with is x86-64 glibc, which HA core (Alpine) cannot
load. It reaches the intercom through an SSH tunnel to rpi-sofia with a key
that may open only that tunnel. Details: `docs/runbooks/cameras-nvr-intercom.md`.
HA's backups cover both add-ons and their options.

## Two Paradox alarms, one PAI add-on each

ha-sofia runs two copies of the Paradox Alarm Interface (PAI) add-on. Each
copy talks to one panel and publishes its own MQTT topic, and HA discovers
the entities from it.

| site | add-on | link to the panel | MQTT topic | entities |
|---|---|---|---|---|
| Sofia, EVO HD+ | `e92a3241_paradox_alarm_interface_3.x` | serial, through the CH9121 box at 192.168.1.15:10000 and a socat pty | `paradox` | `*.evohd_*` |
| Valchedrym, EVO192 v7.11 | `e92a3241_paradox_alarm_interface_3.x_second` | IP150 (firmware 5.2) at 192.168.0.10:10000, over the WireGuard hub | `paradox_valchedram` | `*.valchedram_*` |

The Valchedrym add-on has no host port 10000 mapping, because the Sofia copy
holds that port. It logs at INFO and does not set the panel clock
(`SYNC_TIME` false). The IP150 accepts one software session at a time, so
BabyWare or the Insite Gold app cannot connect while PAI does; stop the
add-on first. Passwords: `secret/ha-sofia`, keys `valchedram_ip150_password`
and `valchedram_pc_password`. The dashboard is the Вълчедръм view of
`alarmena-s-ma`: one button to arm (away, with a confirmation) and one to disarm.

Both panels feed one automation, `automation.alarma_vieshcha_sirena_na_telefona`.
It sends a critical siren push to the family's phones when a partition goes to
`triggered`, or when a zone's `*_in_alarm` sensor turns on. PAI does not
discover the `*_in_alarm` sensors. They are retained MQTT discovery messages
under `homeassistant/binary_sensor/<id>/config`, which read each zone's
`<topic>/states/zones/<Label>/presently_in_alarm`. A new zone needs a new
message, or the push ignores it.

## Server fans on a PID loop

The R730's fans are driven by Home Assistant rather than by the server's own
firmware curve. A PID controller in HA reads a five-minute mean of the CPU
temperature and publishes a single fan command. A small daemon on the Proxmox
host applies that number over IPMI and does no maths of its own. If HA goes
quiet, the daemon holds the last command for a few minutes and then hands the
fans back to Dell's automatic control, so a restart of HA never leaves the
server unmanaged. The tuning, setpoint and manual override live on a faceplate
on the IT dashboard.

## Solar first, grid when the battery runs low

An automatic transfer switch decides whether the house runs from the solar
inverter's battery or from the grid. HA watches the battery: once it has stayed
well charged for a few minutes, it moves the house onto solar, and when the
charge falls below a lower threshold it moves it back to the grid. The gap
between the two thresholds keeps the switch from flapping. The commands travel
through the Tuya bridge running in the cluster, and a manual mode turns the
automatic switching off entirely. Separately, HA flips the apartment and garage
energy meters between day and night tariffs on the winter and summer schedules,
so the energy dashboard prices each kilowatt-hour at the right rate.

## Further reading

Operational detail: `docs/runbooks/fan-control.md` and
`docs/plans/2026-06-04-pve-fan-control-design.md` for the fans.
