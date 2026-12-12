package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func cbFixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "codex_budget", name))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestCodexBudget_usage_parse(t *testing.T) {
	at := time.Unix(1797069600, 0).UTC()
	t.Run("reading.schedule/both windows", func(t *testing.T) {
		r, err := parseCodexUsage(cbFixture(t, "usage_both_windows.json"), at, "wizard")
		if err != nil {
			t.Fatal(err)
		}
		if len(r.Windows) != 2 || r.LimitReached {
			t.Fatalf("reading %+v", r)
		}
		five, week := r.Windows[0], r.Windows[1]
		if five.Kind() != "5h" || five.UsedPercent != 12 || !five.ResetAt.Equal(time.Unix(1797078600, 0)) {
			t.Fatalf("5h window %+v", five)
		}
		if week.Kind() != "weekly" || week.UsedPercent != 58 || !week.ResetAt.Equal(time.Unix(1797588000, 0)) {
			t.Fatalf("weekly window %+v", week)
		}
		if !r.At.Equal(at) || r.By != "wizard" {
			t.Fatalf("at %v by %q", r.At, r.By)
		}
	})
	t.Run("reading.schedule/weekly only in the primary slot", func(t *testing.T) {
		r, err := parseCodexUsage(cbFixture(t, "usage_weekly_only.json"), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if len(r.Windows) != 1 || r.Windows[0].Kind() != "weekly" || r.Windows[0].UsedPercent != 20 {
			t.Fatalf("windows %+v", r.Windows)
		}
	})
	t.Run("reading.schedule/rate_limit null gives no windows", func(t *testing.T) {
		r, err := parseCodexUsage(cbFixture(t, "usage_rate_limit_null.json"), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if len(r.Windows) != 0 || r.LimitReached {
			t.Fatalf("reading %+v", r)
		}
	})
	t.Run("override.ceiling/limit_reached is recorded", func(t *testing.T) {
		r, err := parseCodexUsage(cbFixture(t, "usage_limit_reached.json"), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if !r.LimitReached {
			t.Fatal("limit_reached not recorded")
		}
	})
	t.Run("override.ceiling/rate_limit_reached_type alone counts as reached", func(t *testing.T) {
		r, err := parseCodexUsage([]byte(`{"plan_type":"plus","rate_limit":null,"rate_limit_reached_type":{"type":"rate_limit_reached"}}`), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if !r.LimitReached {
			t.Fatal("rate_limit_reached_type not treated as a limit reached")
		}
	})
	t.Run("reading.schedule/garbage is an error", func(t *testing.T) {
		if _, err := parseCodexUsage([]byte("<html>"), at, "emo"); err == nil {
			t.Fatal("want an error")
		}
	})
}

func TestCodexBudget_usage_auth(t *testing.T) {
	a, err := loadCodexAuth(filepath.Join("testdata", "codex_budget", "auth.json"))
	if err != nil {
		t.Fatal(err)
	}
	if a.AccountID != "00000000-0000-0000-0000-000000000000" || a.AccessToken == "" {
		t.Fatalf("auth %+v", a.AccountID)
	}
	if !a.Expires.Equal(time.Unix(1893456000, 0)) {
		t.Fatalf("exp %v", a.Expires)
	}
	if _, err := loadCodexAuth(filepath.Join(t.TempDir(), "missing.json")); err == nil {
		t.Fatal("missing auth file gave no error")
	}
}

func TestCodexBudget_usage_fetch(t *testing.T) {
	auth, err := loadCodexAuth(filepath.Join("testdata", "codex_budget", "auth.json"))
	if err != nil {
		t.Fatal(err)
	}
	t.Run("reading.no-sign-in-renewal/one GET with Codex's own headers", func(t *testing.T) {
		hits := 0
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hits++
			if r.Method != http.MethodGet || r.URL.Path != "/backend-api/wham/usage" {
				t.Errorf("%s %s", r.Method, r.URL.Path)
			}
			if r.Header.Get("Authorization") != "Bearer "+auth.AccessToken || r.Header.Get("chatgpt-account-id") != auth.AccountID || r.Header.Get("User-Agent") != "codex-cli" {
				t.Errorf("headers %v", r.Header)
			}
			_, _ = w.Write(cbFixture(t, "usage_both_windows.json"))
		}))
		defer srv.Close()
		body, err := fetchCodexUsage(context.Background(), srv.Client(), srv.URL+"/backend-api/wham/usage", auth)
		if err != nil {
			t.Fatal(err)
		}
		if hits != 1 || len(body) == 0 {
			t.Fatalf("hits %d body %d bytes", hits, len(body))
		}
	})
	for _, tc := range []struct {
		status  int
		fixture string
		refused bool
	}{{401, "error_401.json", true}, {403, "error_401.json", true}, {429, "error_429.json", true}, {500, "error_429.json", false}} {
		t.Run("reading.stop-on-refusal/status "+http.StatusText(tc.status), func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = w.Write(cbFixture(t, tc.fixture))
			}))
			defer srv.Close()
			_, err := fetchCodexUsage(context.Background(), srv.Client(), srv.URL, auth)
			var ref *codexRefusedError
			if errors.As(err, &ref) != tc.refused {
				t.Fatalf("err %v, refused want %v", err, tc.refused)
			}
			if tc.refused && ref.Status != tc.status {
				t.Fatalf("status %d", ref.Status)
			}
			if err == nil {
				t.Fatal("want an error")
			}
		})
	}
}

func TestCodexBudget_usage_unusable(t *testing.T) {
	at := time.Unix(1797069600, 0).UTC()
	t.Run("override.ceiling/allowed false counts as a limit reached", func(t *testing.T) {
		r, err := parseCodexUsage([]byte(`{"plan_type":"plus","rate_limit":{"allowed":false,"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":604800,"reset_after_seconds":60,"reset_at":1797588000},"secondary_window":null},"rate_limit_reached_type":null}`), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if !r.LimitReached {
			t.Fatal("allowed=false not treated as a limit reached")
		}
	})
	t.Run("override.ceiling/a missing allowed field is not a limit", func(t *testing.T) {
		r, err := parseCodexUsage([]byte(`{"plan_type":"plus","rate_limit":{"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":604800,"reset_after_seconds":60,"reset_at":1797588000}}}`), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		if r.LimitReached {
			t.Fatal("a body without allowed was treated as a limit reached")
		}
	})
	t.Run("gate.allowance/rate_limit null stores a Reading the gate refuses on", func(t *testing.T) {
		r, err := parseCodexUsage(cbFixture(t, "usage_rate_limit_null.json"), at, "emo")
		if err != nil {
			t.Fatal(err)
		}
		v := decideCodexBudget(codexHistory{Readings: []codexReading{r}}, at.Add(time.Minute), defaultCodexBudgetConfig())
		if v.Open {
			t.Fatal("a Reading with no usage windows opened the gate")
		}
	})
}
