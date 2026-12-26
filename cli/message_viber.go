package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image/color"
	"image/png"
	"io"
	"mime"
	"mime/multipart"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
)

// `homelab message read|send|contacts|link --via viber` talks to one Viber
// relay per account over HTTP. The relay is a Windows app that drives a linked
// Viber Desktop and exposes a small JSON API (GET /status, /chats, /messages,
// /media/<id>, /link, /link/window.png; POST /send). Every request carries a
// bearer token; the relay keeps only its sha256 and the real token is in Vault.
// Spec: specs/003-viber/spec.md.

// viberAccount is one entry of the account map (access.one-relay-per-account).
type viberAccount struct {
	baseURL   string
	vaultPath string
	tz        string
	onDemand  bool // the Windows user is signed in on demand (host.signin-on-demand)
}

// viberAccounts maps an OS user to the one Viber relay it may use
// (access.own-account-only). A new account is one new entry.
var viberAccounts = map[string]viberAccount{
	"wizard": {baseURL: "http://192.168.1.230:8765", vaultPath: "secret/viber/viktor", tz: "Europe/London"},
	// emo's token sits in his own Vault tree, which his OIDC identity can read.
	"emo": {baseURL: "http://192.168.1.230:8766", vaultPath: "secret/emo/viber", tz: "Europe/Sofia", onDemand: true},
}

func viberAccountFor(osUser string) (viberAccount, error) {
	a, ok := viberAccounts[osUser]
	if !ok {
		return viberAccount{}, fmt.Errorf("no Viber account for %s", osUser)
	}
	return a, nil
}

// Poll cadences and limits. The fake clock in tests makes the sleeps instant,
// so these stay at their production values; they are vars so a test may shrink
// them if it ever needs real time.
var (
	viberWakePoll  = 2 * time.Second  // retry a 202 this often
	viberWakeLimit = 90 * time.Second // give up on a starting Viber after this
	// viberColdWakeLimit replaces it after an on-demand sign-in: the relay's
	// first start captures the store key, 2 to 4 minutes (2026-12-26).
	viberColdWakeLimit = 5 * time.Minute
	viberLinkPoll      = 3 * time.Second  // re-check the link state this often
	viberLinkLimit     = 10 * time.Minute // link.wait-limit
)

// viberConnectTimeout bounds the TCP connect, so a VM or relay that is down is
// reported within 10 s. viberRequestTimeout bounds one whole call: a call can
// legitimately run longer, because the relay copies the store first (16 s to
// list emo's 263 chats) or captures the key on a cold start. A relay that
// accepts but does not answer within it is reported as unreachable. Injected
// per client as reqTimeout.
var (
	viberConnectTimeout = 10 * time.Second
	viberRequestTimeout = 150 * time.Second
)

// viberSendTimeout bounds POST /send, which blocks while the relay settles
// Viber, opens the chat, types and confirms in the store (up to ~55 s).
var viberSendTimeout = 120 * time.Second

const (
	viberMaxLimit     = 500
	viberMaxFileBytes = 200 << 20 // 200 MB
	viberNotLinkedMsg = "Viber is not linked; run homelab message link --via viber"
	viberLoggedOutMsg = "Viber is logged out; run homelab message link --via viber"
	viberStoreMsg     = "cannot open the Viber message store"
	viberStartingMsg  = "Viber is starting"
	viberNoAnswerMsg  = "the Viber app on the VM does not answer"
	viberUnauthMsg    = "the Viber relay rejected the token"
)

// viberToken reads the bearer token from Vault, the way other homelab Vault
// reads do. Tests stub it.
var viberToken = func(vaultPath string) (string, error) {
	out, err := exec.Command("vault", "kv", "get", "-field=token", vaultPath).Output()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(out)), nil
}

