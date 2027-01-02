package main

// The client half of the agent inbox (agent-inbox spec
// specs/001-agent-inbox, contract contracts/inbox-socket.md). The agent-inbox
// daemon owns the store and names the caller by SO_PEERCRED on its Unix
// socket; this file speaks that socket, names the calling session, and moves
// attached files across as the caller: read as the sender, saved as the
// reader.

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	inboxDefaultSocket = "/run/agent-inbox/inbox.sock"
	// inboxSocketEnv points the CLI at another socket (tests, a second daemon).
	inboxSocketEnv = "HOMELAB_INBOX_SOCKET"
	// inboxMaxFiles and inboxMaxFileBytes mirror send.file-limits so a send
	// that cannot pass is refused before 30 MB cross the socket. The byte
	// guard is 25 MiB, never stricter than agent-inbox's 25 MB check, which
	// stays the authority.
	inboxMaxFiles     = 8
	inboxMaxFileBytes = 25 << 20
	// inboxRequestTimeout bounds every request but watch.
	inboxRequestTimeout = 2 * time.Minute
	// inboxWatchIdle is how long a watch waits for any line before it calls
	// the stream dropped: two missed 25 s heartbeats and some slack.
	inboxWatchIdle = 60 * time.Second
)

// errInboxDown is a socket that is missing, refuses, times out or drops a
// stream: exit 3 in contracts/homelab-inbox-cli.md.
var errInboxDown = errors.New("the inbox service (agent-inbox) is not running")

// inboxRefusal is agent-inbox's refusal body, and the CLI's own refusals made
// before any request (an unreadable file, too many files). Exit 1.
type inboxRefusal struct {
	Code        string `json:"error"`
	Message     string `json:"message"`
	RetryAfterS int    `json:"retry_after_s,omitempty"`
}

func (r *inboxRefusal) Error() string { return r.Code + ": " + r.Message }

// inboxUsageError is a malformed command line, or (noHint) a command this
// account cannot run, such as deliver without a t3 command. Exit 2.
type inboxUsageError struct {
	msg    string
	noHint bool
}

func (e *inboxUsageError) Error() string { return e.msg }

func inboxUsage(msg string) error { return &inboxUsageError{msg: msg} }

// --- wire types (contracts/inbox-socket.md) -------------------------------

type inboxContact struct {
	User    string `json:"user"`
	Display string `json:"display"`
}

type inboxSendRequest struct {
	To      string `json:"to"`
	Text    string `json:"text"`
	Person  bool   `json:"person"`
	Tool    string `json:"tool"`
	Session string `json:"session"`
	// T3Thread is T3CODE_THREAD_ID: the T3 thread that sent, so a reply is
	// handed back to it (owner.last-sender). Empty outside T3.
	T3Thread string `json:"t3_thread,omitempty"`
}

type inboxReplyRequest struct {
	Message  int64  `json:"message"`
	Text     string `json:"text"`
	Person   bool   `json:"person"`
	Tool     string `json:"tool"`
	Session  string `json:"session"`
	T3Thread string `json:"t3_thread,omitempty"`
}

type inboxSent struct {
	Conversation int64  `json:"conversation"`
	Message      int64  `json:"message"`
	Hop          int    `json:"hop"`
	Watch        string `json:"watch"`
	WithDisplay  string `json:"with_display"`
}

// inboxListResponse is one page of conversations; More is how many further
// conversations match.
type inboxListResponse struct {
	Conversations []inboxConversation `json:"conversations"`
	More          int                 `json:"more"`
}

// inboxConversation carries its latest messages only; Unread and Total
// count the whole conversation.
type inboxConversation struct {
	ID          int64              `json:"id"`
	With        string             `json:"with"`
	WithDisplay string             `json:"with_display"`
	Topic       string             `json:"topic"`
	Unread      int                `json:"unread"`
	Total       int                `json:"total"`
	Messages    []inboxListMessage `json:"messages"`
}

