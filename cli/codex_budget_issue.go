package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// A Stop files one issue on Forgejo viktor/infra with the label "broken", the
// same route as the file-issue skill: the token is the Forgejo line of the
// caller's ~/.git-credentials.

const codexForgejoAPI = "https://forgejo.viktorbarzin.me/api/v1"

func codexForgejoToken(credPath string) (string, error) {
	f, err := os.Open(credPath)
	if err != nil {
		return "", fmt.Errorf("git credentials: %w", err)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if !strings.Contains(line, "forgejo") {
			continue
		}
		u, err := url.Parse(line)
		if err != nil || u.User == nil {
			continue
		}
		if pw, ok := u.User.Password(); ok && pw != "" {
			return pw, nil
		}
	}
	return "", fmt.Errorf("no Forgejo token in %s", credPath)
}

type codexIssueRequest struct {
	Title  string  `json:"title"`
	Body   string  `json:"body"`
	Labels []int64 `json:"labels"`
}

func codexForgejoDo(client *http.Client, method, url, token string, body io.Reader) ([]byte, error) {
	req, err := http.NewRequest(method, url, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "token "+token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode/100 != 2 {
		return nil, fmt.Errorf("forgejo %s %s: HTTP %d", method, url, resp.StatusCode)
	}
	return raw, nil
}

// codexStopAdvice is the step before --clear-stop for a refusal status. The
// budget sends no request with an expired sign-in, so a 401 or 403 means
// OpenAI no longer accepts a sign-in that had not yet expired.
func codexStopAdvice(status int) string {
	if status == http.StatusTooManyRequests {
		return "HTTP 429 means OpenAI is limiting requests. Do not clear the Stop at once: " +
			"wait at least an hour after the time above, or the next Reading gets 429 again."
	}
	return fmt.Sprintf("HTTP %d means OpenAI refused a sign-in that was still in date, so it was revoked or replaced. "+
		"Check it: `jq -r .last_refresh /opt/codex-shared/auth.json` prints when Codex last renewed it. "+
		"If the sign-in is no longer valid, the account needs a new sign-in, and that needs the Owner. "+
		"Clearing the Stop before that only makes the next Reading fail the same way.", status)
}

// fileCodexStopIssue files the issue for stop and returns its number.
func fileCodexStopIssue(client *http.Client, api, token string, stop codexStop) (int, error) {
	raw, err := codexForgejoDo(client, http.MethodGet, api+"/repos/viktor/infra/labels?limit=100", token, nil)
	if err != nil {
		return 0, err
	}
	var labels []struct {
		ID   int64  `json:"id"`
		Name string `json:"name"`
	}
	if err := json.Unmarshal(raw, &labels); err != nil {
		return 0, fmt.Errorf("forgejo labels: %w", err)
	}
	var broken int64
	for _, l := range labels {
		if l.Name == "broken" {
			broken = l.ID
		}
	}
	if broken == 0 {
		return 0, fmt.Errorf("viktor/infra has no label named broken")
	}
	at := stop.At.UTC().Format(time.RFC3339)
	req := codexIssueRequest{
		Title: fmt.Sprintf("Codex budget: usage readings stopped after HTTP %d", stop.Status),
		Body: fmt.Sprintf("The Codex budget reader got HTTP %d from the usage endpoint at %s, while running as %s.\n\n"+
			"Readings are stopped, so the gate refuses every Borrower prompt. The Owner is not affected.\n\n"+
			"%s\n\n"+
			"Then clear the Stop as an admin and take a Reading:\n\n"+
			"    homelab codex budget --clear-stop\n"+
			"    sudo systemctl start codex-budget-read\n\n"+
			"Check that `homelab codex budget` shows a fresh Reading, then close this issue. "+
			"Runbook: docs/architecture/codex-budget.md, \"After a Stop\". Spec: specs/001-codex-budget (reading.stop-on-refusal).\n",
			stop.Status, at, stop.By, codexStopAdvice(stop.Status)),
		Labels: []int64{broken},
	}
	body, err := json.Marshal(req)
	if err != nil {
		return 0, err
	}
	raw, err = codexForgejoDo(client, http.MethodPost, api+"/repos/viktor/infra/issues", token, bytes.NewReader(body))
	if err != nil {
		return 0, err
	}
	var issue struct {
		Number int `json:"number"`
	}
	if err := json.Unmarshal(raw, &issue); err != nil || issue.Number == 0 {
		return 0, fmt.Errorf("forgejo issue answer has no number")
	}
	return issue.Number, nil
}
