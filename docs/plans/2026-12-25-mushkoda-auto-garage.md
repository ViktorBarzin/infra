---
status: executing
plan: true
---

# Mushkoda: the garage opens itself when the Skoda comes home

The family opens two garage doors by hand on every arrival. Home Assistant Sofia opens both when a phone in the Skoda reaches home. It also tracks if the car is in the garage.

<p class="swatches"><span style="--c:#a5d8ff">phones</span> <span style="--c:#b2f2bb">the automation</span> <span style="--c:#d3f9d8">its state</span> <span style="--c:#ffd8a8">cameras</span> <span style="--c:#e9ecef">doors and alarm</span></p>

## Arrival

A phone on the Skoda Wi-Fi enters the home zone. The automation opens the own door at once. The outer gate closes itself about 40 s after it opens. So the automation opens it when cam 10 sees a car in front of it. The cameras then confirm a car came in.

```excalidraw
[
  {"type": "rectangle", "id": "phone", "x": 0, "y": 0, "width": 240, "height": 100, "backgroundColor": "#a5d8ff", "label": {"text": "Any family phone\non Wi-Fi 'My Skoda 9616'\nenters home (150 m)", "fontSize": 16}},
  {"type": "rectangle", "id": "auto", "x": 360, "y": 0, "width": 260, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "mushkoda_arrival_open", "fontSize": 18}},
  {"type": "rectangle", "id": "loc", "x": 360, "y": 190, "width": 260, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "car location:\nnot in_garage", "fontSize": 16}},
  {"type": "rectangle", "id": "gatecls", "x": 0, "y": 190, "width": 240, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "cam 16 gate model:\nclosed | partial | open", "fontSize": 16}},
  {"type": "rectangle", "id": "alarm", "x": 740, "y": -110, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "garage alarm:\ndisarm if armed", "fontSize": 16}},
  {"type": "rectangle", "id": "gate", "x": 740, "y": -10, "width": 240, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "outer gate PGM 04", "fontSize": 16}},
  {"type": "rectangle", "id": "cam10", "x": 1080, "y": -10, "width": 220, "height": 60, "backgroundColor": "#ffd8a8", "label": {"text": "cam 10: car\nin front of the gate", "fontSize": 16}},
  {"type": "rectangle", "id": "door", "x": 740, "y": 70, "width": 240, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "own door PGM 08", "fontSize": 16}},
  {"type": "rectangle", "id": "cams", "x": 740, "y": 200, "width": 240, "height": 100, "backgroundColor": "#ffd8a8", "label": {"text": "a car passes\ncam 16, then cam 15", "fontSize": 16}},
  {"type": "rectangle", "id": "front", "x": 360, "y": 330, "width": 260, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "front door 'arriving'\nunlock flow", "fontSize": 16}},
  {"type": "rectangle", "id": "push", "x": 740, "y": 360, "width": 240, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "no car in 5 min:\nclose own door if safe,\nre-arm alarm, push", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "phone"}, "end": {"id": "auto"}, "strokeColor": "#1971c2", "label": {"text": "trigger", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "loc"}, "end": {"id": "auto"}, "strokeColor": "#495057", "label": {"text": "condition", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "gatecls"}, "end": {"id": "auto"}, "strokeColor": "#495057", "label": {"text": "only if closed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "alarm"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "gate"}, "strokeColor": "#2f9e44", "strokeStyle": "dashed", "label": {"text": "waits", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cam10"}, "end": {"id": "gate"}, "strokeColor": "#2f9e44", "label": {"text": "opens", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "door"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "cams"}, "end": {"id": "front"}, "strokeColor": "#495057", "label": {"text": "car came in", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cams"}, "end": {"id": "push"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "label": {"text": "no car", "fontSize": 16}}
]
```

| Rule | Why |
|---|---|
| Phone Wi-Fi is "My Skoda 9616" now or in the last 10 min | follows whoever is in the car, never a walker or a taxi |
| The phone was away for at least 3 min | GPS jumps in the underground garage must not count as an arrival |
| One run per 5 min | two phones in the car must not pulse the gate twice |
| Pulse the outer gate when cam 10 sees a car during the 5 min after the arrival | on 25 Dec a pulse at zone entry opened the gate 53 s before the car came, and the gate closed itself first |
| Pulse the outer gate only when the gate model has said "closed" for 5 s and PGM 04 did not fire in the last 60 s | a pulse toggles the gate; on an open or moving gate it would stop or close it |
| Pulse PGM 08 only when its sensor says closed | the pulse toggles the door |
| Close the own door 5 min after the arrival only if this arrival opened it, nobody touched it since, no camera saw a car or a garage person, and the car is not in the garage | the own door does not close itself; any sign of a person or car keeps it open |
| Pulse the own door to close it once, never a second time; push if it is still open after 90 s | a second pulse could open it again |
| Never close the outer gate | it closes itself after about 40 s |
| Re-arm the garage alarm in the same mode if this arrival disarmed it and nobody came | the alarm must not stay off after a false arrival |
| Push to the driver, Emil and Viktor | the driver must not press the button too |
| Front door goes to "arriving" only after a car came in | an opening for a wrong phone must not unlock the flat |
| `input_boolean.mushkoda_auto_open` off stops it | one switch to turn it off |

## Is the car in the garage

The order of cam 16 and cam 15 gives the direction. Frigate read no plate on 25 Dec, so the rules do not need one.

```excalidraw
[
  {"type": "rectangle", "id": "away", "x": 0, "y": 40, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "away", "fontSize": 20}},
  {"type": "rectangle", "id": "in", "x": 640, "y": 40, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "in_garage", "fontSize": 20}},
  {"type": "arrow", "x": 220, "y": 65, "points": [[0, 0], [420, 0]], "start": {"id": "away"}, "end": {"id": "in"}, "strokeColor": "#2f9e44", "label": {"text": "car 16 then 15, then own door closes", "fontSize": 16}},
  {"type": "arrow", "x": 640, "y": 110, "points": [[0, 0], [-420, 0]], "start": {"id": "in"}, "end": {"id": "away"}, "strokeColor": "#495057", "label": {"text": "own door moves, then car 15 then 16", "fontSize": 16}}
]
```

## Parts in Home Assistant Sofia and Frigate

| Part | What it does |
|---|---|
| Frigate model `outer_gate` | state model on a crop of cam 16; 225 labelled frames; HA `sensor.vermont_16_outer_gate_classification` |
| `automation.mushkoda_phone_on_the_car_wi_fi` | stores when each phone was on the car Wi-Fi |
| `automation.mushkoda_open_the_garage_on_arrival` | the arrival rules above |
| `automation.mushkoda_car_seen_on_cam_16_or_cam_15` | stores when a new car appears on cam 10, cam 16 or cam 15 (Frigate MQTT) |
| `automation.mushkoda_open_the_outer_gate_when_the_car_is_in_front_of_it` | pulses PGM 04 on a cam 10 car while `timer.mushkoda_arrival` runs, pushes Viktor |
| `automation.mushkoda_arrival_confirmed_by_cameras` | stops `timer.mushkoda_arrival` and sets "arriving" |
| `automation.mushkoda_doors_opened_but_no_car_came_in` | after 5 min with no car: the guarded close, the alarm re-arm and the push |
| `automation.mushkoda_in_the_garage_or_away` | sets `input_select.mushkoda_location`, pushes Viktor "in the garage" or "left" |
| `automation.house_mode_state_updater` | its two garage branches wait while `timer.mushkoda_arrival` runs |
| Frigate camera `vermont-10` detection | car detection in front of the outer gate, saved in the Frigate config |
