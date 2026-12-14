---
status: draft
plan: true
---

# Replace the Sofia TP-Link AX6000 with the GL.iNet Flint 4

The Flint 4 takes the place of the AX6000 at 192.168.1.1 with the same settings. The AX6000 stays ready for a rollback.

<p class="swatches"><span style="--c:#b2f2bb">the new router</span> <span style="--c:#ffd8a8">outside service</span> <span style="--c:#e9ecef">home devices</span></p>

<details><summary>Summary</summary>
The Flint is ready: firmware 4.9.4, monitoring installed, settings rendered and tested on a copy.
On the day, Emil moves 9 cables and power-cycles the Flint. Internet stops for about 15 minutes.
If a check fails, the cables go back to the AX6000, which was not changed.
</details>

## Cables

The R730 and the garage switch go on LAN6 to LAN9, the only ports that pass the camera's VLAN 30 tags.

```excalidraw
[
  {"type": "rectangle", "id": "isp", "x": 0, "y": 0, "width": 220, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "ISP line", "fontSize": 18}},
  {"type": "rectangle", "id": "flint", "x": 330, "y": 130, "width": 300, "height": 330, "backgroundColor": "#b2f2bb", "label": {"text": "Flint 4\n192.168.1.1", "fontSize": 20}},
  {"type": "rectangle", "id": "wan", "x": 355, "y": 150, "width": 250, "height": 50, "backgroundColor": "#d3f9d8", "label": {"text": "WAN/LAN1", "fontSize": 16}},
  {"type": "rectangle", "id": "g1", "x": 355, "y": 380, "width": 250, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "LAN2-LAN5 (2.5G)", "fontSize": 16}},
  {"type": "rectangle", "id": "g2", "x": 355, "y": 240, "width": 250, "height": 60, "backgroundColor": "#d3f9d8", "label": {"text": "LAN6-LAN9 (pass VLAN 30)", "fontSize": 16}},
  {"type": "rectangle", "id": "r730", "x": 760, "y": 150, "width": 230, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "LAN6: R730 eno1", "fontSize": 16}},
  {"type": "rectangle", "id": "sw2", "x": 760, "y": 230, "width": 230, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "LAN7: garage switch P1", "fontSize": 16}},
  {"type": "rectangle", "id": "alarm", "x": 760, "y": 310, "width": 230, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "LAN8, LAN9: alarm", "fontSize": 16}},
  {"type": "rectangle", "id": "rest", "x": 0, "y": 380, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "LAN2 NAS, LAN3 hall PC,\nLAN4 Pi, LAN5 study PC", "fontSize": 15}},
  {"type": "arrow", "start": {"id": "isp"}, "end": {"id": "wan"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g2"}, "end": {"id": "r730"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g2"}, "end": {"id": "sw2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g2"}, "end": {"id": "alarm"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g1"}, "end": {"id": "rest"}, "strokeColor": "#495057"}
]
```

| AX6000 port | Device | Flint port |
|---|---|---|
| WAN | ISP line | WAN/LAN1 |
| 1 | R730 eno1 | LAN6 |
| 2 | garage switch P1 (VLAN 30 tagged) | LAN7 |
| 7, 8 | alarm (cable splitter) | LAN8, LAN9 |
| 3 | NAS | LAN2 |
| 4 | hall PC | LAN3 |
| 5 | Raspberry Pi | LAN4 |
| 6 | study PC | LAN5 |

## Settings the Flint takes over

Read from the live AX6000 on the day by `scripts/sofia-flint/cutover.py`.

| Setting | Value |
|---|---|
| LAN | 192.168.1.1/24 with the AX6000's LAN MAC, so ARP caches stay valid |
| WAN | DHCP with the cloned MAC and hostname the ISP knows; Quad9 DNS |
| DHCP | pool .100-.254, 120 minutes, DNS 192.168.1.2 then AdGuard; 52 reservations |
| Routes | 10.0.0.0/8, 192.168.0/24, 192.168.8/24, 192.168.10/24 via 192.168.1.2 |
| Port forwards | 28, disabled ones stay disabled |
| Wi-Fi | same SSIDs and passwords; 2.4 GHz channel 1, 20 MHz, no PMF; 5 GHz channel 44; 6 GHz off |
| Guest | 2.4 GHz only, isolated, 192.168.11.0/24 |
| UPnP, DDNS | on; No-IP viktorbarzin.ddns.net |
| Router SSH and admin page from WAN | off; WAN 22 and 443 go to OPNsense |

## Steps

| # | Who | Action | Check |
|---|---|---|---|
| 1 | Claude | Render the script, dry-run it on a copy, stage it on the Flint | 52 hosts, 28 forwards, 4 routes |
| 2 | Emil | Unplug the Flint power | |
| 3 | Emil | Move the 9 cables as in the table; leave the AX6000 off | |
| 4 | Emil | Power on the Flint, wait 3 minutes | Internet on a phone |
| 5 | Claude | Run the checks below | All pass |
| 6 | Claude | Add the Prometheus scrape of 192.168.1.1:9100, switch on remote syslog, update networking.md | Target up |

| Check after step 4 | Pass when |
|---|---|
| WAN | address 176.12.22.76 |
| OPNsense | gateway 192.168.1.1 up |
| R730 | bond active on eno1 |
| Camera | Frigate stream live |
| Home hosts | ha-sofia, NAS and Pi answer |
| Port forwards | one forwarded port answers from outside |
| Wi-Fi | a 2.4 GHz device and a guest device online |

Rollback: Emil moves the cables back and powers on the AX6000. Its settings do not change.

## Commands

```sh
python3 scripts/sofia-flint/cutover.py /path/in/scratchpad/cutover.sh
ssh root@192.168.1.139 'cat > /tmp/cutover.sh' < /path/in/scratchpad/cutover.sh
ssh root@192.168.1.139 'cp -a /etc/config /tmp/cfg && CONFDIR=/tmp/cfg sh /tmp/cutover.sh'
ssh root@192.168.1.139 'sysupgrade -b /root/pre-cutover.tar.gz && sh /tmp/cutover.sh && rm /tmp/cutover.sh'
```