type inboxListMessage struct {
	ID        int64   `json:"id"`
	Sender    string  `json:"sender"`
	CreatedAt string  `json:"created_at"`
	ReadAt    *string `json:"read_at"`
	FirstLine string  `json:"first_line"`
}

type inboxReadRequest struct {
	IDs     []int64 `json:"ids"`
	Tool    string  `json:"tool"`
	Session string  `json:"session"`
}

// inboxReadResponse is one read. More is how many messages to the caller are
// still unread after it: a read with no ids returns at most 25 MB of files
// and 1000 messages.
type inboxReadResponse struct {
	Messages []inboxMessage `json:"messages"`
	More     int            `json:"more"`
}

type inboxMessage struct {
	ID            int64           `json:"id"`
	Conversation  int64           `json:"conversation"`
	Topic         string          `json:"topic"`
	Sender        string          `json:"sender"`
	SenderDisplay string          `json:"sender_display"`
	SenderTool    string          `json:"sender_tool"` // where it was sent from: "lobby" is the bell panel
	Recipient     string          `json:"recipient"`
	Hop           int             `json:"hop"`
	ByPerson      bool            `json:"by_person"`
	CreatedAt     string          `json:"created_at"`
	Body          string          `json:"body"`
	Read          inboxReadRecord `json:"read"`
	Files         []inboxFile     `json:"files"`
}

type inboxReadRecord struct {
	At      string `json:"at"`
	Tool    string `json:"tool"`
	Session string `json:"session"`
	First   bool   `json:"first"`
}

// inboxFile is one attachment as read returns it. Data is base64 on the wire,
// which encoding/json decodes into []byte. Path is the CLI's own field: where
// the file was saved, printed in --json output in place of the bytes.
type inboxFile struct {
	Name    string `json:"name"`
	Size    int64  `json:"size"`
	Mime    string `json:"mime"`
	Data    []byte `json:"data,omitempty"`
	Expired bool   `json:"expired,omitempty"`
	Path    string `json:"path,omitempty"`
}

// inboxWatchLine is one watch line. A "start" line's After is the cursor the
// watch began at.
type inboxWatchLine struct {
	Type          string `json:"type"`
	After         int64  `json:"after"`
	ID            int64  `json:"id"`
	Conversation  int64  `json:"conversation"`
	Sender        string `json:"sender"`
	SenderDisplay string `json:"sender_display"`
	FirstLine     string `json:"first_line"`
	// Hop is not in the socket contract's watch line yet; printed when sent.
	Hop int64 `json:"hop,omitempty"`
}

// --- transport ------------------------------------------------------------

type inboxClient struct {
	socket string
	idle   time.Duration
}

func inboxSocketPath(getenv func(string) string) string {
	if p := getenv(inboxSocketEnv); p != "" {
		return p
	}
	return inboxDefaultSocket
}

func (c *inboxClient) httpClient(timeout time.Duration) *http.Client {
	return &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, "unix", c.socket)
			},
			DisableKeepAlives: true,
		},
	}
}

// inboxURL builds a request URL; the host is ignored by the Unix dialer.
func inboxURL(path string, q url.Values) string {
	u := url.URL{Scheme: "http", Host: "inbox", Path: path}
	if len(q) > 0 {
		u.RawQuery = q.Encode()
	}
	return u.String()
}

// call sends one request and returns the raw 200 body, a *inboxRefusal for a
// refusal, or errInboxDown when agent-inbox does not answer.
func (c *inboxClient) call(req *http.Request) ([]byte, error) {
	resp, err := c.httpClient(inboxRequestTimeout).Do(req)
	if err != nil {
		return nil, fmt.Errorf("%w (%v)", errInboxDown, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, fmt.Errorf("%w (%v)", errInboxDown, err)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, inboxRefusalFrom(resp.StatusCode, body)
	}
	return body, nil
}

func inboxRefusalFrom(status int, body []byte) error {
	var r inboxRefusal
	if json.Unmarshal(body, &r) == nil && r.Code != "" {
		return &r
	}
	msg := strings.TrimSpace(string(body))
	if len(msg) > 200 {
		msg = msg[:200]
	}
	return &inboxRefusal{Code: "http_" + strconv.Itoa(status), Message: "agent-inbox answered without a refusal body: " + msg}
}

func inboxDecode[T any](body []byte) (T, error) {
	var v T
	if err := json.Unmarshal(body, &v); err != nil {
		return v, &inboxRefusal{Code: "bad_response", Message: "agent-inbox's answer does not parse: " + err.Error()}
	}
	return v, nil
}

func (c *inboxClient) get(path string, q url.Values) ([]byte, error) {
	req, err := http.NewRequest(http.MethodGet, inboxURL(path, q), nil)
	if err != nil {
		return nil, err
	}
	return c.call(req)
}

func (c *inboxClient) postJSON(ctx context.Context, path string, v any) ([]byte, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, inboxURL(path, nil), bytes.NewReader(b))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	return c.call(req)
}

