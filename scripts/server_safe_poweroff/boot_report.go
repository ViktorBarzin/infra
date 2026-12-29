package main

// The boot report's Slack thread (report.*): one thread in #alerts per boot,
// started by the boot's first milestone. Milestones wait in the state's outbox
// until Slack takes them, so a late post keeps its order and its time.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/golang/glog"
)

const outboxMax = 200

type slackAPI interface {
	// post sends text to channel, as a reply when threadTS is set, and
	// returns the channel ID and the message's ts.
	post(channel, threadTS, text string) (string, string, error)
}

// errRefused is a 401, 403 or 429 (or Slack's own words for them). A run
// stops posting or filing at the first one (report.kept-until-posted,
// issue.queue).
var errRefused = errors.New("refused")

type slackClient struct {
	base  string // https://slack.com/api
	token string
	http  *http.Client
}

func (s slackClient) post(channel, threadTS, text string) (string, string, error) {
	msg := map[string]any{"channel": channel, "text": text, "unfurl_links": false, "unfurl_media": false}
	if threadTS != "" {
		msg["thread_ts"] = threadTS
	}
	b, _ := json.Marshal(msg)
	req, err := http.NewRequest(http.MethodPost, s.base+"/chat.postMessage", bytes.NewReader(b))
	if err != nil {
		return "", "", err
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	req.Header.Set("Content-Type", "application/json; charset=utf-8")
	resp, err := s.http.Do(req)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if refusedStatus(resp.StatusCode) {
		return "", "", fmt.Errorf("Slack HTTP %d: %w", resp.StatusCode, errRefused)
	}
	var r struct {
		OK      bool   `json:"ok"`
		Error   string `json:"error"`
		TS      string `json:"ts"`
		Channel string `json:"channel"`
	}
	if err := json.Unmarshal(body, &r); err != nil {
		return "", "", fmt.Errorf("Slack HTTP %d: %v", resp.StatusCode, err)
	}
	if !r.OK {
		switch r.Error {
		case "invalid_auth", "not_authed", "account_inactive", "token_revoked", "token_expired", "no_permission", "missing_scope", "ratelimited":
			return "", "", fmt.Errorf("Slack %s: %w", r.Error, errRefused)
		}
		return "", "", fmt.Errorf("Slack error %s", r.Error)
	}
	return r.Channel, r.TS, nil
}

func refusedStatus(code int) bool {
	return code == http.StatusUnauthorized || code == http.StatusForbidden || code == http.StatusTooManyRequests
}

// flushSlack posts the outbox in order and stops at the first failure, so the
// rest wait for a later run.
func (b *bootRunner) flushSlack(st *bootState) {
	defer func() {
		if n := len(st.Outbox) - outboxMax; n > 0 {
			glog.Warningf("boot: Slack outbox over %d; dropping the %d oldest milestones", outboxMax, n)
			st.Outbox = st.Outbox[n:]
		}
	}()
	if b.slack == nil {
		if len(st.Outbox) > 0 {
			glog.Warningf("boot: no Slack token; %d milestones wait", len(st.Outbox))
		}
		return
	}
	if st.Threads == nil {
		st.Threads = map[string]slackThread{}
	}
	for len(st.Outbox) > 0 {
		p := st.Outbox[0]
		th := st.Threads[p.Report]
		channel := th.Channel
		if channel == "" {
			channel = b.cfg.slackChannel
		}
		chID, ts, err := b.slack.post(channel, th.TS, formatPost(p, th.TS == ""))
		if err != nil {
			if errors.Is(err, errRefused) {
				glog.Errorf("boot: Slack refused a post; stopping for this run, %d milestones wait: %v", len(st.Outbox), err)
			} else {
				glog.Warningf("boot: Slack post failed; %d milestones wait for the next run: %v", len(st.Outbox), err)
			}
			return
		}
		if th.TS == "" {
			st.Threads[p.Report] = slackThread{Channel: chID, TS: ts}
		}
		st.Outbox = st.Outbox[1:]
	}
}

// formatPost puts the milestone's own time first, so one posted late still
// says when it happened. A drill says so in every post (watchdog.drill).
func formatPost(p slackPost, first bool) string {
	at := time.Unix(p.At, 0).Local()
	drill := strings.HasPrefix(p.Report, "drill-")
	body := redact(p.Text) // timeline lines can quote ssh or iDRAC errors
	text := fmt.Sprintf("`%s` %s", at.Format("15:04"), body)
	if drill {
		text = fmt.Sprintf("`%s` drill: %s", at.Format("15:04"), body)
	}
	if !first {
		return text
	}
	head := "R730 boot report"
	if drill {
		head = "R730 boot watchdog DRILL"
	}
	return fmt.Sprintf(":repeat: *%s*, %s (NAS boot watchdog; replies in this thread)\n%s", head, at.Format("Mon 2 Jan 15:04 MST"), text)
}
