---
status: done
plan: true
---

# Encrypted Boxes that unlock only on their own Boot chain

A stolen Box or a pulled disk must not give away HA data or the Site's credentials. Each Box encrypts its disk and unlocks itself only while its Boot chain is unchanged.

<p class="swatches"><span style="--c:#a5d8ff">people on site</span> <span style="--c:#d0bfff">Fleet admins</span> <span style="--c:#b2f2bb">the Box</span> <span style="--c:#ffd8a8">our services</span> <span class="deny">refused</span></p>

<details><summary>Summary</summary>
The disk is LUKS2. The TPM releases its key only to the same firmware, boot loaders, kernel, initrd and command line.
A planned change arms a one-boot token, and the Box reseals after a night reboot.
An unplanned change stops the Box at Locked. A person types the Recovery key, and the Box reseals.
</details>

## The normal boot

The TPM compares the Boot chain with the values it was sealed to.

```excalidraw
[
  {"type": "rectangle", "id": "fw", "x": 0, "y": 0, "width": 180, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Firmware\nSecure Boot", "fontSize": 16}},
  {"type": "rectangle", "id": "ipxe", "x": 220, "y": 0, "width": 180, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "iPXE shim\n+ iPXE", "fontSize": 16}},
  {"type": "rectangle", "id": "boot", "x": 440, "y": 0, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "fleet-boot\n\"exit 1\"", "fontSize": 16}},
  {"type": "rectangle", "id": "grub", "x": 220, "y": 160, "width": 180, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Ubuntu shim\n+ GRUB", "fontSize": 16}},
  {"type": "rectangle", "id": "initrd", "x": 440, "y": 160, "width": 180, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "kernel + dracut\ninitrd", "fontSize": 16}},
  {"type": "rectangle", "id": "tpm", "x": 700, "y": 0, "width": 260, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "TPM: PCR 4, 7, 8, 9\nmatch the Seal?", "fontSize": 16}},
  {"type": "rectangle", "id": "root", "x": 700, "y": 160, "width": 260, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "LUKS2 root opens\nPCR 15 extended", "fontSize": 16}},
  {"type": "rectangle", "id": "ha", "x": 700, "y": 320, "width": 260, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Ubuntu, HAOS VM,\ntunnel, tailnet", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fw"}, "end": {"id": "ipxe"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "ipxe"}, "end": {"id": "boot"}, "strokeColor": "#495057", "label": {"text": "HTTPS", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "boot"}, "end": {"id": "grub"}, "strokeColor": "#495057", "label": {"text": "next entry", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "grub"}, "end": {"id": "initrd"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "initrd"}, "end": {"id": "tpm"}, "strokeColor": "#495057", "label": {"text": "unseal", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "tpm"}, "end": {"id": "root"}, "strokeColor": "#2f9e44", "label": {"text": "disk key", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "root"}, "end": {"id": "ha"}, "strokeColor": "#2f9e44"}
]
```

| PCR | Measures | Changes when |
|---|---|---|
| 4 | each EFI image: shims, iPXE, GRUB, kernel | kernel, shim or iPXE update; another boot loader |
| 7 | Secure Boot state and the signers of each image | Secure Boot off, keys or dbx change, live USB |
| 8 | GRUB commands and the kernel command line | command line edit, grub.cfg change |
| 9 | every file GRUB reads: grub.cfg, kernel, initrd | kernel or initrd update, initrd swap |
| 15 | the volume key, after unlock | blocks a second unseal from a fake volume |

## A planned change

The Box opens itself once, then seals to the new Boot chain.

```excalidraw
[
  {"type": "rectangle", "id": "apt", "x": 0, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "1. apt or a Release\nwrites /boot or ESP", "fontSize": 16}},
  {"type": "rectangle", "id": "arm", "x": 260, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "2. fleet-seal arm:\none-boot token", "fontSize": 16}},
  {"type": "rectangle", "id": "night", "x": 520, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. reboot\n03:00-05:00 site time", "fontSize": 16}},
  {"type": "rectangle", "id": "reseal", "x": 780, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "4. Reseal, then\nwipe the token", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "apt"}, "end": {"id": "arm"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "arm"}, "end": {"id": "night"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "night"}, "end": {"id": "reseal"}, "strokeColor": "#495057"},
  {"type": "text", "x": 260, "y": 110, "text": "The install arms the same token, so the first boot seals too.", "fontSize": 16, "strokeColor": "#495057"}
]
```