// postMultipart sends send and reply: part "request" holds the JSON, then one
// part "file" per attachment, named by its base name.
func (c *inboxClient) postMultipart(path string, request []byte, files []inboxUpload) ([]byte, error) {
	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	if err := w.WriteField("request", string(request)); err != nil {
		return nil, err
	}
	for _, f := range files {
		part, err := w.CreateFormFile("file", f.name)
		if err != nil {
			return nil, err
		}
		if _, err := part.Write(f.data); err != nil {
			return nil, err
		}
	}
	if err := w.Close(); err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, inboxURL(path, nil), &buf)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", w.FormDataContentType())
	return c.call(req)
}

// watch streams /inbox/watch and calls onLine for every line but heartbeats.
// It returns only with an error: a refusal before the stream starts, onLine's
// error, or errInboxDown once the stream ends, breaks, stays silent past
// c.idle, or ctx ends. The idle clock restarts after onLine returns, so a
// slow onLine (a delivery retrying) is not taken for a silent stream.
func (c *inboxClient) watch(ctx context.Context, q url.Values, onLine func(raw []byte, line inboxWatchLine) error) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, inboxURL("/inbox/watch", q), nil)
	if err != nil {
		return err
	}
	resp, err := c.httpClient(0).Do(req)
	if err != nil {
		return fmt.Errorf("%w (%v)", errInboxDown, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		return inboxRefusalFrom(resp.StatusCode, body)
	}

	type scanned struct {
		line []byte
		err  error
	}
	lines := make(chan scanned)
	done := make(chan struct{})
	defer close(done)
	go func() {
		sc := bufio.NewScanner(resp.Body)
		sc.Buffer(make([]byte, 64<<10), 4<<20)
		for sc.Scan() {
			select {
			case lines <- scanned{line: append([]byte(nil), sc.Bytes()...)}:
			case <-done:
				return
			}
		}
		err := sc.Err()
		if err == nil {
			err = io.EOF
		}
		select {
		case lines <- scanned{err: err}:
		case <-done:
		}
	}()

	idle := c.idle
	if idle <= 0 {
		idle = inboxWatchIdle
	}
	timer := time.NewTimer(idle)
	defer timer.Stop()
	for {
		select {
		case <-timer.C:
			return fmt.Errorf("%w (no line for %s)", errInboxDown, idle)
		case s := <-lines:
			if s.err != nil {
				return fmt.Errorf("%w (stream ended: %v)", errInboxDown, s.err)
			}
			if err := c.handleLine(s.line, onLine); err != nil {
				return err
			}
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(idle)
		}
	}
}

// handleLine passes one non-blank, parsable, non-heartbeat line to onLine.
func (c *inboxClient) handleLine(line []byte, onLine func(raw []byte, line inboxWatchLine) error) error {
	raw := bytes.TrimSpace(line)
	if len(raw) == 0 {
		return nil
	}
	var l inboxWatchLine
	if err := json.Unmarshal(raw, &l); err != nil || l.Type == "heartbeat" {
		return nil
	}
	return onLine(raw, l)
}

// --- who is calling (research R4, R5) --------------------------------------