// viberQREncode renders a payload string to a QR-code PNG. The relay sends the
// login code as a payload (viber://auth?...), so the CLI draws the code itself;
// qrencode is the same tool the pod backend used. Tests stub it.
var viberQREncode = func(payload string) ([]byte, error) {
	cmd := exec.Command("qrencode", "-t", "PNG", "-s", "8", "-o", "-", payload)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if msg := strings.TrimSpace(stderr.String()); msg != "" {
			return nil, fmt.Errorf("qrencode: %s", msg)
		}
		return nil, fmt.Errorf("qrencode: %w", err)
	}
	return out, nil
}

// viberClient is one caller's handle on their account's relay.
type viberClient struct {
	baseURL    string
	token      string
	http       *http.Client
	tz         string
	stdout     io.Writer
	stderr     io.Writer
	now        func() time.Time
	sleep      func(time.Duration)
	dataDir    string
	reqTimeout time.Duration
	// signin signs the account's Windows user in and returns once the relay
	// listens; nil for an account that is always signed in.
	signin func() error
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
	token, err := viberToken(acct.vaultPath)
	if err != nil {
		return nil, fmt.Errorf("no Viber token for %s", u.Username)
	}
	c := &viberClient{
		baseURL:    acct.baseURL,
		token:      token,
		http:       viberHTTPClient(),
		tz:         acct.tz,
		stdout:     os.Stdout,
		stderr:     os.Stderr,
		now:        time.Now,
		sleep:      time.Sleep,
		dataDir:    viberDataDir(),
		reqTimeout: viberRequestTimeout,
	}
	if acct.onDemand {
		addr := strings.TrimPrefix(acct.baseURL, "http://")
		c.signin = func() error {
			return vm300SignIn(func() bool { return vm300Dial(addr) }, c.stderr, c.now, c.sleep)
		}
	}
	return c, nil
}

