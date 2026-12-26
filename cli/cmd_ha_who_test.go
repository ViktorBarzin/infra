package main

import (
	"reflect"
	"testing"
)

func TestWhoRows(t *testing.T) {
	states := []haEntityState{
		{EntityID: "person.emil_barzin", State: "home", LastChanged: "2026-12-26T16:11:02.1+00:00",
			Attributes: map[string]any{"friendly_name": "Emil Barzin", "source": "device_tracker.emil_barzin_device_2",
				"device_trackers": []any{"device_tracker.emil_s_iphone_2", "device_tracker.emil_barzin_device_2"}}},
		{EntityID: "person.viktor_barzin", State: "not_home", LastChanged: "2026-12-26T09:00:00+00:00",
			Attributes: map[string]any{"friendly_name": "Viktor Barzin", "source": "device_tracker.viktor_barzins_iphone",
				"device_trackers": []any{"device_tracker.viktor_barzins_iphone"}}},
		// A person with no trackers (HA's own "MQTT" user) says nothing about presence.
		{EntityID: "person.mqtt", State: "unknown", Attributes: map[string]any{"friendly_name": "MQTT", "device_trackers": []any{}}},
		{EntityID: "device_tracker.emil_barzin_device_2", State: "home", Attributes: map[string]any{"source_type": "router"}},
		{EntityID: "device_tracker.viktor_barzins_iphone", State: "not_home", Attributes: map[string]any{"source_type": "gps"}},
	}
	got := whoRows("sofia", states)
	want := []whoRow{
		{House: "sofia", Person: "Emil Barzin", State: "home", By: "Wi-Fi", Tracker: "device_tracker.emil_barzin_device_2", Since: "2026-12-26 18:11"},
		{House: "sofia", Person: "Viktor Barzin", State: "away", By: "phone app", Tracker: "device_tracker.viktor_barzins_iphone", Since: "2026-12-26 11:00"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("whoRows =\n %+v\nwant\n %+v", got, want)
	}
}
