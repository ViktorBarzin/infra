---
name: lithophane
description: Make a 3D-printed lithophane from a photo (Immich share link or image file) on the Sofia P2S. Builds the model with emo's proven settings, slices it, opens it in Bambu Studio on Viktor's Mac and starts the print when he says go.
---

# Lithophane from a photo

emo's recipe, proven on 2026-12-11 (his family photo) and 2026-12-14 (Viktor's selfie). `lithophane.py` is his generator, kept here verbatim; `build.py` wraps it. Every lithophane uses the same settings, so a photo is the only input.

| | |
|---|---|
| Model | photo 160 mm on the long side, 0.2 mm per pixel, 0.8 mm (white) to 3.2 mm (black), 5 mm frame 6 mm thick, image mirrored so it reads from the smooth side |
| Orientation | standing on its long edge, 6 mm on the bed. A flat print is too thin and the plate texture prints onto the picture. |
| Slice | process "Lithophane 0.12mm @BBL P2S" (inherits 0.12mm High Quality @BBL P2S), 100% infill zig-zag, outer brim 5 mm, Bambu PLA Basic white, Textured PEI Plate (`profiles/`) |
| Result | 130 x 170 mm, 1081 layers, about 7 h 40 min, 73 g |

Access: kubectl on the `bambuddy` namespace for slicing, and Vault `secret/bambuddy-agent` (or `BAMBUDDY_API_KEY`) for the printer status. `<skill>` below is this skill's folder. Work in a fresh scratchpad folder, called `$S`.

## 1. Get the photo

- Immich share link `https://immich.viktorbarzin.me/share/<key>`: list the assets with `curl -s "https://immich.viktorbarzin.me/api/shared-links/me?key=<key>"`, then download one with `curl -sf -o $S/in/photo.jpg "https://immich.viktorbarzin.me/api/assets/<asset id>/original?key=<key>"`.
- A file attached in chat: copy it to `$S/in/`.

Several photos in one link: ask which one.

## 2. Build and show the preview

```sh
cd /var/tmp && uv run -q --script <skill>/build.py $S/in/photo.jpg $S/out
```

Done when it prints `watertight=True` with 6.0 among the standing sizes (the thickness on the bed), and writes `$S/out/lithophane.3mf` and `$S/out/preview.jpg`. Show Viktor `preview.jpg`, as an image in the reply. It is the backlit view from the smooth side, so text in the photo must read the right way round.

## 3. Slice

```sh
<skill>/slice.sh $S/out/lithophane.3mf $S/out/lithophane.gcode.3mf
```

The script port-forwards to the `bambu-studio-api` sidecar in the `bambuddy` pod and closes the forward on exit. Done when its output shows `layer_height = 0.12`, `sparse_infill_density = 100%`, `brim_type = outer_only`, `filament_type = PLA`, `curr_bed_type = Textured PEI Plate`, and about 1081 layers. The sidecar has a 4Gi memory limit and a square 160 mm photo peaks at about 3.4 GiB while slicing, so a larger `--long` can get the slicer killed (HTTP error, `signal SIGKILL` in the sidecar log). Keep the sliced file out of Bambuddy: files over about 30 MB run its 1 GiB container out of memory.

## 4. Check the printer

`<skill>/printer.sh` shows the state and each AMS slot. You need:

- `connected True`, no HMS errors.
- A slot with white PLA and `remain` (percent of a 1 kg spool) of 10 or more. It was A1 on 2026-12-14; slots A2 and A3 held PETG, which is the wrong material.
- State `IDLE` or `FINISH`. `awaiting_plate_clear` can stay `True` after the plate is cleared (it did on 2026-12-16), so the camera decides, not this flag.

Check the plate with the printer camera: `POST /api/v1/printers/camera/stream-token`, then `GET /api/v1/printers/1/camera/snapshot?token=<token>` with the `X-API-Key` header, and read the image. If the plate is visibly empty, go on without asking. Ask Viktor only if something is on the plate or the image is too dark or unclear to tell.

## 5. Open it on the Mac

```sh
ssh mac 'mkdir -p ~/Downloads/lithophane'
scp $S/out/lithophane.gcode.3mf mac:Downloads/lithophane/
ssh mac 'open -a BambuStudio ~/Downloads/lithophane/lithophane.gcode.3mf'
```

Bambu Studio prints from cloud mode. Bambuddy cannot start prints on this printer.

## 6. Start the print when Viktor says go

Start only on Viktor's word in the current conversation. If `ssh mac 'screencapture -x /tmp/s.png'` fails, the screen permissions are gone: ask Viktor to press **Print plate**, then **Send**.

Otherwise drive the Mac:

1. Build the click helper: `scp <skill>/mclick.swift mac:/tmp/ && ssh mac 'swiftc -O -o /tmp/mclick /tmp/mclick.swift'`.
2. Screenshot: `ssh mac 'osascript -e "tell application \"BambuStudio\" to activate"; screencapture -x /tmp/s.png && sips -Z 1600 /tmp/s.png --out /tmp/s1.png'`, then `scp mac:/tmp/s1.png $S/` and read it.
3. Convert screenshot pixels to click points: multiply by the screen width in points divided by 1600. The screen was 1800 points wide, so the factor was 1.125. Get the width with `ssh mac 'osascript -e "tell application \"Finder\" to get bounds of window of desktop"'`.
4. If **Print plate** is greyed out, click the **Preview** tab first. Bambu Studio re-slices with the embedded settings in about a minute; check it still shows 1081 layers. Click **Print plate** at the top right: `ssh mac '/tmp/mclick X Y'`. Screenshot the Send dialog. Check that it shows printer P2S, Textured PEI Plate and PLA mapped to the white PLA slot, then click **Send**.
5. Watch `printer.sh` and the full status at `/api/v1/printers/1/status`. Done when the state goes `PREPARE`, then `RUNNING` with `tray_now` on the white PLA slot (0 = A1), nozzle target 220 and bed 55. The nozzle briefly targets 250 during the filament-load purge before layer 1; that is normal.
6. Look at the first layer: `POST /api/v1/printers/camera/stream-token`, then `GET /api/v1/printers/1/camera/snapshot?token=<token>` with the `X-API-Key` header.

Tell Viktor the finish time: `remaining_time` in minutes from the status.

## 7. Clean up

Once the print is running, remove `/tmp/mclick*`, `/tmp/s.png`, `/tmp/s1.png` and `~/Downloads/lithophane` on the Mac, and `$S` here. Nothing needs to stay in Bambuddy.

When it is done: break off the brim, and look through the smooth side with a lamp or window behind it.
