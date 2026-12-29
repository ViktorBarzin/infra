package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"text/tabwriter"
	"time"
)

// `ha who` answers "who is home" from each house's Home Assistant persons. A
// person is home when one of their Wi-Fi trackers is home (the Device
// registry's router trackers, source_type router), else HA follows the phone
// app's location (gps). See docs/runbooks/site-agent.md, "Presence".

var haHouseZones = map[string]string{"sofia": "Europe/Sofia", "london": "Europe/London"}

type whoRow struct {
	House   string `json:"house"`
	Person  string `json:"person"`
	State   string `json:"state"`
	By      string `json:"by"`
	Tracker string `json:"tracker"`
	Since   string `json:"since"`
}

func haWhoCommands() []Command {
	return []Command{
		{Path: []string{"ha", "who"}, Tier: TierRead,
			Summary: "who is home at each house, and whether Wi-Fi or the phone app says so: ha who [--instance sofia|london] [--json]", Run: haWho},
	}
}

// whoRows turns one house's /api/states into a row per person with trackers.
func whoRows(house string, states []haEntityState) []whoRow {
	source := map[string]string{}
	for _, s := range states {
		if t, ok := s.Attributes["source_type"].(string); ok {
			source[s.EntityID] = t
		}
	}
	loc, err := time.LoadLocation(haHouseZones[house])
	if err != nil {
		loc = time.UTC
	}
	var rows []whoRow
	for _, s := range states {
		trackers, _ := s.Attributes["device_trackers"].([]any)
		if !strings.HasPrefix(s.EntityID, "person.") || len(trackers) == 0 {
			continue
		}
		name, _ := s.Attributes["friendly_name"].(string)
		tracker, _ := s.Attributes["source"].(string)
		by := map[string]string{"router": "Wi-Fi", "gps": "phone app"}[source[tracker]]
		if by == "" {
			by = source[tracker]
		}
		state := s.State
		if state == "not_home" {
			state = "away"
		}
		since := s.LastChanged
		if t, err := time.Parse(time.RFC3339Nano, s.LastChanged); err == nil {
			since = t.In(loc).Format("2006-01-02 15:04")
		}
		rows = append(rows, whoRow{House: house, Person: name, State: state, By: by, Tracker: tracker, Since: since})
	}
	return rows
}

func haWho(args []string) error {
	houses := []string{"sofia", "london"}
	asJSON := false
	for i := 0; i < len(args); i++ {
		switch a := args[i]; {
		case a == "--json":
			asJSON = true
		case a == "--instance" && i+1 < len(args):
			houses = []string{args[i+1]}
			i++
		case strings.HasPrefix(a, "--instance="):
			houses = []string{strings.TrimPrefix(a, "--instance=")}
		default:
			return fmt.Errorf("usage: homelab ha who [--instance sofia|london] [--json]")
		}
	}
	var rows []whoRow
	for _, house := range houses {
		inst, err := resolveHAInstance(house)
		if err != nil {
			return err
		}
		tok, err := haTokenFor(inst)
		if err != nil {
			return err
		}
		api := haAPI{base: "https://ha-" + inst.name + ".viktorbarzin.me", token: tok, hc: &http.Client{Timeout: 30 * time.Second}}
		resp, err := api.do(http.MethodGet, "/api/states", nil)
		if err != nil {
			return fmt.Errorf("ha-%s states: %w", house, err)
		}
		var states []haEntityState
		if resp.StatusCode != http.StatusOK {
			resp.Body.Close()
			return fmt.Errorf("ha-%s states: HTTP %d", house, resp.StatusCode)
		}
		err = json.NewDecoder(resp.Body).Decode(&states)
		resp.Body.Close()
		if err != nil {
			return fmt.Errorf("ha-%s states: %w", house, err)
		}
		rows = append(rows, whoRows(house, states)...)
	}
	if asJSON {
		b, _ := json.MarshalIndent(rows, "", "  ")
		fmt.Println(string(b))
		return nil
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, "HOUSE\tPERSON\tSTATE\tBY\tSINCE\tTRACKER")
	for _, r := range rows {
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\t%s\n", r.House, r.Person, r.State, r.By, r.Since, r.Tracker)
	}
	return w.Flush()
}
