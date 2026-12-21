package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"image/color"
	"image/png"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"
)

// `homelab message read|send|contacts|link --via viber` talks to one Viber
// Desktop pod per account through `kubectl exec ... viber-helper`, with the
// caller's own kubeconfig. Spec: specs/003-viber/spec.md; the fixed seam with
// the pod is specs/003-viber/contracts/pod-helper.md. The pod sleeps at 0
// replicas; every verb wakes it first (sleep.wake-on-call).

// viberAccount is one entry of the account map (access.one-pod-per-account).
type viberAccount struct {
	namespace   string
	statefulSet string
	pod         string
	tz          string
}

// viberAccounts maps an OS user to the one Viber pod it may use
// (access.own-account-only). A new account is one new entry.
var viberAccounts = map[string]viberAccount{
	"wizard": {namespace: "viber", statefulSet: "viber-viktor", pod: "viber-viktor-0", tz: "Europe/London"},
}

func viberAccountFor(osUser string) (viberAccount, error) {
	a, ok := viberAccounts[osUser]
	if !ok {
		return viberAccount{}, fmt.Errorf("no Viber account for %s", osUser)
	}
	return a, nil
}

const (
	viberContainer    = "viber"
	viberPoll         = 3 * time.Second
	viberWakeLimit    = 90 * time.Second // from the scale (sleep.wake-on-call)
	viberStartLimit   = 60 * time.Second // a running pod still reporting "starting"
	viberSettle       = 5 * time.Second  // newest event unchanged this long
	viberLinkLimit    = 10 * time.Minute // link.wait-limit
	viberLinkSettle   = 2 * time.Minute  // no_qr after a shown code before link gives up
	viberMaxLimit     = 500
	viberNotLinkedMsg = "Viber is not linked; run homelab message link --via viber"
	viberStoreMsg     = "cannot open the Viber message store"
	viberLoggedOutMsg = "Viber is logged out on this device (removed from the phone); run homelab message link --via viber"
)

// viberRunner runs kubectl with args and returns its stdout, also when it
// fails: the helper prints its error object on stdout and exits 1.
type viberRunner interface {
	Run(stdin []byte, args ...string) ([]byte, error)
}

type kubectlViberRunner struct{}

func (kubectlViberRunner) Run(stdin []byte, args ...string) ([]byte, error) {
	cmd := exec.Command("kubectl", args...)
	if stdin != nil {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if msg := strings.TrimSpace(stderr.String()); msg != "" {
			err = fmt.Errorf("%w: %s", err, msg)
		}
	}
	return out, err
}

// viberClient is one caller's handle on their account's pod.
type viberClient struct {
	acct    viberAccount
	run     viberRunner
	stdout  io.Writer
	stderr  io.Writer
	now     func() time.Time
	sleep   func(time.Duration)
	dataDir string
}

// newViberClient builds the client for the calling OS user. Tests replace it.
var newViberClient = func() (*viberClient, error) {
	u, err := user.Current()
	if err != nil {
		return nil, fmt.Errorf("cannot tell the calling user: %w", err)
	}
	acct, err := viberAccountFor(u.Username)
	if err != nil {
		return nil, err
	}
	return &viberClient{
		acct:    acct,
		run:     kubectlViberRunner{},
		stdout:  os.Stdout,
		stderr:  os.Stderr,
		now:     time.Now,
		sleep:   time.Sleep,
		dataDir: viberDataDir(),
	}, nil
}

func viberDataDir() string {
	if v := os.Getenv("XDG_DATA_HOME"); v != "" {
		return filepath.Join(v, "homelab", "viber")
	}
	if h, err := os.UserHomeDir(); err == nil {
		return filepath.Join(h, ".local", "share", "homelab", "viber")
	}
	return filepath.Join(".local", "share", "homelab", "viber")
}

// viberCheckLimit enforces read.last-n-oldest-first's 1..500.
func viberCheckLimit(n int) error {
	if n < 1 || n > viberMaxLimit {
		return errors.New("--limit must be 1..500")
	}
	return nil
}

// --- pod helper -------------------------------------------------------------

