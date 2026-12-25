---
status: draft
plan: true
---

# Mushkoda: the garage opens itself when the Skoda comes home

The family opens two garage doors by hand on every arrival. Home Assistant Sofia will open both when a phone in the Skoda reaches home. It will also know if the car is in the garage.

<p class="swatches"><span style="--c:#a5d8ff">phones</span> <span style="--c:#b2f2bb">the automation</span> <span style="--c:#d3f9d8">its state</span> <span style="--c:#ffd8a8">cameras</span> <span style="--c:#e9ecef">doors and alarm</span></p>

## Arrival

A phone on the Skoda Wi-Fi enters the home zone. The automation opens both doors. The cameras then confirm the car.

```excalidraw
[
  {"type": "rectangle", "id": "phone", "x": 0, "y": 0, "width": 240, "height": 100, "backgroundColor": "#a5d8ff", "label": {"text": "Any family phone\non Wi-Fi 'My Skoda 9616'\nenters home (150 m)", "fontSize": 16}},
  {"type": "rectangle", "id": "auto", "x": 360, "y": 0, "width": 260, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "Mushkoda arrival\nautomation", "fontSize": 18}},
  {"type": "rectangle", "id": "loc", "x": 360, "y": 190, "width": 260, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "car location:\nnot in_garage", "fontSize": 16}},
  {"type": "rectangle", "id": "alarm", "x": 740, "y": -110, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "garage alarm:\ndisarm if armed", "fontSize": 16}},
  {"type": "rectangle", "id": "gate", "x": 740, "y": -10, "width": 240, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "outer gate PGM 04", "fontSize": 16}},
  {"type": "rectangle", "id": "door", "x": 740, "y": 70, "width": 240, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "own door PGM 08", "fontSize": 16}},
  {"type": "rectangle", "id": "cams", "x": 740, "y": 200, "width": 240, "height": 100, "backgroundColor": "#ffd8a8", "label": {"text": "Frigate: plate CB3269AE\non cam 16, 15, G03", "fontSize": 16}},
  {"type": "rectangle", "id": "front", "x": 360, "y": 330, "width": 260, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "front door 'arriving'\nunlock flow", "fontSize": 16}},
  {"type": "rectangle", "id": "push", "x": 740, "y": 360, "width": 240, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "push: car not seen\nin 3 min", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "phone"}, "end": {"id": "auto"}, "strokeColor": "#1971c2", "label": {"text": "trigger", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "loc"}, "end": {"id": "auto"}, "strokeColor": "#495057", "label": {"text": "condition", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "alarm"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "gate"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "auto"}, "end": {"id": "door"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "cams"}, "end": {"id": "front"}, "strokeColor": "#495057", "label": {"text": "plate seen", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cams"}, "end": {"id": "push"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "label": {"text": "no plate", "fontSize": 16}}
]
```

| Rule | Why |
|---|---|
| Phone Wi-Fi is "My Skoda 9616" now or in the last 10 min | follows whoever is in the car, never a walker or a taxi |
| One run per 5 min | two phones in the car must not pulse the gate twice; a second pulse stops it |
| Skip the outer gate if PGM 04 fired in the last 2 min | a manual press already opened it |
| Press PGM 08 only when its sensor says closed | the pulse toggles the door |
| Push "Opened both doors" at once | the driver must not press the button too |
| Front door goes to "arriving" only after the plate is seen | an opening for a wrong phone must not unlock the flat |

## Is the car in the garage

Camera order gives the direction. The own-door camera corrects the state on every opening.

```excalidraw
[
  {"type": "rectangle", "id": "away", "x": 0, "y": 40, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "away", "fontSize": 20}},
  {"type": "rectangle", "id": "in", "x": 640, "y": 40, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "in_garage", "fontSize": 20}},
  {"type": "arrow", "x": 220, "y": 65, "points": [[0, 0], [420, 0]], "start": {"id": "away"}, "end": {"id": "in"}, "strokeColor": "#2f9e44", "label": {"text": "plate on G03, then door closes", "fontSize": 16}},
  {"type": "arrow", "x": 640, "y": 110, "points": [[0, 0], [-420, 0]], "start": {"id": "in"}, "end": {"id": "away"}, "strokeColor": "#495057", "label": {"text": "door opens, then plate on 15 or 16", "fontSize": 16}},
  {"type": "rectangle", "id": "cls", "x": 250, "y": 200, "width": 360, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "door camera classifier:\nclosed | open, empty | open, car", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cls"}, "end": {"id": "in"}, "strokeColor": "#495057", "label": {"text": "open, car", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cls"}, "end": {"id": "away"}, "strokeColor": "#495057", "label": {"text": "open, empty", "fontSize": 16}}
]
```

## Build steps

| Step | What | Done when |
|---|---|---|
| 1 | Helper `input_select.mushkoda_location` and the two camera transitions | state follows today's trips |
| 2 | Frigate state classifier on the own door, trained from saved frames | it labels a past "open, car" frame right |
| 3 | Arrival automation with the rules above, live | the next real arrival opens both doors |
| 4 | Front-door "arriving" waits for the plate after an automatic opening | a trace shows the wait |