// viberHTTPClient is the default client with the connect step bounded by
// viberConnectTimeout.
func viberHTTPClient() *http.Client {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.DialContext = (&net.Dialer{Timeout: viberConnectTimeout, KeepAlive: 30 * time.Second}).DialContext
	return &http.Client{Transport: t}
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

// --- transport --------------------------------------------------------------

// viberResp is one relay response: its status, headers and body bytes.
type viberResp struct {
	status int
	header http.Header
	body   []byte
}

// do runs one relay call, carrying the bearer. It handles the states that may
// answer any call: 202 (Viber starting) is retried every viberWakePoll up to
// viberWakeLimit, printing "waking Viber" once; 401 and 409 become the
// contract's errors. Every other status is handed back for the caller to read.
func (c *viberClient) do(method, path string, body []byte, contentType string) (*viberResp, error) {
	deadline := c.now().Add(viberWakeLimit)
	woke, signedIn := false, false
	for {
		resp, err := c.once(method, path, body, contentType)
		if err != nil && c.signin != nil && !signedIn && errors.Is(err, syscall.ECONNREFUSED) {
			// host.signin-on-demand: nothing listens, so the user is signed out.
			signedIn = true
			if serr := c.signin(); serr != nil {
				return nil, fmt.Errorf("%w; signing in on VM 300 failed: %v", err, serr)
			}
			deadline = c.now().Add(viberColdWakeLimit)
			continue
		}
		if err != nil {
			return nil, err
		}
		if resp.status == http.StatusAccepted {
			if !woke {
				fmt.Fprintln(c.stderr, "waking Viber")
				woke = true
			}
			if !c.now().Before(deadline) {
				return nil, errors.New(viberStartingMsg)
			}
			c.sleep(viberWakePoll)
			continue
		}
		switch resp.status {
		case http.StatusUnauthorized:
			return nil, errors.New(viberUnauthMsg)
		case http.StatusConflict:
			return nil, viberConflictError(resp.body)
		}
		return resp, nil
	}
}

// once runs a single HTTP round-trip, bounded by reqTimeout.
func (c *viberClient) once(method, path string, body []byte, contentType string) (*viberResp, error) {
	timeout := c.reqTimeout
	if timeout <= 0 {
		timeout = viberRequestTimeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	var r io.Reader
	if body != nil {
		r = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, r)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		if viberIsTimeout(err) {
			return nil, errors.New(viberNoAnswerMsg)
		}
		return nil, fmt.Errorf("cannot reach the Viber relay at %s: %w", c.baseURL, err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		if viberIsTimeout(err) {
			return nil, errors.New(viberNoAnswerMsg)
		}
		return nil, fmt.Errorf("cannot read the Viber relay response: %w", err)
	}
	return &viberResp{status: resp.StatusCode, header: resp.Header, body: b}, nil
}

func viberIsTimeout(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return true
	}
	return false
}

// viberConflictError turns a 409 into the contract's message.
func viberConflictError(body []byte) error {
	var e struct {
		Error   string `json:"error"`
		Version string `json:"version"`
	}
	_ = json.Unmarshal(body, &e)
	switch e.Error {
	case "untested_version":
		return fmt.Errorf("Viber %s is not tested with this app", e.Version)
	case "not_linked":
		return errors.New(viberNotLinkedMsg)
	case "logged_out":
		return errors.New(viberLoggedOutMsg)
	case "":
		return errors.New("the Viber relay refused the request")
	default:
		return fmt.Errorf("the Viber relay refused the request: %s", e.Error)
	}
}

// viberUnexpected turns a non-200 relay response a caller did not expect into
// an error, recognising the store-unavailable 500.
func viberUnexpected(resp *viberResp) error {
	var e struct {
		Error   string `json:"error"`
		Message string `json:"message"`
	}
	_ = json.Unmarshal(resp.body, &e)
	if resp.status == http.StatusInternalServerError && e.Error == "internal" && strings.Contains(strings.ToLower(e.Message), "store") {
		// The relay's message may name the cause (a full disk, a store that
		// kept changing); keep it when it reads as the store message.
		if strings.HasPrefix(e.Message, viberStoreMsg+": ") {
			return errors.New(e.Message)
		}
		return errors.New(viberStoreMsg)
	}
	detail := e.Error
	if detail == "" {
		detail = strings.TrimSpace(string(resp.body))
	}
	if detail == "" {
		detail = http.StatusText(resp.status)
	}
	return fmt.Errorf("the Viber relay answered %d: %s", resp.status, detail)
}

// --- chats ------------------------------------------------------------------

type viberChat struct {
	ID   int64  `json:"chat_id"`
	Name string `json:"name"`
	Last int64  `json:"last"`
	Kind string `json:"kind"`
}

func viberNameList(names []string) string {
	return "\n  " + strings.Join(names, "\n  ")
}

func viberChatNames(chats []viberChat) []string {
	names := make([]string, len(chats))
	for i, ch := range chats {
		names[i] = ch.Name
	}
	return names
}

// getChats fetches the chat list (newest first), optionally filtered by search.
func (c *viberClient) getChats(search string) ([]viberChat, error) {
	path := "/chats"
	if search != "" {
		path += "?search=" + url.QueryEscape(search)
	}
	resp, err := c.do("GET", path, nil, "")
	if err != nil {
		return nil, err
	}
	if resp.status != http.StatusOK {
		return nil, viberUnexpected(resp)
	}
	var chats []viberChat
	if err := json.Unmarshal(resp.body, &chats); err != nil {
		return nil, fmt.Errorf("the Viber relay sent an unreadable chat list: %w", err)
	}
	return chats, nil
}

// viberResolveRead picks the chat for `read` by case-insensitive substring; an
// exact name wins outright (read.chat-by-name). Zero or several matches error.
func viberResolveRead(chats []viberChat, name string) (viberChat, error) {
	lname := strings.ToLower(strings.TrimSpace(name))
	var exact, subs []viberChat
	for _, ch := range chats {
		l := strings.ToLower(ch.Name)
		if l == lname {
			exact = append(exact, ch)
		}
		if strings.Contains(l, lname) {
			subs = append(subs, ch)
		}
	}
	if len(exact) == 1 {
		return exact[0], nil
	}
	switch len(subs) {
	case 1:
		return subs[0], nil
	case 0:
		return viberChat{}, fmt.Errorf("no Viber chat named %q; chats:%s", name, viberNameList(viberChatNames(chats)))
	default:
		return viberChat{}, fmt.Errorf("%q matches several chats:%s", name, viberNameList(viberChatNames(subs)))
	}
}

// viberResolveSend picks the chat for `send` by case-insensitive EXACT name
// (send.exact-chat). No exact match lists the close (substring) names.
func viberResolveSend(chats []viberChat, name string) (viberChat, error) {
	lname := strings.ToLower(strings.TrimSpace(name))
	var exact, subs []viberChat
	for _, ch := range chats {
		l := strings.ToLower(ch.Name)
		switch {
		case l == lname:
			exact = append(exact, ch)
		case strings.Contains(l, lname):
			subs = append(subs, ch)
		}
	}
	if len(exact) == 1 {
		return exact[0], nil
	}
	if len(exact) > 1 {
		return viberChat{}, fmt.Errorf("%q matches several chats:%s", name, viberNameList(viberChatNames(exact)))
	}
	if len(subs) == 0 {
		return viberChat{}, fmt.Errorf("no chat named exactly %q; close matches: none (homelab message contacts --via viber lists the chats)", name)
	}
	return viberChat{}, fmt.Errorf("no chat named exactly %q; close matches:%s", name, viberNameList(viberChatNames(subs)))
}

// contacts prints the chat names, newest activity first (contacts.lists-chats).
func (c *viberClient) contacts(search string) error {
	chats, err := c.getChats(search)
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
	Duration   int64  `json:"duration"` // milliseconds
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

// getMessages fetches the last limit messages of a chat, oldest first.
func (c *viberClient) getMessages(chatID int64, limit int) ([]viberMessage, error) {
	path := fmt.Sprintf("/messages?chat_id=%d&limit=%d", chatID, limit)
	resp, err := c.do("GET", path, nil, "")
	if err != nil {
		return nil, err
	}
	if resp.status != http.StatusOK {
		return nil, viberUnexpected(resp)
	}
	var msgs []viberMessage
	if err := json.Unmarshal(resp.body, &msgs); err != nil {
		return nil, fmt.Errorf("the Viber relay sent an unreadable message list: %w", err)
	}
	return msgs, nil
}

// read prints the last limit messages of the chat named to, oldest first
// (read.last-n-oldest-first, read.line-format). It only reads: resolve, fetch
// and media download, never a write (read.no-writes).
func (c *viberClient) read(to string, limit int) error {
	loc, err := time.LoadLocation(c.tz)
	if err != nil {
		return fmt.Errorf("time zone %s: %w", c.tz, err)
	}
	chats, err := c.getChats("")
	if err != nil {
		return err
	}
	chat, err := viberResolveRead(chats, to)
	if err != nil {
		return err
	}
	msgs, err := c.getMessages(chat.ID, limit)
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
// Only the owner's own messages print a bare "me". A remote sender picks their
// own name, so it is flattened to one line and quoted whenever it could pass
// for "me", a lookalike of it, or a forward mark; read output goes to a Claude
// session that must not mistake a stranger's line for the owner's.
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

// viberNameNeedsQuotes: a first word of at most two visible characters catches
// "me" in any case or script lookalike; marks the read format uses and
// characters that draw as blank are quoted too.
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
		sec := md.Duration / 1000
		return fmt.Sprintf("voice %d:%02d", sec/60, sec%60)
	}
	return md.Kind
}

// mediaToken downloads a message's media file once and returns "[kind] <path>",
// or "[kind not downloaded]" (read.media-saved, read.media-missing). A failed
// download keeps the read going.
//
// Event IDs are relay-local and start again when the store is recreated, so the
// copy carries the message time as its mtime and an existing file is reused
// only when its mtime matches.
func (c *viberClient) mediaToken(m viberMessage, chatDir string) string {
	label := viberMediaLabel(*m.Media)
	if !m.Media.Downloaded {
		return "[" + label + " not downloaded]"
	}
	if p := viberCachedMedia(chatDir, m.ID, m.TS); p != "" {
		return "[" + label + "] " + p
	}
	resp, err := c.do("GET", "/media/"+strconv.FormatInt(m.ID, 10), nil, "")
	if err != nil {
		return "[" + label + " not saved: " + err.Error() + "]"
	}
	if resp.status == http.StatusNotFound {
		return "[" + label + " not downloaded]"
	}
	if resp.status != http.StatusOK {
		return "[" + label + " not saved: " + viberUnexpected(resp).Error() + "]"
	}
	ext := viberExt(strings.TrimPrefix(filepath.Ext(viberDispositionFilename(resp.header.Get("Content-Disposition"))), "."))
	dst := filepath.Join(chatDir, strconv.FormatInt(m.ID, 10)+"."+ext)
	if err := viberWritePrivate(c.dataDir, chatDir, dst, resp.body); err != nil {
		return "[" + label + " not saved: " + err.Error() + "]"
	}
	sent := time.UnixMilli(m.TS)
	if err := os.Chtimes(dst, sent, sent); err != nil {
		return "[" + label + " not saved: " + err.Error() + "]"
	}
	return "[" + label + "] " + dst
}

// viberCachedMedia returns an already-saved <id>.* whose mtime is the message
// time, or "" when none exists (so it must be fetched again).
func viberCachedMedia(chatDir string, id, tsMs int64) string {
	entries, err := os.ReadDir(chatDir)
	if err != nil {
		return ""
	}
	prefix := strconv.FormatInt(id, 10) + "."
	for _, e := range entries {
		if e.IsDir() || !strings.HasPrefix(e.Name(), prefix) {
			continue
		}
		p := filepath.Join(chatDir, e.Name())
		if st, err := os.Stat(p); err == nil && st.ModTime().UnixMilli() == tsMs {
			return p
		}
	}
	return ""
}

// viberDispositionFilename pulls the filename out of a Content-Disposition header.
func viberDispositionFilename(cd string) string {
	if cd == "" {
		return ""
	}
	if _, params, err := mime.ParseMediaType(cd); err == nil {
		if fn := params["filename"]; fn != "" {
			return fn
		}
	}
	return ""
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

// viberExt keeps letters and digits of a file extension.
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

// viberCheckFile validates a send attachment path and size, so --dry-run and the
// preview catch a bad file before the real send runs.
func viberCheckFile(filePath string) error {
	if filePath == "" {
		return nil
	}
	info, err := os.Stat(filePath)
	if err != nil {
		if os.IsNotExist(err) {
			return fmt.Errorf("no such file: %s", filePath)
		}
		return err
	}
	if info.Size() > viberMaxFileBytes {
		return errors.New("file too large (max 200 MB)")
	}
	return nil
}

// viberSendBody builds the multipart body for POST /send: chat_id, text, and
// optionally a file. A missing or oversized file is reported before any call.
func viberSendBody(chatID int64, text, filePath string) ([]byte, string, error) {
	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	if err := w.WriteField("chat_id", strconv.FormatInt(chatID, 10)); err != nil {
		return nil, "", err
	}
	if err := w.WriteField("text", text); err != nil {
		return nil, "", err
	}
	if filePath != "" {
		info, err := os.Stat(filePath)
		if err != nil {
			if os.IsNotExist(err) {
				return nil, "", fmt.Errorf("no such file: %s", filePath)
			}
			return nil, "", err
		}
		if info.Size() > viberMaxFileBytes {
			return nil, "", errors.New("file too large (max 200 MB)")
		}
		f, err := os.Open(filePath)
		if err != nil {
			return nil, "", err
		}
		defer f.Close()
		fw, err := w.CreateFormFile("file", filepath.Base(filePath))
		if err != nil {
			return nil, "", err
		}
		if _, err := io.Copy(fw, f); err != nil {
			return nil, "", err
		}
	}
	if err := w.Close(); err != nil {
		return nil, "", err
	}
	return buf.Bytes(), w.FormDataContentType(), nil
}

// send hands the text (and an optional file) to the relay, which checks the
// open chat, types, and waits for the outgoing event (send.checks-open-chat,
// send.confirmed-in-store).
func (c *viberClient) send(chat viberChat, text, filePath string) error {
	// Viber's built-in notes chat has no number and no viber:// link, so the
	// relay cannot open it before typing (send.my-notes).
	if chat.Kind == "notes" {
		return errors.New("Viber cannot open My Notes for a send (it has no number); nothing sent")
	}
	body, ctype, err := viberSendBody(chat.ID, text, filePath)
	if err != nil {
		return err
	}
	prev := c.reqTimeout
	c.reqTimeout = viberSendTimeout
	resp, err := c.do("POST", "/send", body, ctype)
	c.reqTimeout = prev
	if err != nil {
		return err
	}
	if resp.status != http.StatusOK {
		return viberUnexpected(resp)
	}
	var r struct {
		Result string `json:"result"`
		Reason string `json:"reason"`
	}
	if err := json.Unmarshal(resp.body, &r); err != nil {
		return fmt.Errorf("the Viber relay sent an unreadable send result: %w", err)
	}
	switch r.Result {
	case "sent":
		return nil
	case "wrong_chat":
		return errors.New("the typed text landed in another chat; nothing sent")
	case "not_confirmed":
		// Enter may have been pressed: a retry could send it twice.
		return errors.New("not confirmed within 30 s; it may still have been sent: read the chat before sending again")
	case "refused":
		// The contract (contracts/cli.md) prescribes this exact message; the
		// relay's reason is for the server log, not the user.
		return errors.New("group sends need the draft check, which this Viber does not support")
	case "screen_busy":
		// The relay could not take the shared Windows screen (VM 300's console
		// lock, ADR-0054); nothing was typed.
		return fmt.Errorf("the Windows screen is busy (%s); nothing sent, try again in a few minutes",
			strings.TrimPrefix(r.Reason, "screen busy: "))
	default:
		return fmt.Errorf("the Viber relay answered an unknown send result %q", r.Result)
	}
}

// --- link -------------------------------------------------------------------

// link shows the relay's login QR code until the account links (link.shows-qr,
// link.follows-qr-change, link.reports-linked, link.wait-limit). It never
// presses anything in Viber: with no QR code on screen it saves the relay's
// window picture and stops (link.no-auto-refresh).
func (c *viberClient) link() error {
	deadline := c.now().Add(viberLinkLimit)
	first := true
	lastPayload := ""
	for {
		resp, err := c.do("GET", "/link", nil, "")
		if err != nil {
			return err
		}
		if resp.status != http.StatusOK {
			return viberUnexpected(resp)
		}
		var lk struct {
			Link    string `json:"link"`
			Payload string `json:"payload"`
		}
		if err := json.Unmarshal(resp.body, &lk); err != nil {
			return fmt.Errorf("the Viber relay sent an unreadable link state: %w", err)
		}
		switch lk.Link {
		case "linked":
			if first {
				fmt.Fprintln(c.stdout, "already linked")
			} else {
				fmt.Fprintln(c.stdout, "linked")
			}
			return nil
		case "qr":
			if lk.Payload != lastPayload {
				if err := c.showQR(lk.Payload); err != nil {
					return err
				}
				lastPayload = lk.Payload
			}
		case "no_qr":
			return c.saveLinkWindow()
		default:
			return fmt.Errorf("the Viber relay reported an unknown link state %q", lk.Link)
		}
		first = false
		if !c.now().Before(deadline) {
			return errors.New("timed out")
		}
		c.sleep(viberLinkPoll)
	}
}

// showQR renders the login payload as a QR code: UTF-8 blocks to stdout and a
// PNG saved to qr.png (link.shows-qr).
func (c *viberClient) showQR(payload string) error {
	pngBytes, err := viberQREncode(payload)
	if err != nil {
		return fmt.Errorf("cannot render the Viber login code: %w", err)
	}
	path := filepath.Join(c.dataDir, "qr.png")
	if err := viberWritePrivate(c.dataDir, c.dataDir, path, pngBytes); err != nil {
		return err
	}
	if text, ok := viberQRText(pngBytes); ok {
		if text = strings.TrimRight(text, "\n"); text != "" {
			fmt.Fprintln(c.stdout, text)
		}
	}
	fmt.Fprintln(c.stdout, "saved: "+path)
	return nil
}

// saveLinkWindow saves the relay's window picture when no QR code is on screen
// and stops (link.no-auto-refresh).
func (c *viberClient) saveLinkWindow() error {
	resp, err := c.do("GET", "/link/window.png", nil, "")
	if err != nil {
		return err
	}
	if resp.status != http.StatusOK {
		return viberUnexpected(resp)
	}
	path := filepath.Join(c.dataDir, "window.png")
	if err := viberWritePrivate(c.dataDir, c.dataDir, path, resp.body); err != nil {
		return err
	}
	return fmt.Errorf("no QR code on screen; picture: %s", path)
}

// viberQRText draws a `qrencode -t PNG` image as UTF-8 half blocks, the way
// `qrencode -t UTF8` does: light modules are blocks, two module rows to a text
// line. The module size comes from the top-left finder square, whose top edge
// is 7 dark modules. ok is false for anything else.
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

// messageDraft prints a Viber share link for text (spec draft.*). It calls no
// relay and sends nothing: Viber keeps drafts on the device where they were
// typed, so the owner opens the link on the phone, picks the chat, edits and
// sends.
func messageDraft(args []string) error {
	o, err := parseMessageArgs("draft", args)
	if err != nil {
		return err
	}
	if o.help {
		fmt.Print(messageHelp())
		return nil
	}
	if err := requireVia("draft", o.via); err != nil {
		return err
	}
	if o.to != "" || o.file != "" {
		return fmt.Errorf("draft takes only text: Viber's share link cannot name a chat or carry a file; pick the chat on the phone")
	}
	if o.text == "" {
		return fmt.Errorf("draft requires message text: homelab message draft --via viber \"<text>\"")
	}
	return viberDraft(os.Stdout, viberDataDir(), o.text)
}

// viberShareLink is Viber's share link for text (draft.share-link), encoded the
// way encodeURIComponent does it: spaces are %20, never '+'.
func viberShareLink(text string) string {
	return "viber://forward?text=" + strings.ReplaceAll(url.QueryEscape(text), "+", "%20")
}

// viberDraft prints the share link for text and, when it fits, its QR code,
// saved as draft-<sha8>.png under dataDir so several drafts can be shown side
// by side (draft.qr-code).
func viberDraft(w io.Writer, dataDir, text string) error {
	link := viberShareLink(text)
	fmt.Fprintln(w, "link: "+link)
	pngBytes, err := viberQREncode(link)
	if err != nil {
		fmt.Fprintf(w, "too long for a QR code (%d bytes); open the link on the phone\n", len(link))
	} else {
		sum := sha256.Sum256([]byte(text))
		path := filepath.Join(dataDir, "draft-"+hex.EncodeToString(sum[:])[:8]+".png")
		if err := viberWritePrivate(dataDir, dataDir, path, pngBytes); err != nil {
			return err
		}
		if qr, ok := viberQRText(pngBytes); ok {
			fmt.Fprintln(w, strings.TrimRight(qr, "\n"))
		}
		fmt.Fprintln(w, "saved: "+path)
	}
	fmt.Fprintln(w, "Open the link on the phone, or scan the code with its camera: Viber opens with the text in the message box. Pick the chat, edit, send.")
	return nil
}

// prepareViberSend resolves the chat for `message send --via viber` and returns
// its exact name and the transport for the shared send path.
func prepareViberSend(to, filePath string) (string, func(text string) error, error) {
	c, err := newViberClient()
	if err != nil {
		return "", nil, err
	}
	chats, err := c.getChats("")
	if err != nil {
		return "", nil, err
	}
	chat, err := viberResolveSend(chats, to)
	if err != nil {
		return "", nil, err
	}
	if err := viberCheckFile(filePath); err != nil {
		return "", nil, err
	}
	return chat.Name, func(text string) error { return c.send(chat, text, filePath) }, nil
}