// viberHelperError is the helper's one-line error object.
type viberHelperError struct {
	Code       string   `json:"error"`
	Message    string   `json:"message"`
	Candidates []string `json:"candidates"`
	Open       string   `json:"open"`
}

func (e *viberHelperError) Error() string {
	return "viber-helper: " + e.Code + ": " + e.Message
}

func (c *viberClient) kubectl(stdin []byte, args ...string) ([]byte, error) {
	return c.run.Run(stdin, kubectlBase(c.acct.namespace, args...)...)
}

// helper runs `viber-helper <sub...>` in the account's pod. A failure that
// carries the helper's error object comes back as *viberHelperError.
func (c *viberClient) helper(stdin []byte, sub ...string) ([]byte, error) {
	args := []string{"exec"}
	if stdin != nil {
		args = append(args, "-i")
	}
	args = append(args, c.acct.pod, "-c", viberContainer, "--", "viber-helper")
	out, err := c.kubectl(stdin, append(args, sub...)...)
	if err == nil {
		return out, nil
	}
	line, _, _ := bytes.Cut(bytes.TrimSpace(out), []byte("\n"))
	var he viberHelperError
	if json.Unmarshal(line, &he) == nil && he.Code != "" {
		return out, &he
	}
	return out, fmt.Errorf("viber-helper %s in %s/%s: %w", sub[0], c.acct.namespace, c.acct.pod, err)
}

// viberCommonError turns the helper's shared error codes into the contract's
// messages; other errors pass through.
func viberCommonError(err error) error {
	var he *viberHelperError
	if !errors.As(err, &he) {
		return err
	}
	switch he.Code {
	case "starting":
		return errors.New("Viber is starting")
	case "not_linked":
		return errors.New(viberNotLinkedMsg)
	case "logged_out":
		return errors.New(viberLoggedOutMsg)
	case "store_unavailable":
		// The helper's message names the cause (a full /run/viber, a store
		// that kept changing); keep it.
		if strings.HasPrefix(he.Message, viberStoreMsg+": ") {
			return errors.New(he.Message)
		}
		return errors.New(viberStoreMsg)
	}
	return err
}

// viberLines decodes the helper's JSON-lines output.
func viberLines[T any](out []byte) ([]T, error) {
	var items []T
	sc := bufio.NewScanner(bytes.NewReader(out))
	sc.Buffer(make([]byte, 0, 1<<20), 16<<20)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var v T
		if err := json.Unmarshal(line, &v); err != nil {
			return nil, fmt.Errorf("viber-helper printed a line that is not JSON: %w", err)
		}
		items = append(items, v)
	}
	return items, sc.Err()
}

func viberOne[T any](out []byte) (T, error) {
	var zero T
	items, err := viberLines[T](out)
	if err != nil {
		return zero, err
	}
	if len(items) != 1 {
		return zero, fmt.Errorf("viber-helper printed %d objects, want 1", len(items))
	}
	return items[0], nil
}

type viberStatus struct {
	State       string `json:"state"`
	QR          string `json:"qr"`
	QRUTF8      string `json:"qr_utf8"`
	NewestEvent int64  `json:"newest_event"`
}

func (c *viberClient) status() (viberStatus, error) {
	out, err := c.helper(nil, "status")
	if err != nil {
		return viberStatus{}, viberCommonError(err)
	}
	return viberOne[viberStatus](out)
}

// --- wake -------------------------------------------------------------------

type viberWaitMode int

const (
	viberWaitSettled     viberWaitMode = iota // read, send, contacts
	viberWaitNotStarting                      // link
)

