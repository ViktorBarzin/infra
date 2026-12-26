package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// The HetrixTools v3 client for quiet mode (spec 007, quiet.hetrix,
// quiet.hetrix-budget). It is someone else's API, so the client stops at
// the first 401, 403 or 429 for the rest of the run, and waits for the
// rate-limit reset when the last answer left no call, instead of sending
// one that would get 429.

const (
	rsHetrixAPI        = "https://api.hetrixtools.com/v3"
	rsHetrixVaultPath  = "secret/hetrixtools"
	rsHetrixVaultField = "api_key"
	// rsHetrixMaxWait caps a wait for the rate-limit reset. The user limit
	// was 20 calls a minute on 2026-12-26.
	rsHetrixMaxWait = 70 * time.Second
	// rsHetrixTime is the API's window time format, minute precision.
	rsHetrixTime = "2006-01-02 15:04"
)

type rsHetrixMonitor struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Status string `json:"monitor_status"`
}

// rsHetrixWindow is one scheduled maintenance window.
type rsHetrixWindow struct {
	ID                string `json:"id"`
	MonitorID         string `json:"monitor_id"`
	Start             string `json:"start"`
	End               string `json:"end"`
	Timezone          string `json:"timezone"`
	WithNotifications bool   `json:"with_notifications"`
}

// errRsHetrixStopped is every call after a 401, 403 or 429 in this run.
var errRsHetrixStopped = errors.New("HetrixTools: no more calls this run after an earlier 401, 403 or 429")

// rsHetrixStatusError is an answer that is not a success.
type rsHetrixStatusError struct {
	Status int
	Body   string
}

func (e *rsHetrixStatusError) Error() string {
	return fmt.Sprintf("HetrixTools answered %d: %s", e.Status, e.Body)
}

func rsHetrixNotFound(err error) bool {
	var se *rsHetrixStatusError
	return errors.As(err, &se) && se.Status == http.StatusNotFound
}

type rsHetrixClient struct {
	Base  string
	HTTP  *http.Client
	Token func() (string, error)
	Now   func() time.Time
	Sleep func(ctx context.Context, d time.Duration) error

	token     string
	stopped   error
	remaining int // calls left in the user limit, -1 until an answer says
	reset     time.Time
	Calls     int
}

func newRsHetrixClient() *rsHetrixClient {
	return &rsHetrixClient{
		Base:      rsHetrixAPI,
		HTTP:      &http.Client{Timeout: 30 * time.Second},
		Token:     rsHetrixVaultToken,
		Now:       time.Now,
		Sleep:     rsSleep,
		remaining: -1,
	}
}

func rsHetrixVaultToken() (string, error) {
	out, err := exec.Command("vault", "kv", "get", "-field="+rsHetrixVaultField, rsHetrixVaultPath).Output()
	if err != nil {
		return "", fmt.Errorf("read %s#%s from Vault: %w", rsHetrixVaultPath, rsHetrixVaultField, err)
	}
	t := strings.TrimSpace(string(out))
	if t == "" {
		return "", fmt.Errorf("%s#%s is empty", rsHetrixVaultPath, rsHetrixVaultField)
	}
	return t, nil
}

