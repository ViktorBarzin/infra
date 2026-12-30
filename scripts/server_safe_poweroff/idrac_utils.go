package main

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/golang/glog"
)

type PowerStateResponse struct {
	PowerState string `json:"PowerState"`
}
type ResetType string

const (
	On               ResetType = "On"
	GracefulShutdown ResetType = "GracefulShutdown"
	ForceRestart     ResetType = "ForceRestart" // the boot watchdog's host heal
)

// idracHTTPClient trusts the iDRAC self-signed certificate (without
// InsecureSkipVerify the POST fails TLS verification — a latent bug alongside
// the wrong URL) and applies a hard timeout so a hung iDRAC cannot wedge the
// watchdog between its 10-minute runs.
func idracHTTPClient() *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
		},
	}
}

func checkPowerState(cred idracCredentials) (string, error) {
	redfishURL := fmt.Sprintf("%s/redfish/v1/Systems/System.Embedded.1", cred.url)

	req, err := http.NewRequest("GET", redfishURL, nil)
	if err != nil {
		return "", fmt.Errorf("failed to create request: %v", err)
	}
	req.SetBasicAuth(cred.username, cred.password)
	req.Header.Set("Accept", "application/json")

	resp, err := idracHTTPClient().Do(req)
	if err != nil {
		return "", fmt.Errorf("failed to send request: %v", err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return "", fmt.Errorf("failed to read response body: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("unexpected status code: %d, response: %s", resp.StatusCode, string(body))
	}

	var psr PowerStateResponse
	if err := json.Unmarshal(body, &psr); err != nil {
		return "", fmt.Errorf("failed to parse JSON response: %v", err)
	}
	return psr.PowerState, nil
}

func performGracefulShutdown(cred idracCredentials) error {
	return performResetType(cred, GracefulShutdown)
}

func performPowerOn(cred idracCredentials) error {
	return performResetType(cred, On)
}

// performResetType POSTs a Redfish ComputerSystem.Reset action. The error is
// meaningful and MUST be checked by the caller (see main.go) — the 2026-07-18
// unclean shutdown was this returning an error into a bare `https://192.168.1.4`
// that main() then discarded.
func performResetType(cred idracCredentials, resetType ResetType) error {
	// The reset ACTION endpoint — NOT the iDRAC web root. POSTing to cred.url
	// hits the root and silently does nothing.
	resetURL := fmt.Sprintf("%s/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset", cred.url)
	glog.Warningf("Issuing Redfish reset %q to %s", resetType, resetURL)

	payloadBytes, err := json.Marshal(map[string]string{"ResetType": string(resetType)})
	if err != nil {
		return fmt.Errorf("failed to marshal payload: %v", err)
	}

	req, err := http.NewRequest("POST", resetURL, bytes.NewBuffer(payloadBytes))
	if err != nil {
		return fmt.Errorf("failed to create request: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.SetBasicAuth(cred.username, cred.password)

	resp, err := idracHTTPClient().Do(req)
	if err != nil {
		return fmt.Errorf("reset %q POST failed: %v", resetType, err)
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(resp.Body)
	// Redfish reset actions return 200, 202 or 204 on success.
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusAccepted && resp.StatusCode != http.StatusNoContent {
		return fmt.Errorf("reset %q unexpected status %d: %s: %w", resetType, resp.StatusCode, string(body), errResetRefused)
	}
	glog.Warningf("Reset %q accepted by iDRAC (HTTP %d).", resetType, resp.StatusCode)
	return nil
}

// idracClient is the boot watchdog's view of the iDRAC (boot_run.go).
type idracClient struct{ cred idracCredentials }

func (c idracClient) forceRestart() error { return performResetType(c.cred, ForceRestart) }

// errLCRenumbered: the lifecycle log's newest entry is numbered below the
// mark, as after a log clear or an iDRAC reset to defaults.
var errLCRenumbered = errors.New("lifecycle log renumbered: its newest entry is below the mark")

// errResetRefused: the iDRAC answered a reset with an error status, so the
// reset was not done. A transport error is not this: the reset may have gone
// through.
var errResetRefused = errors.New("refused by the iDRAC")

// idracJob is one entry of the iDRAC's job queue.
type idracJob struct {
	ID       string `json:"Id"`
	Name     string `json:"Name"`
	JobType  string `json:"JobType"`
	JobState string `json:"JobState"`
}

// runningJob names an iDRAC job that is running now, such as a firmware
// update the Lifecycle Controller flashes during a boot, or returns "". A
// ForceRestart in the middle of one can leave a part with half its firmware
// (watchdog.idrac-job).
func (c idracClient) runningJob() (string, error) {
	req, err := http.NewRequest("GET", c.cred.url+"/redfish/v1/Managers/iDRAC.Embedded.1/Jobs?$expand=*($levels=1)", nil)
	if err != nil {
		return "", err
	}
	req.SetBasicAuth(c.cred.username, c.cred.password)
	req.Header.Set("Accept", "application/json")
	resp, err := idracHTTPClient().Do(req)
	if err != nil {
		return "", fmt.Errorf("iDRAC jobs: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("iDRAC jobs: HTTP %d", resp.StatusCode)
	}
	var body struct {
		Members []idracJob `json:"Members"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return "", fmt.Errorf("iDRAC jobs: %v", err)
	}
	return runningJobOf(body.Members)
}

// runningJobOf is the first firmware, BIOS or RAID job in a running state.
// Other job types, and a job that is only scheduled, do not count: neither
// can be cut short by a reset, and a stale one would hold the heal.
func runningJobOf(jobs []idracJob) (string, error) {
	states := 0
	for _, j := range jobs {
		if j.JobState != "" {
			states++
		}
		switch j.JobType {
		case "FirmwareUpdate", "BIOSConfiguration", "RAIDConfiguration":
		default:
			continue
		}
		switch strings.ToLower(j.JobState) {
		case "running", "starting": // a download can be cut short safely
			return fmt.Sprintf("%s %s (%s)", j.ID, j.Name, j.JobState), nil
		}
	}
	if len(jobs) > 0 && states == 0 {
		return "", errors.New("iDRAC jobs: no job carries a JobState; the $expand query is not honoured")
	}
	return "", nil
}

// resetsAfter reads the lifecycle log, newest first, down to the entry
// numbered mark. It returns the newest entry's number and the newest host
// reset after mark: SYS1000 (turning on), SYS1001 (turning off) or SYS1003
// (CPU resetting), which the iDRAC logs at every power change and reset.
// With mark 0 it reads only the newest entry. The entry numbers, not the
// times, order the log: the iDRAC's clock has jumped across a power cycle
// (watchdog.not-a-network-cut).
func (c idracClient) resetsAfter(mark int64) (int64, string, error) {
	var newest int64
	next := "/redfish/v1/Managers/iDRAC.Embedded.1/Logs/Lclog"
	for page := 0; page < 8 && next != ""; page++ {
		req, err := http.NewRequest("GET", c.cred.url+next, nil)
		if err != nil {
			return newest, "", err
		}
		req.SetBasicAuth(c.cred.username, c.cred.password)
		req.Header.Set("Accept", "application/json")
		resp, err := idracHTTPClient().Do(req)
		if err != nil {
			return newest, "", fmt.Errorf("lifecycle log: %v", err)
		}
		var body struct {
			Members []struct {
				ID        string `json:"Id"`
				Created   string `json:"Created"`
				MessageID string `json:"MessageId"`
				Message   string `json:"Message"`
			} `json:"Members"`
			NextLink string `json:"Members@odata.nextLink"`
		}
		err = json.NewDecoder(resp.Body).Decode(&body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != http.StatusOK {
			return newest, "", fmt.Errorf("lifecycle log: HTTP %d: %v", resp.StatusCode, err)
		}
		for _, e := range body.Members {
			id, err := strconv.ParseInt(e.ID, 10, 64)
			if err != nil {
				continue
			}
			if newest == 0 && mark > 0 && id < mark {
				return id, "", errLCRenumbered
			}
			newest = max(newest, id)
			if mark == 0 || id <= mark {
				return newest, "", nil
			}
			switch e.MessageID {
			case "SYS1000", "SYS1001", "SYS1003":
				return newest, fmt.Sprintf("%s %q at %s", e.MessageID, e.Message, e.Created), nil
			}
		}
		next = body.NextLink
	}
	// 8 pages without reaching the mark and no reset in them: the newest
	// 400 entries hold none, which is what counts after a long silence.
	glog.Warningf("boot: lifecycle log: entry %d is more than 8 pages back; read the newest 400", mark)
	return newest, "", nil
}

// lifecycleSince returns the lifecycle log entries created at or after since,
// oldest first, without the login and logout entries that the watchdog and Home
// Assistant add every few minutes. It reads at most 8 pages of 50, newest
// first.
func (c idracClient) lifecycleSince(since time.Time) (string, error) {
	type entry struct {
		Created   string `json:"Created"`
		MessageID string `json:"MessageId"`
		Message   string `json:"Message"`
	}
	var kept []entry
	next := "/redfish/v1/Managers/iDRAC.Embedded.1/Logs/Lclog"
	for page := 0; page < 8 && next != ""; page++ {
		req, err := http.NewRequest("GET", c.cred.url+next, nil)
		if err != nil {
			return "", err
		}
		req.SetBasicAuth(c.cred.username, c.cred.password)
		req.Header.Set("Accept", "application/json")
		resp, err := idracHTTPClient().Do(req)
		if err != nil {
			return "", fmt.Errorf("lifecycle log: %v", err)
		}
		var body struct {
			Members  []entry `json:"Members"`
			NextLink string  `json:"Members@odata.nextLink"`
		}
		err = json.NewDecoder(resp.Body).Decode(&body)
		resp.Body.Close()
		if err != nil {
			return "", fmt.Errorf("lifecycle log: HTTP %d: %v", resp.StatusCode, err)
		}
		older := false
		for _, e := range body.Members {
			t, err := time.Parse(time.RFC3339, e.Created)
			if err == nil && t.Before(since) {
				older = true
				break
			}
			if !strings.HasPrefix(e.MessageID, "USR") {
				kept = append(kept, e)
			}
		}
		if older {
			break
		}
		next = body.NextLink
	}
	var s strings.Builder
	for i := len(kept) - 1; i >= 0; i-- {
		fmt.Fprintf(&s, "%s %s %s\n", kept[i].Created, kept[i].MessageID, kept[i].Message)
	}
	if s.Len() == 0 {
		return "(no entries apart from logins)", nil
	}
	return s.String(), nil
}
