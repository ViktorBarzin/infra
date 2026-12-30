package main

// The boot report's Forgejo issues (issue.*). Each heal, "needs a human" and
// app check result waits in boot-issues.json on the watchdog host until Forgejo, which
// runs in the cluster, answers. The same file maps each failure key to its
// issue, so a repeat comments on the open issue.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/golang/glog"
)

const queueMax = 50

type issueItem struct {
	Key            string          `json:"key"`
	Title          string          `json:"title"`
	Drill          bool            `json:"drill,omitempty"`
	At             int64           `json:"at"`
	Text           string          `json:"text"`
	Report         string          `json:"report"`
	Timeline       []timelineEntry `json:"timeline,omitempty"`
	WindowOpenedAt int64           `json:"window_opened_at,omitempty"`
	WindowReason   string          `json:"window_reason,omitempty"`
	Detail         string          `json:"detail,omitempty"` // app issues: pod status and logs
	JournalBoot    string          `json:"journal_boot,omitempty"`
	Journal        string          `json:"journal,omitempty"`
	WaitJournal    string          `json:"wait_journal,omitempty"` // "previous": wait for the host to come back
	WaitBootID     string          `json:"wait_boot_id,omitempty"`
	WaitUntil      int64           `json:"wait_until,omitempty"`
	Body           string          `json:"body,omitempty"`   // redacted; set when ready to file
	Number         int64           `json:"number,omitempty"` // a drill issue filed but not yet closed
}

type issueQueue struct {
	Pending     []issueItem      `json:"pending,omitempty"`
	Known       map[string]int64 `json:"known,omitempty"` // failure key -> issue number
	BrokenLabel int64            `json:"broken_label,omitempty"`
}

func (q *issueQueue) add(it issueItem) {
	q.Pending = append(q.Pending, it)
	if n := len(q.Pending) - queueMax; n > 0 {
		glog.Errorf("boot: issue queue over %d; dropping the %d oldest", queueMax, n)
		q.Pending = q.Pending[n:]
	}
}

func loadIssueQueue(store quietStore) *issueQueue {
	path := store.disk
	q := &issueQueue{}
	b, err := store.load()
	if err == nil {
		err = json.Unmarshal(b, q)
	}
	if err != nil && !os.IsNotExist(err) {
		glog.Errorf("boot: issue queue %s: %v (starting empty)", path, err)
		q = &issueQueue{}
	}
	if q.Known == nil {
		q.Known = map[string]int64{}
	}
	return q
}

// saveIssueQueue writes the queue to disk only when it changed, so the empty
// queue of a routine run writes nothing to disk (quiet_store.go).
func saveIssueQueue(store quietStore, q *issueQueue) {
	b, err := json.MarshalIndent(q, "", "  ")
	if err != nil {
		glog.Errorf("boot: issue queue marshal: %v", err)
		return
	}
	if err := store.save(b, b); err != nil {
		glog.Errorf("boot: issue queue write %s: %v", store.disk, err)
	}
}

type forgejoAPI interface {
	brokenLabel() (int64, error)
	issueOpen(n int64) (bool, error)
	create(title, body string, labels []int64) (int64, error)
	comment(n int64, body string) error
	close(n int64) error
}

// errGone is a 404 or 410: the issue was deleted.
var errGone = errors.New("gone")

// fileIssues files the ready items in order. It stops at the first failure,
// and at the first 401, 403 or 429 it says so (issue.queue).
func (b *bootRunner) fileIssues(q *issueQueue) {
	if b.forgejo == nil {
		if len(q.Pending) > 0 {
			glog.Warningf("boot: no Forgejo token; %d issues wait", len(q.Pending))
		}
		return
	}
	kept := q.Pending[:0]
	var stopErr error
	for _, it := range q.Pending {
		if stopErr != nil || it.Body == "" {
			kept = append(kept, it)
			continue
		}
		if err := b.fileOne(q, &it); err != nil {
			stopErr = err
			kept = append(kept, it)
		}
	}
	q.Pending = kept
	switch {
	case errors.Is(stopErr, errRefused):
		glog.Errorf("boot: Forgejo refused; stopping for this run, %d issues wait: %v", len(q.Pending), stopErr)
	case stopErr != nil:
		glog.Warningf("boot: Forgejo did not take an issue; %d wait for the next run: %v", len(q.Pending), stopErr)
	}
}

func (b *bootRunner) fileOne(q *issueQueue, it *issueItem) error {
	f := b.forgejo
	if it.Drill {
		// issue.drill: no broken label, so no fixer; closed once filed.
		if it.Number == 0 {
			n, err := f.create(it.Title, it.Body, nil)
			if err != nil {
				return err
			}
			it.Number = n
		}
		if err := f.close(it.Number); err != nil {
			return err
		}
		glog.Infof("boot: filed and closed drill issue #%d", it.Number)
		return nil
	}
	if n, ok := q.Known[it.Key]; ok {
		open, err := f.issueOpen(n)
		switch {
		case errors.Is(err, errGone):
			// Deleted by hand: file a new one rather than stall the queue.
			delete(q.Known, it.Key)
		case err != nil:
			return err
		}
		if open { // issue.repeat
			if err := f.comment(n, it.Body); err != nil {
				return err
			}
			glog.Infof("boot: commented on issue #%d (%s)", n, it.Key)
			return nil
		}
	}
	if q.BrokenLabel == 0 {
		id, err := f.brokenLabel()
		if err != nil {
			return err
		}
		q.BrokenLabel = id
	}
	n, err := f.create(it.Title, it.Body, []int64{q.BrokenLabel})
	if err != nil {
		return err
	}
	q.Known[it.Key] = n
	glog.Infof("boot: filed issue #%d (%s)", n, it.Key)
	return nil
}