// do sends one call and decodes a 2xx JSON answer into out.
func (c *rsHetrixClient) do(ctx context.Context, method, path string, body, out any) error {
	if c.stopped != nil {
		return fmt.Errorf("%w (%v)", errRsHetrixStopped, c.stopped)
	}
	if c.token == "" {
		t, err := c.Token()
		if err != nil {
			return err
		}
		c.token = t
	}
	if c.remaining == 0 {
		wait := c.reset.Sub(c.Now()) + time.Second
		if wait > rsHetrixMaxWait {
			return fmt.Errorf("HetrixTools rate limit: no call left until %s", c.reset.UTC().Format(time.RFC3339))
		}
		if wait > 0 {
			if err := c.Sleep(ctx, wait); err != nil {
				return err
			}
		}
		c.remaining = -1
	}
	var rd io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.Base+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	c.Calls++
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return fmt.Errorf("HetrixTools %s %s: %w", method, path, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if v, err := strconv.Atoi(resp.Header.Get("ratelimit-remaining-user")); err == nil {
		c.remaining = v
		if r, err := strconv.ParseInt(resp.Header.Get("ratelimit-reset-user"), 10, 64); err == nil {
			c.reset = time.Unix(r, 0)
		}
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		se := &rsHetrixStatusError{Status: resp.StatusCode, Body: strings.TrimSpace(string(raw))}
		switch resp.StatusCode {
		case http.StatusUnauthorized, http.StatusForbidden, http.StatusTooManyRequests:
			c.stopped = se
		}
		return fmt.Errorf("%s %s: %w", method, path, se)
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return fmt.Errorf("HetrixTools %s %s: read the answer: %w", method, path, err)
	}
	return nil
}

// Monitors lists every uptime monitor; the account has 10, one page.
func (c *rsHetrixClient) Monitors(ctx context.Context) ([]rsHetrixMonitor, error) {
	var page struct {
		Monitors []rsHetrixMonitor `json:"monitors"`
		Meta     struct {
			Pagination struct {
				Next *int `json:"next"`
			} `json:"pagination"`
		} `json:"meta"`
	}
	if err := c.do(ctx, http.MethodGet, "/uptime-monitors?per_page=200", nil, &page); err != nil {
		return nil, err
	}
	if page.Meta.Pagination.Next != nil {
		return nil, fmt.Errorf("HetrixTools lists more than 200 uptime monitors; quiet mode reads one page")
	}
	return page.Monitors, nil
}

// Schedule creates a maintenance window without notifications, in UTC,
// from rsHetrixStart(start) to end rounded up to the minute.
func (c *rsHetrixClient) Schedule(ctx context.Context, monitorID string, start, end time.Time) (rsHetrixWindow, error) {
	body := map[string]any{
		"monitor_id":         monitorID,
		"start":              rsHetrixStart(start).Format(rsHetrixTime),
		"end":                rsCeilMinute(end).Format(rsHetrixTime),
		"timezone":           "UTC",
		"with_notifications": false,
	}
	var w rsHetrixWindow
	if err := c.do(ctx, http.MethodPost, "/schedule-maintenance", body, &w); err != nil {
		return w, err
	}
	if w.ID == "" {
		return w, fmt.Errorf("HetrixTools created a window for %s but gave no ID", monitorID)
	}
	return w, nil
}

// Delete removes a window.
func (c *rsHetrixClient) Delete(ctx context.Context, id string) error {
	return c.do(ctx, http.MethodDelete, "/schedule-maintenance/"+url.PathEscape(id), nil, nil)
}

// EndMaintenance takes a monitor out of maintenance. Deleting a window
// that has started leaves its monitor in maintenance: seen live on
// 2026-12-26, when all 10 stayed maint_dnd after their windows were gone.
func (c *rsHetrixClient) EndMaintenance(ctx context.Context, monitorID string) error {
	return c.do(ctx, http.MethodPut, "/uptime-monitors/"+url.PathEscape(monitorID)+"/maintenance", map[string]any{"enabled": false}, nil)
}

// Windows lists every scheduled maintenance window, one call.
func (c *rsHetrixClient) Windows(ctx context.Context) ([]rsHetrixWindow, error) {
	var page struct {
		Windows []rsHetrixWindow `json:"scheduled_maintenances"`
	}
	if err := c.do(ctx, http.MethodGet, "/schedule-maintenance?per_page=200", nil, &page); err != nil {
		return nil, err
	}
	return page.Windows, nil
}

// rsHetrixStart is the first whole minute at least rsHetrixLead after t.
// HetrixTools answers 400 "starting time cannot be in the past" to the
// current minute, and the lead keeps a call sent at :59 from landing in
// the past.
func rsHetrixStart(t time.Time) time.Time {
	return rsCeilMinute(t.Add(rsHetrixLead))
}

const rsHetrixLead = 15 * time.Second

func rsCeilMinute(t time.Time) time.Time {
	t = t.UTC()
	if f := t.Truncate(time.Minute); !f.Equal(t) {
		return f.Add(time.Minute)
	}
	return t
}
