---
status: executing
plan: true
---

# Garage auto: the garage opens itself when the Skoda comes home

The family opens two garage doors by hand on every arrival. Home Assistant Sofia opens both when a phone in the Skoda comes home. It closes the own door when nobody is in the garage. Version 2 uses 30 days of door, phone, alarm and camera history.

## Switched off on 25 Dec 2026

Viktor switched off the whole garage automation at 22:30. The outer gate pulses only when cam 10 sees the car at the gate. It needs about 10 s to open, so at 22:09 the car waited.

Emil can switch it on for himself as `ebarzin` in Home Assistant Sofia. The "Гараж автоматично" tab of the Сигурност dashboard (`/alarmena-s-ma/garage-auto`, shown only to Viktor and Emil) has these steps, the switches, live status, the last events and the cameras.

| Step | Where |
|---|---|
| Turn on all 10 automations | Settings > Automations & scenes, search "garage auto" |
| Turn on `input_boolean.garage_auto_open` and `..._auto_open_emil`; keep `..._viktor` and `..._valia` off | Settings > Devices & services > Helpers |
| Close after 5 min with nobody there: turn on `input_boolean.garage_auto_close` | Helpers |
| Pushes to Emil instead of Viktor: change `['viktor']` to `['emil']` | YAML of "Garage auto: open the garage on arrival" and "Garage auto: close the garage when nobody is there" |

<p class="swatches"><span style="--c:#a5d8ff">phones</span> <span style="--c:#b2f2bb">the automation</span> <span style="--c:#d3f9d8">its state</span> <span style="--c:#ffd8a8">cameras</span> <span style="--c:#e9ecef">doors and alarm</span></p>

## Arrival

A phone on the Skoda Wi-Fi enters the home zone. The own door opens 90 s later, or at once when cam 10 or cam 16 sees a car come in. Any opening of the door uses up the arrival.

```excalidraw
[
  {"type": "rectangle", "id": "phone", "x": 0, "y": 0, "width": 250, "height": 100, "backgroundColor": "#a5d8ff", "label": {"text": "phone on 'My Skoda 9616'\nenters home (150 m)\nor joins it at home", "fontSize": 16}},
  {"type": "rectangle", "id": "cand", "x": 360, "y": 0, "width": 260, "height": 100, "backgroundColor": "#d3f9d8", "label": {"text": "arrival for 10 min\n(person home, car Wi-Fi,\nno door opening since)", "fontSize": 16}},
  {"type": "rectangle", "id": "dwell", "x": 360, "y": 160, "width": 260, "height": 60, "backgroundColor": "#b2f2bb", "label": {"text": "90 s in the zone", "fontSize": 16}},
  {"type": "rectangle", "id": "cams", "x": 0, "y": 160, "width": 250, "height": 60, "backgroundColor": "#ffd8a8", "label": {"text": "car on cam 10 or 16\ncoming in", "fontSize": 16}},
  {"type": "rectangle", "id": "door", "x": 740, "y": 70, "width": 240, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "own door PGM 08\nif closed, still,\nalarm disarmed", "fontSize": 16}},
  {"type": "rectangle", "id": "gate", "x": 740, "y": -60, "width": 240, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "outer gate PGM 04\non a cam 10 car,\nif gate model closed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "phone"}, "end": {"id": "cand"}, "strokeColor": "#1971c2"},
  {"type": "arrow", "start": {"id": "cand"}, "end": {"id": "door"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "cand"}, "end": {"id": "gate"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "dwell"}, "end": {"id": "door"}, "strokeColor": "#495057", "label": {"text": "or", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "cams"}, "end": {"id": "dwell"}, "strokeColor": "#495057", "label": {"text": "or", "fontSize": 16}}
]
```

