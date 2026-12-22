package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

// Viktor's iPhone forwards every incoming text to the ntfy topic "sms" through
// a Shortcuts automation (docs/architecture/sms-forward.md). ntfy keeps 12h of
// messages in Postgres, so a code that lands before the agent asks is still
// there. The reader token can only read that topic.
const (
	smsVaultPath = "secret/sms-forward"
	smsTopicURL  = "https://ntfy.viktorbarzin.me/sms/json"
)

func smsCommands() []Command {
	return []Command{
		{Path: []string{"sms", "recent"}, Tier: TierRead,
			Summary: "texts forwarded from Viktor's iPhone [--since 1h], newest last, with the code each holds", Run: smsRecent},
		{Path: []string{"sms", "wait"}, Tier: TierRead,
			Summary: "block until a text with a code arrives [--from <sender>] [--timeout 3m] [--lookback 2m]; prints the code", Run: smsWait},
	}
}

type smsMessage struct {
	Time   time.Time
	Sender string
	Body   string
	Code   string
}

var (
	smsCodeSplit = regexp.MustCompile(`\b(\d{3})[- ](\d{3})\b`)
	smsCodeWhole = regexp.MustCompile(`\b\d{4,8}\b`)
)

// extractSMSCode returns the one-time code in a text, or "" when it has none.
// A split code ("123-456") wins over a plain digit run so that the halves are
// not read as two short numbers.
func extractSMSCode(body string) string {
	if m := smsCodeSplit.FindStringSubmatch(body); m != nil {
		return m[1] + m[2]
	}
	return smsCodeWhole.FindString(body)
}

func parseSMSStream(r io.Reader) ([]smsMessage, error) {
	var out []smsMessage
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		var ev struct {
			Event   string `json:"event"`
			Time    int64  `json:"time"`
			Title   string `json:"title"`
			Message string `json:"message"`
		}
		if err := json.Unmarshal(sc.Bytes(), &ev); err != nil {
			return nil, fmt.Errorf("ntfy sent a line that is not JSON: %w", err)
		}
		if ev.Event != "message" {
			continue
		}
		out = append(out, smsMessage{
			Time:   time.Unix(ev.Time, 0),
			Sender: ev.Title,
			Body:   ev.Message,
			Code:   extractSMSCode(ev.Message),
		})
	}
	return out, sc.Err()
}

// pickSMS returns the newest text at or after start that holds a code and
// whose sender or body contains from (case-insensitive; "" matches any). The
// body counts too because most code texts name the site, and the sender field
// depends on what the phone's automation hands over.
func pickSMS(msgs []smsMessage, start time.Time, from string) (smsMessage, bool) {
	from = strings.ToLower(from)
	for i := len(msgs) - 1; i >= 0; i-- {
		m := msgs[i]
		if m.Time.Before(start) {
			break
		}
		if m.Code != "" && strings.Contains(strings.ToLower(m.Sender+" "+m.Body), from) {
			return m, true
		}
	}
	return smsMessage{}, false
}

func smsFetch(token string, since time.Duration) ([]smsMessage, error) {
	secs := int(since.Seconds())
	if secs < 1 {
		secs = 1
	}
	req, err := http.NewRequest(http.MethodGet, fmt.Sprintf("%s?poll=1&since=%ds", smsTopicURL, secs), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := (&http.Client{Timeout: 20 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ntfy answered HTTP %d for topic sms", resp.StatusCode)
	}
	return parseSMSStream(resp.Body)
}

func smsToken() (string, error) {
	out, err := exec.Command("vault", vaultKVGetFieldArgs(smsVaultPath, "reader_token")...).Output()
	if err != nil {
		return "", fmt.Errorf("read %s#reader_token (vault login -method=oidc?): %w", smsVaultPath, err)
	}
	return strings.TrimSpace(string(out)), nil
}

func printSMS(m smsMessage) {
	code := m.Code
	if code == "" {
		code = "-"
	}
	fmt.Printf("%s  %-8s  %s: %s\n", m.Time.Local().Format("15:04:05"), code, m.Sender, strings.ReplaceAll(m.Body, "\n", " "))
}

func smsRecent(args []string) error {
	fs := flag.NewFlagSet("sms recent", flag.ContinueOnError)
	since := fs.Duration("since", time.Hour, "how far back to look (ntfy keeps 12h)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	token, err := smsToken()
	if err != nil {
		return err
	}
	msgs, err := smsFetch(token, *since)
	if err != nil {
		return err
	}
	if len(msgs) == 0 {
		fmt.Printf("no texts in the last %s\n", *since)
	}
	for _, m := range msgs {
		printSMS(m)
	}
	return nil
}

func smsWait(args []string) error {
	fs := flag.NewFlagSet("sms wait", flag.ContinueOnError)
	from := fs.String("from", "", "only texts whose sender or text contains this (case-insensitive)")
	timeout := fs.Duration("timeout", 3*time.Minute, "give up after this long")
	lookback := fs.Duration("lookback", 2*time.Minute, "also accept a text that arrived this long before the call")
	if err := fs.Parse(args); err != nil {
		return err
	}
	token, err := smsToken()
	if err != nil {
		return err
	}
	start := time.Now().Add(-*lookback)
	deadline := time.Now().Add(*timeout)
	for {
		msgs, err := smsFetch(token, time.Since(start)+5*time.Second)
		if err != nil {
			return err
		}
		if m, ok := pickSMS(msgs, start, *from); ok {
			fmt.Println(m.Code)
			fmt.Printf("from %s at %s: %s\n", m.Sender, m.Time.Local().Format("15:04:05"), strings.ReplaceAll(m.Body, "\n", " "))
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("no text with a code arrived within %s (homelab sms recent shows what did)", *timeout)
		}
		time.Sleep(3 * time.Second)
	}
}