// inboxHarnessVars are the session ids each harness exports, in the order
// /usr/local/bin/presence reads them, with the tool each names.
var inboxHarnessVars = []struct{ name, tool string }{
	{"CLAUDE_CODE_SESSION_ID", "claude"},
	{"PI_SESSION_ID", "pi"},
	{"CODEX_THREAD_ID", "codex"},
	{"CODEX_SESSION_ID", "codex"},
}

// inboxIdentity names the calling session for "read by" and the sender
// record: the first set of AGENT_SESSION_ID, CLAUDE_CODE_SESSION_ID,
// PI_SESSION_ID, CODEX_THREAD_ID, CODEX_SESSION_ID (inside Pi, PI_SESSION_ID
// before CLAUDE_CODE_SESSION_ID, as presence does). T3CODE_THREAD_ID marks the
// tool as t3. A shell with none of them is a terminal.
func inboxIdentity(getenv func(string) string) (tool, session string) {
	inPi := getenv("PI_CODING_AGENT") == "true" && getenv("PI_SESSION_ID") != ""
	harness := func() (string, string) {
		if inPi {
			return "pi", getenv("PI_SESSION_ID")
		}
		for _, v := range inboxHarnessVars {
			if id := getenv(v.name); id != "" {
				return v.tool, id
			}
		}
		return "", ""
	}
	tool, session = harness()
	if id := getenv("AGENT_SESSION_ID"); id != "" {
		session = id
		// AGENT_SESSION_ID is set by the innermost harness's shell wrapper;
		// the harness variable holding the same id names the tool.
		for _, v := range inboxHarnessVars {
			if getenv(v.name) == id {
				tool = v.tool
				break
			}
		}
	}
	if t3 := getenv("T3CODE_THREAD_ID"); t3 != "" {
		tool = "t3"
		if session == "" {
			session = t3
		}
	}
	if tool == "" {
		tool = "terminal"
	}
	return tool, session
}

// isTerminalFD reports whether fd is a terminal by asking for its termios.
// ModeCharDevice is not enough: /dev/null is a character device too, and an
// agent's shell tool often hands commands /dev/null as stdin.
func isTerminalFD(fd uintptr) bool {
	var t syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, syscall.TCGETS, uintptr(unsafe.Pointer(&t)))
	return errno == 0
}

// inboxPersonAtTerminal is loop.person-is-terminal for this process.
func inboxPersonAtTerminal() bool {
	return inboxIsPerson(os.Getenv, isTerminalFD(os.Stdin.Fd()), isTerminalFD(os.Stdout.Fd()))
}

// inboxAgentSessionVars are the variables inboxIdentity reads a session
// from. Any of them set means an agent session runs the command.
var inboxAgentSessionVars = []string{"AGENT_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "PI_SESSION_ID",
	"CODEX_THREAD_ID", "CODEX_SESSION_ID", "T3CODE_THREAD_ID"}

// inboxIsPerson is loop.person-is-terminal: a person typed the command when
// stdin and stdout are terminals and no agent session variable is set. An
// agent that runs the command under a pty still carries its session
// variable.
func inboxIsPerson(getenv func(string) string, stdinTTY, stdoutTTY bool) bool {
	if !stdinTTY || !stdoutTTY {
		return false
	}
	for _, v := range inboxAgentSessionVars {
		if getenv(v) != "" {
			return false
		}
	}
	return true
}

// --- files ------------------------------------------------------------------

type inboxUpload struct {
	name string
	data []byte
}

// inboxReadUploads reads every --file path with the caller's own permissions
// (send.files-as-sender) before any request. One file that cannot be read
// refuses the whole send and names it.
func inboxReadUploads(paths []string) ([]inboxUpload, error) {
	if len(paths) > inboxMaxFiles {
		return nil, &inboxRefusal{Code: "too_large", Message: fmt.Sprintf("a message carries at most %d files, not %d; nothing was sent", inboxMaxFiles, len(paths))}
	}
	var out []inboxUpload
	var total int64
	for _, p := range paths {
		data, err := inboxReadOne(p, inboxMaxFileBytes-total)
		if err != nil {
			return nil, err
		}
		total += int64(len(data))
		out = append(out, inboxUpload{name: filepath.Base(p), data: data})
	}
	return out, nil
}

