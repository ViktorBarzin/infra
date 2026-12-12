package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"time"
)

// The usage endpoint Codex itself reads for /status (Codex 0.177.3,
// backend-client client.rs and the rate_limit_* models).
const (
	codexUsageURL       = "https://chatgpt.com/backend-api/wham/usage"
	codexSharedAuthPath = "/opt/codex-shared/auth.json"
)

// codexAuth is what a Reading needs from the shared sign-in. The sign-in file
// is only ever read (reading.no-sign-in-renewal).
type codexAuth struct {
	AccessToken string
	AccountID   string
	Expires     time.Time // zero when the token carries no exp
}

func loadCodexAuth(path string) (codexAuth, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return codexAuth{}, fmt.Errorf("sign-in file: %w", err)
	}
	var f struct {
		Tokens *struct {
			AccessToken string `json:"access_token"`
			AccountID   string `json:"account_id"`
		} `json:"tokens"`
	}
	if err := json.Unmarshal(raw, &f); err != nil {
		return codexAuth{}, fmt.Errorf("sign-in file %s does not parse", path)
	}
	if f.Tokens == nil || f.Tokens.AccessToken == "" || f.Tokens.AccountID == "" {
		return codexAuth{}, fmt.Errorf("sign-in file %s has no ChatGPT tokens", path)
	}
	a := codexAuth{AccessToken: f.Tokens.AccessToken, AccountID: f.Tokens.AccountID}
	if parts := strings.Split(a.AccessToken, "."); len(parts) == 3 {
		if payload, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "=")); err == nil {
			var claims struct {
				Exp int64 `json:"exp"`
			}
			if json.Unmarshal(payload, &claims) == nil && claims.Exp > 0 {
				a.Expires = time.Unix(claims.Exp, 0)
			}
		}
	}
	return a, nil
}

// codexRefusedError is a 401, 403 or 429 from the usage endpoint. It writes a
// Stop (reading.stop-on-refusal).
type codexRefusedError struct{ Status int }

func (e *codexRefusedError) Error() string {
	return fmt.Sprintf("usage endpoint refused the request: HTTP %d", e.Status)
}

// fetchCodexUsage makes the one GET a Reading costs and returns the body.
func fetchCodexUsage(ctx context.Context, client *http.Client, url string, auth codexAuth) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+auth.AccessToken)
	req.Header.Set("chatgpt-account-id", auth.AccountID)
	req.Header.Set("User-Agent", "codex-cli")
	req.Header.Set("Accept", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("usage endpoint: %w", err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	switch resp.StatusCode {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusTooManyRequests:
		return nil, &codexRefusedError{Status: resp.StatusCode}
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("usage endpoint answered HTTP %d", resp.StatusCode)
	}
	if err != nil {
		return nil, fmt.Errorf("usage endpoint: %w", err)
	}
	return body, nil
}

type codexUsageWindow struct {
	UsedPercent       int   `json:"used_percent"`
	LimitWindowSecond int64 `json:"limit_window_seconds"`
	ResetAfterSeconds int64 `json:"reset_after_seconds"`
	ResetAt           int64 `json:"reset_at"`
}

type codexUsagePayload struct {
	PlanType  string `json:"plan_type"`
	RateLimit *struct {
		Allowed         *bool             `json:"allowed"`
		LimitReached    bool              `json:"limit_reached"`
		PrimaryWindow   *codexUsageWindow `json:"primary_window"`
		SecondaryWindow *codexUsageWindow `json:"secondary_window"`
	} `json:"rate_limit"`
	RateLimitReachedType *struct {
		Type string `json:"type"`
	} `json:"rate_limit_reached_type"`
}

// parseCodexUsage turns a usage body into a Reading. Windows are kept in
// whichever slot they come, classified by length; either may be missing, and
// rate_limit may be null. allowed=false, limit_reached or a
// rate_limit_reached_type all mean OpenAI reports a limit reached.
func parseCodexUsage(body []byte, at time.Time, by string) (codexReading, error) {
	var p codexUsagePayload
	if err := json.Unmarshal(body, &p); err != nil {
		return codexReading{}, fmt.Errorf("usage body does not parse: %w", err)
	}
	r := codexReading{At: at.UTC(), By: by, Windows: []codexWindow{}}
	if p.RateLimitReachedType != nil {
		r.LimitReached = true
	}
	if p.RateLimit != nil {
		r.LimitReached = r.LimitReached || p.RateLimit.LimitReached || (p.RateLimit.Allowed != nil && !*p.RateLimit.Allowed)
		for _, w := range []*codexUsageWindow{p.RateLimit.PrimaryWindow, p.RateLimit.SecondaryWindow} {
			if w == nil || w.LimitWindowSecond <= 0 {
				continue
			}
			reset := time.Unix(w.ResetAt, 0).UTC()
			if w.ResetAt <= 0 {
				reset = r.At.Add(time.Duration(w.ResetAfterSeconds) * time.Second)
			}
			r.Windows = append(r.Windows, codexWindow{Seconds: w.LimitWindowSecond, UsedPercent: w.UsedPercent, ResetAt: reset})
		}
	}
	sort.Slice(r.Windows, func(i, j int) bool { return r.Windows[i].Seconds < r.Windows[j].Seconds })
	return r, nil
}