// renderIssueBody holds what issue.on-heal asks for: the boot timeline, the
// journal excerpt and the iDRAC lifecycle log for the window. The caller
// redacts it.
func renderIssueBody(it issueItem, lifecycle string) string {
	var s strings.Builder
	at := func(t int64) string { return time.Unix(t, 0).Local().Format("2006-01-02 15:04 MST") }
	fmt.Fprintf(&s, "The boot watchdog (`scripts/server_safe_poweroff`, specs/008-host-boot) at %s:\n\n> %s\n\n", at(it.At), it.Text)
	if it.Drill {
		s.WriteString("This is a **drill**. The watchdog closes this issue once filed, and it carries no `broken` label, so no fixer runs.\n\n")
	}
	if it.WindowOpenedAt > 0 {
		fmt.Fprintf(&s, "Boot window opened %s (%s).\n\n", at(it.WindowOpenedAt), it.WindowReason)
	}
	if it.Detail != "" {
		s.WriteString("### Workload\n\n" + it.Detail + "\n")
	}
	s.WriteString("### Boot timeline\n\n")
	for _, e := range it.Timeline {
		fmt.Fprintf(&s, "- `%s` %s\n", time.Unix(e.At, 0).Local().Format("15:04"), e.Text)
	}
	if it.Journal != "" {
		boot := it.JournalBoot
		if boot == "" {
			boot = "failed"
		}
		fmt.Fprintf(&s, "\n### Host journal, %s boot\n\nErrors, failed units and the emergency-mode cause, from `boot-watchdog-pve journal %s`:\n\n```text\n%s\n```\n", boot, boot, strings.TrimRight(it.Journal, "\n"))
	}
	if lifecycle != "" {
		fmt.Fprintf(&s, "\n### iDRAC lifecycle log since the window opened\n\nLogin entries left out.\n\n```text\n%s\n```\n", strings.TrimRight(lifecycle, "\n"))
	}
	return s.String()
}

type forgejoClient struct {
	base  string // https://forgejo.viktorbarzin.me/api/v1
	repo  string // viktor/infra
	token string
	http  *http.Client
}

func (f forgejoClient) do(method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, f.base+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "token "+f.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	resp, err := f.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if refusedStatus(resp.StatusCode) {
		return fmt.Errorf("Forgejo %s %s: HTTP %d: %w", method, path, resp.StatusCode, errRefused)
	}
	// Only Forgejo's own JSON 404 means the issue is gone. Traefik answers a
	// plain-text 404 while Forgejo's pod is not Ready after a boot.
	if (resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusGone) &&
		strings.HasPrefix(resp.Header.Get("Content-Type"), "application/json") {
		return fmt.Errorf("Forgejo %s %s: HTTP %d: %w", method, path, resp.StatusCode, errGone)
	}
	if resp.StatusCode >= 300 {
		return fmt.Errorf("Forgejo %s %s: HTTP %d: %s", method, path, resp.StatusCode, strings.TrimSpace(string(b)))
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

func (f forgejoClient) brokenLabel() (int64, error) {
	var labels []struct {
		ID   int64  `json:"id"`
		Name string `json:"name"`
	}
	if err := f.do(http.MethodGet, "/repos/"+f.repo+"/labels?limit=100", nil, &labels); err != nil {
		return 0, err
	}
	for _, l := range labels {
		if l.Name == "broken" {
			return l.ID, nil
		}
	}
	return 0, fmt.Errorf("Forgejo: %s has no label named broken", f.repo)
}

func (f forgejoClient) issueOpen(n int64) (bool, error) {
	var is struct {
		State string `json:"state"`
	}
	err := f.do(http.MethodGet, fmt.Sprintf("/repos/%s/issues/%d", f.repo, n), nil, &is)
	return is.State == "open", err
}

func (f forgejoClient) create(title, body string, labels []int64) (int64, error) {
	var is struct {
		Number int64 `json:"number"`
	}
	in := map[string]any{"title": title, "body": body}
	if len(labels) > 0 {
		in["labels"] = labels
	}
	err := f.do(http.MethodPost, "/repos/"+f.repo+"/issues", in, &is)
	return is.Number, err
}

func (f forgejoClient) comment(n int64, body string) error {
	return f.do(http.MethodPost, fmt.Sprintf("/repos/%s/issues/%d/comments", f.repo, n), map[string]string{"body": body}, nil)
}

func (f forgejoClient) close(n int64) error {
	return f.do(http.MethodPatch, fmt.Sprintf("/repos/%s/issues/%d", f.repo, n), map[string]string{"state": "closed"}, nil)
}