## An unplanned change

The Box stops, reports, and waits for its Recovery key.

```excalidraw
[
  {"type": "rectangle", "id": "box", "x": 0, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "1. TPM refuses:\nLocked", "fontSize": 16}},
  {"type": "rectangle", "id": "fb", "x": 300, "y": 0, "width": 220, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "2. fleet-boot\n/api/locked", "fontSize": 16}},
  {"type": "rectangle", "id": "fm", "x": 600, "y": 0, "width": 220, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "3. fleet manager\nStage Locked, Slack", "fontSize": 16}},
  {"type": "rectangle", "id": "admin", "x": 600, "y": 170, "width": 220, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "4. Fleet admin\nreveals Recovery key", "fontSize": 16}},
  {"type": "rectangle", "id": "person", "x": 300, "y": 170, "width": 220, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "5. person on site\ntypes it", "fontSize": 16}},
  {"type": "rectangle", "id": "again", "x": 0, "y": 170, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "6. Box boots,\nReseals, reports", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "box"}, "end": {"id": "fb"}, "strokeColor": "#495057", "label": {"text": "Service tag,\nchanged PCRs", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "fb"}, "end": {"id": "fm"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "fm"}, "end": {"id": "admin"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "person"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "person"}, "end": {"id": "again"}, "strokeColor": "#1971c2"}
]
```

## What each part does

| Part | Change |
|---|---|
| `homelab fleet add` | makes one Recovery key per Service tag in `secret/ha-fleet/_recovery/<slug>`; passes it to fleet-boot next to the Bundle |
| fleet-boot | gives the Recovery key once, after the Claim, to `POST /api/recovery-key` with the Box secret; never in user-data; takes `POST /api/locked` by Service tag only; takes Report event `unlocked` |
| install template, both copies | `early-commands` pick `lvm` with LUKS and a random temporary passphrase when the Box has TPM 2.0; `late-commands` install dracut, add the maintenance key, fetch the Recovery key, drop the temporary passphrase, and arm the one-boot token |
| fleet playbook, role `seal` | dracut with systemd-cryptsetup and a TPM token; a fixed grub.cfg that reads no grubenv, so a power cut leaves PCR 8 and 9 alone; no initrd shell; `secureboot-db` masked; apt hooks arm before dpkg writes; night reboot window; Locked Report from the initrd |
| `fleet-ops status` | adds `secure_boot`, `encrypted`, `sealed` |
| fleet manager | Stage Locked; warning when Secure Boot is off or the disk is not encrypted, on the Box page and in the Fleet table; reveal of the Recovery key |
| fleet glossary, ADR 0001 | Boot chain, Seal, Reseal, Locked, Recovery key, Recovery; why a one-boot token and not a signed kernel image |
| `stacks/ha-fleet-sim` | VM 310 gets a vTPM |

## Build order

| Step | Result |
|---|---|
| 1. CLI, Vault, fleet-boot, fleet manager | live: homelab v0.60.0, fleet-boot bf51730, fleet manager cee5d01, worker cee5d014 |
| 2. Lab Box: QEMU, swtpm, OVMF with Secure Boot | installed from the template against the live boot server; claimed, Recovery key fetched, temporary passphrase gone |
| 3. Normal boot | through iPXE, the Seal opens the disk alone; a hard reset still opens it |
| 4. Planned change | a kernel reinstall arms and marks a reboot due; a boot order change does too; the Box reseals and the next boot opens alone |
| 5. Unplanned change | a kernel line edit: prompt, one Locked report, Locked with "PCR 8, 9" in the fleet manager; the revealed key opens it, it reseals and reports `unlocked` |
| 6. Release | ha-fleet/fleet 695937a and a1729a3 (signed), fleet-boot template 629124f and 43d0623 |
| 7. ha1, the real Wyse | reinstalled remotely through iPXE with Secure Boot on: sealed, opened alone, resealed after a nightly update and opened alone again |