func inboxReadOne(p string, room int64) ([]byte, error) {
	unreadable := func(err error) error {
		var pe *os.PathError
		if errors.As(err, &pe) {
			err = pe.Err
		}
		return &inboxRefusal{Code: "file_unreadable", Message: fmt.Sprintf("cannot read %s (%v); nothing was sent", p, err)}
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, unreadable(err)
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, unreadable(err)
	}
	if fi.IsDir() {
		return nil, unreadable(errors.New("is a directory"))
	}
	if fi.Size() > room {
		return nil, &inboxRefusal{Code: "too_large", Message: fmt.Sprintf("the files of one message total at most 25 MB; %s takes it over; nothing was sent", p)}
	}
	data, err := io.ReadAll(io.LimitReader(f, room+1))
	if err != nil {
		return nil, unreadable(err)
	}
	if int64(len(data)) > room {
		return nil, &inboxRefusal{Code: "too_large", Message: fmt.Sprintf("the files of one message total at most 25 MB; %s takes it over; nothing was sent", p)}
	}
	if len(data) == 0 {
		return nil, &inboxRefusal{Code: "too_large", Message: fmt.Sprintf("%s is empty, and an empty file cannot be sent; nothing was sent", p)}
	}
	return data, nil
}

// inboxSafeName keeps a stored file name to one path element in the reader's
// folder, whatever the store holds.
func inboxSafeName(name string) string {
	name = strings.Map(func(r rune) rune {
		if r == '/' || r == '\\' || r == 0 || r < 0x20 || r == 0x7f {
			return '_'
		}
		return r
	}, name)
	if name == "" || name == "." || name == ".." {
		return "file"
	}
	return name
}

// inboxSaveFile writes one file under dir as the reader (0600), adding -1, -2
// before the extension when the name is taken. O_EXCL never overwrites or
// follows a link planted at the name.
func inboxSaveFile(dir, name string, data []byte) (string, error) {
	name = inboxSafeName(name)
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	if stem == "" { // ".bashrc": the whole name is the stem
		stem, ext = name, ""
	}
	for i := 0; i < 1000; i++ {
		candidate := name
		if i > 0 {
			candidate = stem + "-" + strconv.Itoa(i) + ext
		}
		p := filepath.Join(dir, candidate)
		f, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
		if errors.Is(err, os.ErrExist) {
			if inboxSameFile(p, data) { // a re-read of the same message keeps one copy
				return p, nil
			}
			continue
		}
		if err != nil {
			return "", err
		}
		if _, err := f.Write(data); err != nil {
			f.Close()
			return "", err
		}
		return p, f.Close()
	}
	return "", fmt.Errorf("%s: 1000 files of that name already in %s", name, dir)
}

// inboxSameFile reports whether p is a regular file, not a link, holding
// exactly data.
func inboxSameFile(p string, data []byte) bool {
	f, err := os.OpenFile(p, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Size() != int64(len(data)) {
		return false
	}
	got, err := io.ReadAll(f)
	return err == nil && bytes.Equal(got, data)
}

// inboxConversationDir is ~/inbox/<conversation>/, made 0700 (read.saves-files).
func inboxConversationDir(home string, conversation int64) (string, error) {
	dir := filepath.Join(home, "inbox", strconv.FormatInt(conversation, 10))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	return dir, nil
}

// --- text helpers -------------------------------------------------------------

// inboxOneLine keeps another person's text on one line: control characters,
// which could move the cursor or forge a second line, become spaces.
func inboxOneLine(s string) string {
	return strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			return ' '
		}
		return r
	}, s)
}

// inboxTime renders a store timestamp as "2026-12-21 14:02 UTC".
func inboxTime(s string) string {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return s
	}
	return t.UTC().Format("2006-01-02 15:04 UTC")
}

func inboxShortSession(s string) string {
	r := []rune(s)
	if len(r) <= 4 {
		return s
	}
	return string(r[:4]) + "…"
}