// ensureAwake wakes a sleeping pod and waits for Viber (sleep.wake-on-call).
// In viberWaitSettled mode it returns once Viber is linked and, after a wake,
// its newest event held still for 5 s; any other state is an error. In
// viberWaitNotStarting mode it returns the first state that is not starting.
func (c *viberClient) ensureAwake(mode viberWaitMode) (viberStatus, error) {
	out, err := c.kubectl(nil, "get", "statefulset", c.acct.statefulSet, "-o", "jsonpath={.spec.replicas}")
	if err != nil {
		return viberStatus{}, fmt.Errorf("cannot read StatefulSet %s/%s: %w", c.acct.namespace, c.acct.statefulSet, err)
	}
	woke := strings.TrimSpace(string(out)) == "0"
	deadline := c.now().Add(viberStartLimit)
	if woke {
		fmt.Fprintln(c.stderr, "waking Viber")
		if _, err := c.kubectl(nil, "scale", "statefulset", c.acct.statefulSet, "--replicas=1"); err != nil {
			return viberStatus{}, fmt.Errorf("cannot wake Viber: %w", err)
		}
		deadline = c.now().Add(viberWakeLimit)
	}
	starting := errors.New("Viber is starting")

	for {
		out, err := c.kubectl(nil, "get", "pod", c.acct.pod, "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`)
		if err == nil && strings.TrimSpace(string(out)) == "True" {
			break
		}
		if err != nil && !strings.Contains(err.Error(), "NotFound") {
			return viberStatus{}, fmt.Errorf("cannot read pod %s/%s: %w", c.acct.namespace, c.acct.pod, err)
		}
		if !c.now().Before(deadline) {
			return viberStatus{}, starting
		}
		c.sleep(viberPoll)
	}

	var lastEvent int64
	var lastChange time.Time
	seen := false
	for {
		st, err := c.status()
		if err != nil {
			return viberStatus{}, err
		}
		switch {
		case st.State == "starting":
		case mode == viberWaitNotStarting:
			return st, nil
		case st.State == "linked":
			if !woke {
				return st, nil
			}
			if !seen || st.NewestEvent != lastEvent {
				seen, lastEvent, lastChange = true, st.NewestEvent, c.now()
			} else if c.now().Sub(lastChange) >= viberSettle {
				return st, nil
			}
		case st.State == "logged_out":
			return st, errors.New(viberLoggedOutMsg)
		case st.State == "qr" || st.State == "no_qr":
			return st, errors.New(viberNotLinkedMsg)
		default:
			return st, fmt.Errorf("Viber reports an unknown state %q", st.State)
		}
		if !c.now().Before(deadline) {
			return viberStatus{}, starting
		}
		c.sleep(viberPoll)
	}
}

// --- chats ------------------------------------------------------------------

type viberChat struct {
	ID   int64  `json:"chat_id"`
	Name string `json:"name"`
	Last int64  `json:"last"`
}

func viberNameList(names []string) string {
	return "\n  " + strings.Join(names, "\n  ")
}

func (c *viberClient) resolve(name string, exact bool) (viberChat, error) {
	sub := []string{"resolve", "--name", name}
	if exact {
		sub = append(sub, "--exact")
	}
	out, err := c.helper(nil, sub...)
	if err != nil {
		var he *viberHelperError
		if errors.As(err, &he) {
			switch {
			case he.Code == "ambiguous":
				return viberChat{}, fmt.Errorf("%q matches several chats:%s", name, viberNameList(he.Candidates))
			case he.Code == "no_chat" && exact:
				// The helper picks the close matches (partial matches, else every chat).
				if len(he.Candidates) == 0 {
					return viberChat{}, fmt.Errorf("no chat named exactly %q; close matches: none (homelab message contacts --via viber lists the chats)", name)
				}
				return viberChat{}, fmt.Errorf("no chat named exactly %q; close matches:%s", name, viberNameList(he.Candidates))
			case he.Code == "no_chat":
				return viberChat{}, fmt.Errorf("no Viber chat named %q; chats:%s", name, viberNameList(he.Candidates))
			}
		}
		return viberChat{}, viberCommonError(err)
	}
	return viberOne[viberChat](out)
}

// contacts prints the chat names, newest activity first (contacts.lists-chats).
func (c *viberClient) contacts(search string) error {
	if _, err := c.ensureAwake(viberWaitSettled); err != nil {
		return err
	}
	sub := []string{"chats"}
	if search != "" {
		sub = append(sub, "--search", search)
	}
	out, err := c.helper(nil, sub...)
	if err != nil {
		return viberCommonError(err)
	}
	chats, err := viberLines[viberChat](out)
	if err != nil {
		return err
	}
	for _, ch := range chats {
		fmt.Fprintln(c.stdout, ch.Name)
	}
	return nil
}

// --- read -------------------------------------------------------------------

type viberMedia struct {
	Kind       string `json:"kind"`
	Downloaded bool   `json:"downloaded"`
	Name       string `json:"name"`
	Ext        string `json:"ext"`
	Duration   int64  `json:"duration"` // seconds
}

type viberMessage struct {
	ID        int64       `json:"id"`
	TS        int64       `json:"ts"`
	Sender    string      `json:"sender"`
	Dir       string      `json:"dir"`
	Kind      string      `json:"kind"`
	Text      string      `json:"text"`
	Forwarded bool        `json:"forwarded"`
	Media     *viberMedia `json:"media"`
}

// read prints the last limit messages of the chat named to, oldest first
// (read.last-n-oldest-first, read.line-format). It runs only read-only helper
// subcommands (read.no-writes).
func (c *viberClient) read(to string, limit int) error {
	loc, err := time.LoadLocation(c.acct.tz)
	if err != nil {
		return fmt.Errorf("time zone %s: %w", c.acct.tz, err)
	}
	if _, err := c.ensureAwake(viberWaitSettled); err != nil {
		return err
	}
	chat, err := c.resolve(to, false)
	if err != nil {
		return err
	}
	out, err := c.helper(nil, "read", "--chat-id", strconv.FormatInt(chat.ID, 10), "--limit", strconv.Itoa(limit))
	if err != nil {
		return viberCommonError(err)
	}
	msgs, err := viberLines[viberMessage](out)
	if err != nil {
		return err
	}
	chatDir := filepath.Join(c.dataDir, viberChatDirName(chat.Name))
	for _, m := range msgs {
		media := ""
		if m.Media != nil && m.Kind != "deleted" {
			media = c.mediaToken(m, chatDir)
		}
		fmt.Fprintln(c.stdout, formatViberLine(m, media, loc))
	}
	return nil
}

// formatViberLine is one read line: local time, sender, forwarded mark, body
// (read.line-format, read.forwarded-mark, read.deleted). media is the
// already-resolved media token, or "".
func formatViberLine(m viberMessage, media string, loc *time.Location) string {
	var body string
	switch {
	case m.Kind == "deleted":
		body = "[deleted]"
	case media != "":
		body = strings.TrimSpace(media + " " + m.Text)
	case m.Kind == "text" || m.Kind == "link":
		body = m.Text
	case strings.HasPrefix(m.Kind, "type"):
		body = strings.TrimSpace("[type " + strings.TrimPrefix(m.Kind, "type") + "] " + m.Text)
	default:
		body = strings.TrimSpace("[" + m.Kind + "] " + m.Text)
	}
	who := viberSenderLabel(m)
	if m.Forwarded {
		who += " [fwd]"
	}
	ts := time.UnixMilli(m.TS).In(loc).Format("2006-01-02 15:04")
	return ts + "  " + who + ": " + strings.ReplaceAll(viberLineBreaks.Replace(body), "\n", "\n    ")
}

// viberLineBreaks turns every line break a terminal or a model may honour
// into "\n", so formatViberLine indents them all (read.line-format).
var viberLineBreaks = strings.NewReplacer("\r\n", "\n", "\r", "\n", "\u2028", "\n", "\u2029", "\n", "\u0085", "\n", "\v", "\n", "\f", "\n")

// viberSenderLabel is the sender column of a read line (read.line-format).
// Only the owner's own messages print a bare "me". A remote sender picks
// their own name, so it is flattened to one line and quoted whenever it
// could pass for "me", a lookalike of it, or a forward mark; read output
// goes to a Claude session that must not mistake a stranger's line for the
// owner's.
func viberSenderLabel(m viberMessage) string {
	if m.Dir == "out" {
		return "me"
	}
	var b strings.Builder
	for _, r := range m.Sender {
		switch {
		case unicode.IsSpace(r):
			b.WriteRune(' ')
		case unicode.In(r, unicode.Cc, unicode.Cf):
		default:
			b.WriteRune(r)
		}
	}
	name := strings.Join(strings.Fields(b.String()), " ")
	if viberNameNeedsQuotes(name) {
		return strconv.Quote(name)
	}
	return name
}

// viberBlankLetters are letters that draw as nothing.
const viberBlankLetters = "\u115f\u1160\u3164\uffa0\u2800"

// viberNameNeedsQuotes: a first word of at most two visible characters
// catches "me" in any case or script lookalike; marks the read format uses
// and characters that draw as blank are quoted too.
func viberNameNeedsQuotes(name string) bool {
	if name == "" || strings.ContainsAny(name, `:"[]\`+viberBlankLetters) {
		return true
	}
	first, _, _ := strings.Cut(name, " ")
	visible := 0
	for _, r := range first {
		if !unicode.In(r, unicode.Mn, unicode.Me) {
			visible++
		}
	}
	return visible <= 2
}

func viberMediaLabel(md viberMedia) string {
	if md.Kind == "voice" {
		return fmt.Sprintf("voice %d:%02d", md.Duration/60, md.Duration%60)
	}
	return md.Kind
}

// mediaToken copies a message's media file out of the pod once and returns
// "[kind] <path>", or "[kind not downloaded]" (read.media-saved,
// read.media-missing). A failed copy keeps the read going.
//
// Event IDs are rowids of one viber.db and start again when the store is
// recreated, so the copy carries the message time as its mtime and an
// existing file is reused only when its mtime matches.
func (c *viberClient) mediaToken(m viberMessage, chatDir string) string {
	label := viberMediaLabel(*m.Media)
	if !m.Media.Downloaded {
		return "[" + label + " not downloaded]"
	}
	dst := filepath.Join(chatDir, strconv.FormatInt(m.ID, 10)+"."+viberExt(m.Media.Ext))
	sent := time.UnixMilli(m.TS)
	if st, err := os.Stat(dst); err == nil && st.ModTime().UnixMilli() == m.TS {
		return "[" + label + "] " + dst
	}
	data, err := c.helper(nil, "media", "--event-id", strconv.FormatInt(m.ID, 10))
	if err != nil {
		var he *viberHelperError
		if errors.As(err, &he) && he.Code == "not_downloaded" {
			return "[" + label + " not downloaded]"
		}
		return "[" + label + " not saved: " + viberCommonError(err).Error() + "]"
	}
	if err := viberWritePrivate(c.dataDir, chatDir, dst, data); err != nil {
		return "[" + label + " not saved: " + err.Error() + "]"
	}
	if err := os.Chtimes(dst, sent, sent); err != nil {
		return "[" + label + " not saved: " + err.Error() + "]"
	}
	return "[" + label + "] " + dst
}

// viberWritePrivate writes data to dst through a temp file, mode 600, with
// every folder from base down to dir at mode 700.
func viberWritePrivate(base, dir, dst string, data []byte) error {
	if rel, err := filepath.Rel(base, dir); err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return fmt.Errorf("%s is outside %s", dir, base)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	for d := dir; ; d = filepath.Dir(d) {
		if err := os.Chmod(d, 0o700); err != nil {
			return err
		}
		if d == base || d == filepath.Dir(d) {
			break
		}
	}
	tmp := dst + ".part"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}

// viberExt keeps letters and digits of the helper's extension.
func viberExt(ext string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(ext) {
		if r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "bin"
	}
	return b.String()
}

// viberChatDirName keeps the chat's name as its folder name, minus anything
// that would leave the Viber folder or hide the folder.
func viberChatDirName(name string) string {
	name = strings.TrimSpace(name)
	if name == "" || name == "." || name == ".." {
		return "chat"
	}
	name = strings.Map(func(r rune) rune {
		if r == '/' || r == '\\' || unicode.IsControl(r) {
			return '_'
		}
		return r
	}, name)
	if strings.HasPrefix(name, ".") {
		name = "_" + name[1:]
	}
	return name
}

// --- send -------------------------------------------------------------------

// resolveForSend wakes the pod and resolves to as one exact chat name
// (send.exact-chat).
func (c *viberClient) resolveForSend(to string) (viberChat, error) {
	if _, err := c.ensureAwake(viberWaitSettled); err != nil {
		return viberChat{}, err
	}
	return c.resolve(to, true)
}

// send hands the text to the pod, which checks the open chat, types, and
// waits for the outgoing event in the store (send.checks-open-chat,
// send.confirmed-in-store, send.text-only).
func (c *viberClient) send(chat viberChat, text string) error {
	in, err := json.Marshal(struct {
		ChatID int64  `json:"chat_id"`
		Text   string `json:"text"`
	}{chat.ID, text})
	if err != nil {
		return err
	}
	out, err := c.helper(in, "send")
	if err != nil {
		var he *viberHelperError
		if errors.As(err, &he) {
			switch he.Code {
			case "wrong_chat":
				// The helper also uses wrong_chat for a left-over draft, a
				// missing window or a failed keystroke; its message says which.
				if he.Message != "" {
					return fmt.Errorf("wrong chat open in Viber (%q); nothing typed; viber-helper: %s", he.Open, he.Message)
				}
				return fmt.Errorf("wrong chat open in Viber (%q); nothing typed", he.Open)
			case "not_confirmed":
				// Enter may have been pressed: a retry could send it twice.
				return errors.New("not confirmed within 30 s; it may still have been sent: read the chat before sending again")
			}
		}
		return viberCommonError(err)
	}
	res, err := viberOne[struct {
		Result string `json:"result"`
	}](out)
	if err != nil {
		return err
	}
	if res.Result != "sent" {
		return fmt.Errorf("viber-helper send answered %q", res.Result)
	}
	return nil
}

// --- link -------------------------------------------------------------------

// link shows the pod's login QR code until the account links
// (link.shows-qr, link.follows-qr-change, link.reports-linked,
// link.wait-limit). It never presses anything in Viber: with no QR code on
// screen it saves a screenshot and stops (link.no-auto-refresh). After a code
// has been shown, no_qr is also the state between a scan and Viber writing
// its profile, so link waits viberLinkSettle before it gives up.
func (c *viberClient) link() error {
	st, err := c.ensureAwake(viberWaitNotStarting)
	if err != nil {
		return err
	}
	deadline := c.now().Add(viberLinkLimit)
	first, lastQR, toldLoggedOut := true, "", false
	var lastPNG []byte
	var noQRSince time.Time
	for {
		switch st.State {
		case "linked":
			if first {
				fmt.Fprintln(c.stdout, "already linked")
			} else {
				fmt.Fprintln(c.stdout, "linked")
			}
			return nil
		case "qr":
			if st.QR != lastQR {
				png, err := c.helper(nil, "qr-png")
				if err != nil {
					return viberCommonError(err)
				}
				if err := c.showQR(st.QRUTF8, png); err != nil {
					return err
				}
				lastQR = st.QR
			}
		case "logged_out":
			// The phone removed this device and Viber shows its login code
			// again. status carries no payload in this state, so the code
			// comes from qr-png and a change shows as different PNG bytes.
			if !toldLoggedOut {
				fmt.Fprintln(c.stderr, "Viber is logged out on this device (removed from the phone); scan the new code to link again")
				toldLoggedOut = true
			}
			png, err := c.helper(nil, "qr-png")
			var he *viberHelperError
			switch {
			case errors.As(err, &he) && he.Code == "bad_request":
				// The code left the screen between status and qr-png.
			case err != nil:
				return viberCommonError(err)
			case !bytes.Equal(png, lastPNG):
				text, _ := viberQRText(png)
				if err := c.showQR(text, png); err != nil {
					return err
				}
				lastPNG = png
			}
		case "no_qr":
			shown := lastQR != "" || lastPNG != nil
			if noQRSince.IsZero() {
				noQRSince = c.now()
				if shown {
					fmt.Fprintln(c.stderr, "the code left the screen; waiting for Viber to finish linking")
				}
			}
			if shown && c.now().Sub(noQRSince) < viberLinkSettle {
				break
			}
			png, err := c.helper(nil, "screenshot")
			if err != nil {
				return viberCommonError(err)
			}
			path := filepath.Join(c.dataDir, "screen.png")
			if err := viberWritePrivate(c.dataDir, c.dataDir, path, png); err != nil {
				return err
			}
			return fmt.Errorf("no QR code on screen; screenshot: %s", path)
		}
		if st.State != "no_qr" {
			noQRSince = time.Time{}
		}
		first = false
		if !c.now().Before(deadline) {
			return errors.New("timed out")
		}
		c.sleep(viberPoll)
		if st, err = c.status(); err != nil {
			return err
		}
	}
}

// showQR prints the code as text, when there is text, and saves the PNG to
// qr.png (link.shows-qr).
func (c *viberClient) showQR(text string, png []byte) error {
	if text = strings.TrimRight(text, "\n"); text != "" {
		fmt.Fprintln(c.stdout, text)
	}
	path := filepath.Join(c.dataDir, "qr.png")
	if err := viberWritePrivate(c.dataDir, c.dataDir, path, png); err != nil {
		return err
	}
	fmt.Fprintln(c.stdout, "saved: "+path)
	return nil
}

// viberQRText draws a `qrencode -t PNG` image as UTF-8 half blocks, the way
// `qrencode -t UTF8` does: light modules are blocks, two module rows to a
// text line. The module size comes from the top-left finder square, whose
// top edge is 7 dark modules. ok is false for anything else.
func viberQRText(data []byte) (string, bool) {
	img, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		return "", false
	}
	r := img.Bounds()
	w, h := r.Dx(), r.Dy()
	dark := func(x, y int) bool {
		return color.GrayModel.Convert(img.At(r.Min.X+x, r.Min.Y+y)).(color.Gray).Y < 128
	}
	if w != h || w == 0 {
		return "", false
	}
	d := 0
	for d < w && !dark(d, d) {
		d++
	}
	run := 0
	for d+run < w && dark(d+run, d) {
		run++
	}
	s := run / 7
	if s == 0 || run%7 != 0 || d%s != 0 || w%s != 0 {
		return "", false
	}
	n := w / s
	light := func(mx, my int) bool {
		return my < n && !dark(mx*s+s/2, my*s+s/2)
	}
	lines := make([]string, 0, (n+1)/2)
	for my := 0; my < n; my += 2 {
		var b strings.Builder
		for mx := 0; mx < n; mx++ {
			top, bottom := light(mx, my), light(mx, my+1)
			switch {
			case top && bottom:
				b.WriteString("█")
			case top:
				b.WriteString("▀")
			case bottom:
				b.WriteString("▄")
			default:
				b.WriteString(" ")
			}
		}
		lines = append(lines, b.String())
	}
	return strings.Join(lines, "\n"), true
}

// --- verbs --------------------------------------------------------------------

func messageReadViber(o messageOpts) error {
	if err := viberCheckLimit(o.limit); err != nil {
		fmt.Fprintln(os.Stderr, "homelab: "+err.Error())
		os.Exit(2)
	}
	c, err := newViberClient()
	if err != nil {
		return err
	}
	return c.read(o.to, o.limit)
}

func messageContactsViber(o messageOpts) error {
	c, err := newViberClient()
	if err != nil {
		return err
	}
	return c.contacts(o.search)
}

func messageLink(args []string) error {
	o, err := parseMessageArgs("link", args)
	if err != nil {
		return err
	}
	if o.help {
		fmt.Print(messageHelp())
		return nil
	}
	if err := requireVia("link", o.via); err != nil {
		return err
	}
	c, err := newViberClient()
	if err != nil {
		return err
	}
	return c.link()
}

// prepareViberSend resolves the chat for `message send --via viber` and
// returns its exact name and the transport for the shared send path.
func prepareViberSend(to string) (string, func(text string) error, error) {
	c, err := newViberClient()
	if err != nil {
		return "", nil, err
	}
	chat, err := c.resolveForSend(to)
	if err != nil {
		return "", nil, err
	}
	return chat.Name, func(text string) error { return c.send(chat, text) }, nil
}