| Rule | Why (30 days to 25 Dec) |
|---|---|
| Arrival: zone entry with the car Wi-Fi now, or in the last 10 min and the phone not on a Barzini network; the phone gets 30 s to report it | phones lose the car Wi-Fi on the way in 3 times |
| Open 90 s after entry, or at once on a car on cam 10 or cam 16 that is not driving out | 9 drive-bys at the zone edge lasted 40 to 67 s; the camera opens 58 of 65 arrivals in time |
| A car on cam 16 4 to 40 s after cam 15 or the corridor, or on cam 10 0 to 60 s after cam 16, is driving out | departures pass 15 then 16 in 59 of 62 |
| Any door opening ends the arrival, and a door opening in the 5 min before entry blocks it | stale car Wi-Fi would reopen the door 7 times after people closed it |
| Car brought in from street parking: phone joins the car Wi-Fi at home, then cam 10 sees a car within 5 min; not if the door opened in the 10 min before | 3 arrivals had no zone change |
| Pulse PGM 08 only if the door is closed for 5 s, no PGM 08 run in 30 s, no automatic open in 5 min | a pulse toggles the door |
| Garage alarm armed: disarm, and do not pulse if it does not disarm in 20 s; any other state: do not pulse | an open door on an armed partition sets off the siren |
| Outer gate: on a cam 10 car, wait up to 30 s for the gate model to read closed for 5 s, then one pulse | the gate closes itself after about 40 s |
| Push to Viktor before the pulse; all its pushes go to Viktor only | one person follows the automation |
| Per person switch `input_boolean.garage_auto_open_<person>`; master `input_boolean.garage_auto_open` | turn it off for one driver |

## Close when nobody is there

Every opening of the own door closes after 5 min with nobody in the garage. A push to Viktor with a "Не затваряй" button comes 1 min before.

| Rule | Why |
|---|---|
| Garage PIR `binary_sensor.evohd_zone_garaj_pir_open` off for 5 min | it fired in all 166 door openings and never with the garage empty |
| Corridor person `binary_sensor.vermont_garage_person_occupancy` off for 5 min | the PIR misses a person who stands still |
| Both online, and the corridor camera online | the alarm link dropped 82 times in 30 days |
| No new car on cam 10, cam 15 or the corridor for 5 min; no PGM press in 90 s; no arrival running | a car may be coming in |
| Cars count by new Frigate events, not occupancy | a parked car holds occupancy on for hours |
| The wait stops on the button, motion, a person, a car, a door change or a PGM press | someone is there |
| One pulse per opening, then a push with the result | a second pulse could open it again |
| PIR or camera offline for 10 min with the door open: a push, no close | it cannot check |
| Re-arm the garage alarm if an arrival disarmed it, after 10 min with the door closed and no PIR motion | a person standing still would trigger it |

## Is the car in the garage

In: a car passes cam 16, then the corridor or cam 15, and the own door closes within 10 min. Out: a car passes cam 15 or the corridor, then cam 16, within 10 min of the door moving. This is information only. It does not stop an arrival, because a neighbour's car made it wrong 9 times.

## Parts in Home Assistant Sofia and Frigate

| Part | What it does |
|---|---|
| Frigate model `outer_gate` | state model on a crop of cam 16; `sensor.vermont_16_outer_gate_classification` |
| Frigate camera `vermont-10` detection | cars in front of the outer gate |
| `garage_wifi_seen` | when each phone joined or left the car Wi-Fi; joins at home |
| `garage_zone_entry` | the arrival record `input_datetime.garage_entry_<person>` |
| `garage_arrival_open` | opens the own door |
| `garage_gate_at_car` | opens the outer gate |
| `garage_car_pass` | new car times on cam 10, 16, 15 and the corridor |
| `garage_door_episode` | start of each door opening; under 20 s closed is the same opening |
| `garage_arrival_confirmed` | ends `timer.garage_arrival` (10 min, survives a restart); sets "arriving" |
| `garage_car_location` | `input_select.garage_car_location`; pushes Viktor |
| `garage_idle_close` | the close above; switch `input_boolean.garage_auto_close` |
| `garage_rearm` | the alarm re-arm |
| `house_mode_state_updater` | its two garage branches wait while `timer.garage_arrival` runs |

