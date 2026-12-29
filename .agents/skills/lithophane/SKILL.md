---
name: lithophane
description: Make a 3D-printed lithophane from a photo (Immich share link or image file) on the Sofia P2S. Builds the model with emo's proven settings, slices it, opens it in Bambu Studio on the shared Windows machine and starts the print when he says go.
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

## 5. Open it on the Windows machine

Bambu Studio runs in wizard's Windows session on the shared Windows machine (VM 301 at 192.168.1.230 since 2026-12-29), signed in to emo's Bambu account, and prints through the Bambu cloud. Bambuddy cannot start prints on this printer.

```sh
ssh wizard@192.168.1.230 'New-Item -ItemType Directory -Force $env:USERPROFILE\Downloads\lithophane | Out-Null'
scp $S/out/lithophane.gcode.3mf wizard@192.168.1.230:Downloads/lithophane/
```

Take the screen with the `vm300-windows` MCP server's own `PowerShell` tool: `powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 take -Owner wizard -WaitSeconds 60`. Exit code 2 means the screen is busy: stop and tell Viktor. From here on, every path out of this step and the next ends with the same command and `release`, also after a failure.

Open the file in a fresh Bambu Studio: `Get-Process bambu-studio -EA 0 | Stop-Process -Force` through the same `PowerShell` tool, then the `App` tool with `mode=launch_executable`, `executable=C:\Program Files\Bambu Studio\bambu-studio.exe` and the file `C:\Users\wizard\Downloads\lithophane\lithophane.gcode.3mf` as the argument. The machine has no GPU, so Bambu Studio draws with the Mesa `opengl32.dll` it ships: loading takes about 2 minutes, and the window reads as not responding while it works. Wait until `(Get-Process bambu-studio).Responding` is `True` and a Screenshot shows the plate. Close any popup (Parameter recommendation, configuration update) with its X or OK. Done when the Prepare tab shows printer **Bambu Lab P2S** and process **Lithophane 0.12mm @BBL P2S**. If the avatar at the top of the Home tab reads **Login/Register** instead of **Ebarzin**, the sign-in is gone: release the screen and ask Viktor, since a new sign-in needs a code from emo's email.

## 6. Start the print when Viktor says go

Start only on Viktor's word in the current conversation. The screen is 1280 x 800, and Screenshot pixels are screen pixels.

1. Click the **Preview** tab. Bambu Studio re-slices with the embedded settings in about 2 minutes. Check the slider top reads 1081 and the Slicing Result shows about 72 g.
2. Click **Print plate** at the top right, then Screenshot the Send print job dialog. Check it shows printer **3DP-22E-704** (Bambu Lab P2S 0.4mm), **Textured PEI** and PLA mapped to the white PLA slot (**A1**). "Synchronizing device information timed out" with PLA on **Ext** means the printer is offline: close the dialog with its X, check `printer.sh`, and ask Viktor to power it on.
3. Click **Send**. Screenshot until the dialog is gone, then release the screen.
4. Watch `printer.sh` and the full status at `/api/v1/printers/1/status`. Done when the state goes `PREPARE`, then `RUNNING` with `tray_now` on the white PLA slot (0 = A1), nozzle target 220 and bed 55. The nozzle briefly targets 250 during the filament-load purge before layer 1; that is normal.
5. Look at the first layer: `POST /api/v1/printers/camera/stream-token`, then `GET /api/v1/printers/1/camera/snapshot?token=<token>` with the `X-API-Key` header.

Tell Viktor the finish time: `remaining_time` in minutes from the status.

If the Windows machine is down, open the file on Viktor's Mac instead (`scp` it to `mac:Downloads/`, then `ssh mac 'open -a BambuStudio ~/Downloads/lithophane.gcode.3mf'`) and ask him to press **Print plate**, then **Send**.

## 7. Clean up

Once the print is running, remove `C:\Users\wizard\Downloads\lithophane` on the Windows machine (`ssh wizard@192.168.1.230 'Remove-Item -Recurse $env:USERPROFILE\Downloads\lithophane'`) and `$S` here. Leave Bambu Studio open. Nothing needs to stay in Bambuddy.

When it is done: break off the brim, and look through the smooth side with a lamp or window behind it.
