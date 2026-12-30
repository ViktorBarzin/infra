package main

// The ingest half of `homelab claude-sessions`: ships every Claude Code
// transcript on the devvm into the claude-sessions ClickHouse
// (stacks/claude-sessions, ADR-0039).
//
// It runs as root from a oneshot systemd timer and is built to be cheap when
// nothing changed: it stats every transcript file, skips the ones whose
// (inode, size, mtime) match the state file, and reads only the bytes appended
// since the stored offset. It never parses a transcript beyond its timestamp;
// ClickHouse computes every other column from the raw line, so a change in
// Claude Code's record format is fixed in SQL rather than by re-ingesting.

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

// fileState is what the ingester remembers about one file between runs.
type fileState struct {
	Inode   uint64 `json:"inode"`
	Size    int64  `json:"size"`
	MtimeNs int64  `json:"mtime_ns"`
	Offset  int64  `json:"offset"`
	TsHint  string `json:"ts_hint,omitempty"`
	// Gen names the version of an append-only home file (claude.home_lines);
	// it changes whenever the file is read again from the start.
	Gen string `json:"gen,omitempty"`
	// Rv is the redaction rule a settings file was sent under (redactVersion).
	Rv int `json:"rv,omitempty"`
	// Sum is the SHA-256 state over the transcript's first Offset bytes, so a
	// rewritten copy (a new inode) that starts with the same bytes goes on
	// from Offset instead of being sent again from 0.
	Sum string `json:"sum,omitempty"`
	// Stored is the SHA-256 of the copy last sent for a file the store keeps
	// reduced (~/.claude.json), so a rewrite that changed only what the copy
	// leaves out sends nothing.
	Stored string `json:"stored,omitempty"`
}

// The state lives in two files: state.json, a full snapshot, and a journal
// of the entries changed since that snapshot, one JSON record per line.
// Progress is recorded after every accepted batch, and the snapshot holds
// ~21k files (5.9 MB in 2026-12), so rewriting it each time wrote ~2.8 GB a
// day to the devvm disk for a few changed entries. persistState appends just
// those entries; saveState folds the journal into a new snapshot once the
// journal passes journalCompactBytes.
type ingestState struct {
	Files map[string]*fileState `json:"files"`
	// JournalGen names the journal that belongs to this snapshot. saveState bumps
	// it, so a journal left over from before the snapshot (a crash between
	// the rename and the remove) is never replayed over newer offsets.
	JournalGen int64 `json:"journal_gen,omitempty"`
	// onDisk is what the snapshot plus its journal hold, so persistState
	// writes only the entries that differ from it.
	onDisk map[string]fileState
}

// journalRecord is one line of the journal. A nil State removes the entry.
type journalRecord struct {
	Path  string     `json:"p"`
	State *fileState `json:"s,omitempty"`
}

// journalCompactBytes is the journal size past which persistState writes a
// new snapshot instead. A var so tests can lower it.
var journalCompactBytes int64 = 4 << 20

func journalPath(path string, gen int64) string {
	return path + ".journal." + strconv.FormatInt(gen, 10)
}

func loadState(path string) (*ingestState, error) {
	s := &ingestState{Files: map[string]*fileState{}}
	b, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	if err == nil {
		if err := json.Unmarshal(b, s); err != nil {
			return nil, fmt.Errorf("state file %s is corrupt: %w", path, err)
		}
		if s.Files == nil {
			s.Files = map[string]*fileState{}
		}
	}
	j, err := os.ReadFile(journalPath(path, s.JournalGen))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	for _, line := range bytes.Split(j, []byte("\n")) {
		var r journalRecord
		// A run killed mid-append leaves part of a record. Each append starts
		// on a fresh line, so that part sits alone on its line and is skipped.
		if len(line) == 0 || json.Unmarshal(line, &r) != nil || r.Path == "" {
			continue
		}
		if r.State == nil {
			delete(s.Files, r.Path)
		} else {
			s.Files[r.Path] = r.State
		}
	}
	s.onDisk = snapshotFiles(s.Files)
	return s, nil
}

func snapshotFiles(files map[string]*fileState) map[string]fileState {
	m := make(map[string]fileState, len(files))
	for p, f := range files {
		m[p] = *f
	}
	return m
}

// saveState writes a full snapshot atomically, so a crash mid-write cannot
// leave a state file that makes the next run re-send or skip data, then
// removes the journals it replaces.
func saveState(path string, s *ingestState) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	s.JournalGen++
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	s.onDisk = snapshotFiles(s.Files)
	old, _ := filepath.Glob(path + ".journal.*")
	for _, o := range old {
		if o != journalPath(path, s.JournalGen) {
			os.Remove(o)
		}
	}
	return nil
}

// persistState records the entries that changed since the state was last
// loaded or persisted. Nothing changed: nothing is written.
func persistState(path string, s *ingestState) error {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	// Starts on a fresh line even if the last append was cut short.
	buf.WriteByte('\n')
	changed := 0
	for p, f := range s.Files {
		if old, ok := s.onDisk[p]; ok && old == *f {
			continue
		}
		enc.Encode(journalRecord{Path: p, State: f})
		changed++
	}
	for p := range s.onDisk {
		if _, ok := s.Files[p]; !ok {
			enc.Encode(journalRecord{Path: p})
			changed++
		}
	}
	if changed == 0 {
		return nil
	}
	if s.onDisk == nil {
		return saveState(path, s)
	}
	jp := journalPath(path, s.JournalGen)
	if fi, err := os.Stat(jp); err == nil && fi.Size()+int64(buf.Len()) > journalCompactBytes {
		return saveState(path, s)
	}
	f, err := os.OpenFile(jp, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	_, werr := f.Write(buf.Bytes())
	if cerr := f.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		return werr
	}
	s.onDisk = snapshotFiles(s.Files)
	return nil
}

// planFile decides what to do with a file given what the last run saw.
// skip: nothing changed. Otherwise read from offset, seeding the timestamp
// hint. A smaller size than the stored offset, or a different inode, means
// the file was truncated or replaced, so it is read again from the start.
func planFile(prev *fileState, inode uint64, size, mtimeNs int64) (skip bool, offset int64, hint string) {
	if prev == nil || prev.Inode != inode || size < prev.Offset {
		return false, 0, ""
	}
	if prev.Size == size && prev.MtimeNs == mtimeNs {
		return true, 0, ""
	}
	return false, prev.Offset, prev.TsHint
}

// readNewLines reads complete lines from r, which starts at byte offset start
// of the file. For each non-empty line it calls emit with the line's offset,
// the line without its newline, and the latest timestamp seen so far in the
// file. A final line with no newline yet is left for the next run. It returns
// the offset just past the last complete line and the latest timestamp.
func readNewLines(r io.Reader, start int64, hint string, emit func(offset int64, line []byte, hint string) error) (int64, string, error) {
	return readNewLinesSum(r, start, hint, nil, emit)
}

// readNewLinesSum is readNewLines that also writes every complete line, blank
// ones included, to sum: afterwards sum has seen exactly the bytes up to the
// returned offset.
func readNewLinesSum(r io.Reader, start int64, hint string, sum io.Writer, emit func(offset int64, line []byte, hint string) error) (int64, string, error) {
	br := bufio.NewReaderSize(r, 1<<20)
	off := start
	for {
		line, err := br.ReadBytes('\n')
		if errors.Is(err, io.EOF) {
			return off, hint, nil // partial or empty tail: wait for the writer
		}
		if err != nil {
			return off, hint, err
		}
		lineOff := off
		off += int64(len(line))
		if sum != nil {
			sum.Write(line)
		}
		body := bytes.TrimRight(line, "\r\n")
		if len(bytes.TrimSpace(body)) == 0 {
			continue
		}
		var ts struct {
			Timestamp string `json:"timestamp"`
		}
		if json.Unmarshal(body, &ts) == nil && ts.Timestamp != "" {
			hint = ts.Timestamp
		}
		if err := emit(lineOff, body, hint); err != nil {
			return lineOff, hint, err
		}
	}
}

type fileKind int

const (
	kindTranscript fileKind = iota + 1
	kindSubagentMeta
	kindToolResult
)

func (k fileKind) String() string {
	switch k {
	case kindSubagentMeta:
		return "subagent-meta"
	case kindToolResult:
		return "tool-result"
	}
	return "transcript"
}

type pathInfo struct {
	Project string
	Session string
	Agent   string
	Kind    fileKind
}

// classifyTranscriptPath maps a path under a user's ~/.claude/projects to the
// session it belongs to. Layouts (Claude Code 2.1.3xx):
//
//	<slug>/<session>.jsonl                              main transcript
//	<slug>/<session>/subagents/<agent>.jsonl            subagent transcript
//	<slug>/<session>/subagents/<agent>.meta.json        subagent metadata
//	<slug>/<session>/tool-results/<id>.txt              a large tool output
//	<slug>/<session>/subagents/workflows/<run>/<agent>.jsonl      workflow subagent
//	<slug>/<session>/subagents/workflows/<run>/<agent>.meta.json  its metadata
func classifyTranscriptPath(projectsRoot, path string) (pathInfo, bool) {
	rel, err := filepath.Rel(projectsRoot, path)
	if err != nil {
		return pathInfo{}, false
	}
	p := strings.Split(filepath.ToSlash(rel), "/")
	switch {
	case len(p) == 2 && strings.HasSuffix(p[1], ".jsonl"):
		return pathInfo{Project: p[0], Session: strings.TrimSuffix(p[1], ".jsonl"), Kind: kindTranscript}, true
	case len(p) == 4 && p[2] == "subagents" && strings.HasSuffix(p[3], ".meta.json"):
		return pathInfo{Project: p[0], Session: p[1], Agent: strings.TrimSuffix(p[3], ".meta.json"), Kind: kindSubagentMeta}, true
	case len(p) == 4 && p[2] == "subagents" && strings.HasSuffix(p[3], ".jsonl"):
		return pathInfo{Project: p[0], Session: p[1], Agent: strings.TrimSuffix(p[3], ".jsonl"), Kind: kindTranscript}, true
	case len(p) == 4 && p[2] == "tool-results":
		return pathInfo{Project: p[0], Session: p[1], Kind: kindToolResult}, true
	case len(p) == 6 && p[2] == "subagents" && p[3] == "workflows" && strings.HasSuffix(p[5], ".meta.json"):
		return pathInfo{Project: p[0], Session: p[1], Agent: strings.TrimSuffix(p[5], ".meta.json"), Kind: kindSubagentMeta}, true
	case len(p) == 6 && p[2] == "subagents" && p[3] == "workflows" && strings.HasSuffix(p[5], ".jsonl"):
		return pathInfo{Project: p[0], Session: p[1], Agent: strings.TrimSuffix(p[5], ".jsonl"), Kind: kindTranscript}, true
	}
	return pathInfo{}, false
}

// batcher groups rows of ONE file into JSONEachRow bodies of at most budget
// bytes. Each batch's dedup token is "<file>:<first offset>", so a retried
// batch (a Traefik retry, or a re-run after a crash before the state was
// saved) is dropped by ClickHouse instead of counted twice.
type batcher struct {
	budget   int
	send     func(token string, body []byte) error
	onCommit func(file string, end int64, hint string)

	file     string
	first    int64
	buf      bytes.Buffer
	end      int64
	hint     string
	rows     int
	sentRows int
}

func newBatcher(budget int, send func(token string, body []byte) error) *batcher {
	return &batcher{budget: budget, send: send}
}

func (b *batcher) add(file string, offset int64, row []byte) error {
	if b.rows > 0 && (file != b.file || b.buf.Len()+len(row)+1 > b.budget) {
		if err := b.flush(); err != nil {
			return err
		}
	}
	if b.rows == 0 {
		b.file, b.first = file, offset
	}
	b.buf.Write(row)
	b.buf.WriteByte('\n')
	b.rows++
	return nil
}

// setCommitPoint records where the file should resume once the rows added so
// far are accepted.
func (b *batcher) setCommitPoint(end int64, hint string) {
	b.end, b.hint = end, hint
}

func (b *batcher) flush() error {
	if b.rows == 0 {
		return nil
	}
	if err := b.send(b.file+":"+strconv.FormatInt(b.first, 10), b.buf.Bytes()); err != nil {
		return err
	}
	b.sentRows += b.rows
	if b.onCommit != nil {
		b.onCommit(b.file, b.end, b.hint)
	}
	b.buf.Reset()
	b.rows = 0
	return nil
}

// dbConn is an HTTP connection to ClickHouse.
type dbConn struct {
	URL      string
	User     string
	Password string
	// Timeout bounds one request; 0 keeps sessionsHTTPClient's 5 minutes.
	Timeout time.Duration
	// QueryLimit, when set, goes with every query as max_execution_time, so
	// ClickHouse stops a query before Traefik gives up on it (proxyTimeout)
	// and leaves it running. Narrow tells whoever wrote the query how to
	// make it cheaper.
	QueryLimit time.Duration
	Narrow     string
}

// proxyTimeout is Traefik's responseHeaderTimeout
// (stacks/traefik/modules/traefik/main.tf), which every request to the store
// passes through; readerQueryLimit leaves room for ClickHouse to notice the
// limit (it checks between blocks) and answer.
const (
	proxyTimeout     = 30 * time.Second
	readerQueryLimit = 27 * time.Second
)

func (c dbConn) do(query string, settings url.Values, body io.Reader, gzipped bool) ([]byte, error) {
	if settings == nil {
		settings = url.Values{}
	}
	settings.Set("query", query)
	if c.QueryLimit > 0 && settings.Get("max_execution_time") == "" {
		settings.Set("max_execution_time", strconv.FormatFloat(c.QueryLimit.Seconds(), 'f', -1, 64))
	}
	req, err := http.NewRequest(http.MethodPost, strings.TrimRight(c.URL, "/")+"/?"+settings.Encode(), body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-ClickHouse-User", c.User)
	req.Header.Set("X-ClickHouse-Key", c.Password)
	if gzipped {
		req.Header.Set("Content-Encoding", "gzip")
	}
	hc := sessionsHTTPClient(req.URL.Hostname())
	if c.Timeout > 0 {
		hc.Timeout = c.Timeout
	}
	resp, err := hc.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	out, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return nil, c.queryError(resp, out)
	}
	return out, nil
}

// queryError words a failed request. A query stopped by QueryLimit, or cut
// by the proxy, gets a sentence on what happened and how to narrow it
// instead of ClickHouse's or Traefik's bare text.
func (c dbConn) queryError(resp *http.Response, body []byte) error {
	switch {
	case resp.Header.Get("X-ClickHouse-Exception-Code") == "159" || bytes.Contains(body, []byte("TIMEOUT_EXCEEDED")):
		return fmt.Errorf("query stopped at the %.0f s limit for one query (the proxy in front of the store cuts requests at %.0f s): %s", c.QueryLimit.Seconds(), proxyTimeout.Seconds(), c.Narrow)
	case resp.StatusCode == http.StatusGatewayTimeout:
		return fmt.Errorf("the proxy in front of the store gave up after %.0f s and the query may still be running there: %s", proxyTimeout.Seconds(), c.Narrow)
	}
	return fmt.Errorf("clickhouse %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
}

// sessionsHTTPClient dials the internal Traefik LB directly for
// *.viktorbarzin.me, like the other homelab verbs, so ingest does not depend
// on DNS (a new record can sit behind a cached NXDOMAIN on Technitium for a
// while). Unlike clientDialingIP it keeps certificate verification: the
// wildcard certificate covers the name, and these requests carry passwords.
func sessionsHTTPClient(host string) *http.Client {
	c := &http.Client{Timeout: 5 * time.Minute}
	if !strings.HasSuffix(host, ".viktorbarzin.me") || os.Getenv("CLAUDE_SESSIONS_USE_DNS") == "1" {
		return c
	}
	d := &net.Dialer{Timeout: 10 * time.Second}
	tr := defaultTransport().Clone()
	tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if i := strings.LastIndex(addr, ":"); i >= 0 {
			addr = internalLBIP + addr[i:]
		}
		return d.DialContext(ctx, network, addr)
	}
	c.Transport = tr
	return c
}

// insertRetryWindow is how long one INSERT keeps retrying while ClickHouse is
// briefly away (Traefik answers 502/503/504 with "no available server", or the
// connection fails). ClickHouse is nice-to-have with preemptionPolicy Never, so
// a node reboot or a claude-sessions apply leaves it unready for a while: on
// 2026-12-13 a preemption during a kured reboot kept it Pending 13 min, and
// two such blips each failed a whole run and fired ClaudeSessionsIngestStale.
// Every insert carries a dedup token, so resending is safe. Variables so the
// tests can shorten them.
var (
	insertRetryWindow = 20 * time.Minute
	insertRetryPause  = 30 * time.Second
)

// transientDBError reports an error worth retrying: the server was not there
// (502/503/504 from Traefik, or the connection failed or timed out), as
// opposed to one that refused the request or a certificate that does not
// verify.
func transientDBError(err error) bool {
	msg := err.Error()
	if strings.HasPrefix(msg, "clickhouse ") {
		return strings.HasPrefix(msg, "clickhouse 502:") || strings.HasPrefix(msg, "clickhouse 503:") || strings.HasPrefix(msg, "clickhouse 504:")
	}
	var ue *url.Error
	if !errors.As(err, &ue) {
		return false
	}
	var certErr *tls.CertificateVerificationError
	var unknownCA x509.UnknownAuthorityError
	var hostErr x509.HostnameError
	return !errors.As(err, &certErr) && !errors.As(err, &unknownCA) && !errors.As(err, &hostErr)
}

// insert sends a JSONEachRow body, gzip-compressed. A transient failure is
// retried for up to insertRetryWindow with the same dedup token.
func (c dbConn) insert(query, token string, rows []byte) error {
	var zb bytes.Buffer
	zw := gzip.NewWriter(&zb)
	zw.Write(rows)
	zw.Close()
	s := url.Values{}
	s.Set("date_time_input_format", "best_effort")
	if token != "" {
		s.Set("insert_deduplication_token", token)
		s.Set("deduplicate_blocks_in_dependent_materialized_views", "1")
	}
	deadline := time.Now().Add(insertRetryWindow)
	for attempt := 1; ; attempt++ {
		_, err := c.do(query, s, bytes.NewReader(zb.Bytes()), true)
		if err == nil || !transientDBError(err) || time.Now().Add(insertRetryPause).After(deadline) {
			return err
		}
		fmt.Fprintf(os.Stderr, "claude-sessions-ingest: insert attempt %d: %v; retrying in %s\n", attempt, err, insertRetryPause)
		time.Sleep(insertRetryPause)
	}
}

const (
	insertLines = "INSERT INTO claude.lines_in (os_user, project, session_id, agent_id, file, byte_offset, ts_hint, raw) FORMAT JSONEachRow"
	insertFiles = "INSERT INTO claude.files (os_user, project, session_id, path, kind, mtime, content) FORMAT JSONEachRow"
	// A side file larger than this is recorded with its content cut, not
	// skipped, so its existence is still searchable.
	maxSideFileBytes = 32 << 20
)

type ingestConfig struct {
	HomesRoot string // /home
	StatePath string
	DB        dbConn
	Budget    int // bytes per INSERT body before compression
	OnlyUser  string
	// RequireRestore leaves a user alone until `restore --rebuild` has run
	// for them on this box, unless the state already lists their files
	// (claude_sessions_rebuild.go). The verb sets it; tests may not.
	RequireRestore bool
}

type ingestStats struct {
	Users         int
	FilesSeen     int
	FilesChanged  int
	Lines         int
	Bytes         int64
	SideFiles     int
	HomeFiles     int // whole files sent to claude.home_files
	HomeLines     int // lines sent to claude.home_lines
	PiLines       int // lines sent to claude.pi_lines
	CodexLines    int // lines sent to claude.codex_lines
	FileErrors    int
	UsersWaiting  int // users skipped until restore --rebuild has run for them
	MCPUncaptured int // live MCP server entries with secrets that are new or changed since the last capture (uncapturedMCPEntries)
	MCPUnfilled   int // captured MCP server entries the live files lack or hold without their secret (unfilledMCPEntries)
}

type lineRow struct {
	OsUser     string  `json:"os_user"`
	Project    string  `json:"project"`
	SessionID  string  `json:"session_id"`
	AgentID    string  `json:"agent_id"`
	File       string  `json:"file"`
	ByteOffset int64   `json:"byte_offset"`
	TsHint     *string `json:"ts_hint,omitempty"`
	Raw        string  `json:"raw"`
}

type sideFileRow struct {
	OsUser    string `json:"os_user"`
	Project   string `json:"project"`
	SessionID string `json:"session_id"`
	Path      string `json:"path"`
	Kind      string `json:"kind"`
	Mtime     string `json:"mtime"`
	Content   string `json:"content"`
}

// runIngest does one pass over every user's ~/.claude, ~/.codex and
// ~/.pi/agent: Claude transcripts to claude.lines_in (ClickHouse stores them
// in claude.lines_store and claude.images; claude.lines reads them back
// whole, ADR-0063), Pi session files to
// claude.pi_lines, Codex rollouts to claude.codex_lines, other .jsonl files
// to claude.home_lines and the rest whole to claude.home_files. A database
// error stops the run (the state keeps every batch that was accepted); a
// problem with one file is counted and the run moves on.
func runIngest(cfg ingestConfig) (ingestStats, error) {
	var st ingestStats
	unlock, err := lockIngestState(cfg.StatePath)
	if err != nil {
		return st, err
	}
	defer unlock()
	state, err := loadState(cfg.StatePath)
	if err != nil {
		return st, err
	}
	if cfg.Budget <= 0 {
		cfg.Budget = 8 << 20
	}
	homes, err := os.ReadDir(cfg.HomesRoot)
	if err != nil {
		return st, err
	}
	seen := map[string]bool{}
	for _, h := range homes {
		if !h.IsDir() || (cfg.OnlyUser != "" && h.Name() != cfg.OnlyUser) {
			continue
		}
		home := filepath.Join(cfg.HomesRoot, h.Name())
		hfi, err := os.Lstat(home)
		if err != nil || !hfi.IsDir() {
			continue
		}
		owner := hfi.Sys().(*syscall.Stat_t).Uid
		user := h.Name()
		if cfg.RequireRestore && !rebuildMarked(cfg.StatePath, user) {
			if !stateTracksHome(state, home) {
				if hasAgentDirs(home) {
					st.UsersWaiting++
				}
				continue
			}
			// The live box: this user has been ingested all along.
			if err := writeRebuildMarker(cfg.StatePath, user, "already ingesting"); err != nil {
				return st, err
			}
		}
		batch := &homeFileBatch{db: cfg.DB, budget: cfg.Budget, state: state}
		found, err := walkHome(home, func(abs, rel string, d fs.DirEntry) error {
			class, info := classifyHomeFile(home, abs, rel)
			if class == homeSkip {
				return nil
			}
			seen[abs] = true
			st.FilesSeen++
			if class != homeTranscript || info.Kind != kindTranscript {
				adoptMoved(state, abs, d)
			}
			switch class {
			case homeTranscript:
				return ingestOne(cfg, state, &st, user, owner, abs, info)
			case homeAppend:
				return ingestHomeAppend(cfg, state, &st, owner, abs, homeLinesTarget(&st, user, rel))
			case homePi:
				return ingestHomeAppend(cfg, state, &st, owner, abs, piLinesTarget(&st, user, rel, info))
			case homeCodex:
				return ingestHomeAppend(cfg, state, &st, owner, abs, codexLinesTarget(&st, user, rel, info))
			}
			if unchangedSinceLastRun(state.Files[abs], d) && !needsRedactRefresh(rel, state.Files[abs]) {
				return nil
			}
			return ingestHomeWhole(cfg, state, &st, batch, user, owner, abs, rel)
		})
		if err == nil {
			err = batch.flush()
		}
		if found {
			st.Users++
		}
		if err == nil {
			// Read-only, names only: the ingest has no Vault access, so it
			// can only point an admin at `mcp-secrets capture`.
			if names, uerr := uncapturedMCPEntries(home); uerr == nil && len(names) > 0 {
				st.MCPUncaptured += len(names)
				fmt.Fprintf(os.Stderr, "claude-sessions-ingest WARN user=%s: %d MCP server entries with secrets are new or changed since the last capture, so a rebuild would not bring them back as they are; run `homelab claude-sessions mcp-secrets capture --user %s`: %s\n",
					user, len(names), user, strings.Join(names, ", "))
			}
			if names, uerr := unfilledMCPEntries(home); uerr == nil && len(names) > 0 {
				st.MCPUnfilled += len(names)
				fmt.Fprintf(os.Stderr, "claude-sessions-ingest WARN user=%s: %d captured MCP server entries are missing from the live files or hold no secret, so those servers do not work; after a rebuild run `homelab claude-sessions mcp-secrets fill --user %s` (or add them back by hand), and if they were removed on purpose run `mcp-secrets capture --user %s` so the record forgets them: %s\n",
					user, len(names), user, user, strings.Join(names, ", "))
			}
		}
		if err != nil {
			persistState(cfg.StatePath, state)
			var dbe errDB
			if errors.As(err, &dbe) {
				return st, dbe.error
			}
			return st, err
		}
	}
	// Forget files that no longer exist, so the state does not grow forever
	// once local transcripts are trimmed. Their rows stay in the database.
	if cfg.OnlyUser == "" {
		for p := range state.Files {
			if !seen[p] {
				delete(state.Files, p)
			}
		}
	}
	return st, persistState(cfg.StatePath, state)
}

// hasAgentDirs reports whether home has a ~/.claude, ~/.codex or ~/.pi/agent
// with anything in it, the users worth counting as waiting.
func hasAgentDirs(home string) bool {
	for _, r := range homeRoots {
		if d, err := os.Open(filepath.Join(home, r)); err == nil {
			names, _ := d.Readdirnames(1)
			d.Close()
			if len(names) > 0 {
				return true
			}
		}
	}
	return false
}

// errDB marks a database failure, which stops the whole run.
type errDB struct{ error }

func ingestOne(cfg ingestConfig, state *ingestState, st *ingestStats, user string, owner uint32, path string, info pathInfo) error {
	// O_NOFOLLOW plus the owner check: this runs as root over other users'
	// homes, so a symlink or a file the user does not own must never be read.
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		st.FileErrors++
		return nil
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		st.FileErrors++
		return nil
	}
	sys := fi.Sys().(*syscall.Stat_t)
	if sys.Uid != owner {
		st.FileErrors++
		return nil
	}
	size, mtime := fi.Size(), fi.ModTime().UnixNano()
	prev := state.Files[path]
	skip, offset, hint := planFile(prev, sys.Ino, size, mtime)
	if skip {
		return nil
	}
	st.FilesChanged++
	// A transcript Claude Code rewrote (a new inode) that starts with the
	// bytes already sent goes on from where the old copy stopped, so its
	// lines are not stored twice (claude.lines_store is a plain MergeTree, and the
	// session cost and turn figures would count them twice).
	if info.Kind == kindTranscript && offset == 0 && prev != nil && prev.Inode != sys.Ino && prev.Sum != "" && prev.Offset > 0 && size >= prev.Offset {
		if h, err := prefixSum(f, prev.Offset); err == nil && sumState(h) == prev.Sum {
			offset, hint = prev.Offset, prev.TsHint
		}
	}
	// A transcript Claude Code moved to another project directory (the
	// session entered or left a worktree) goes on from where its old path
	// stopped, so its lines are not stored once per directory.
	if info.Kind == kindTranscript && prev == nil {
		if old, from := movedFrom(state, path, f, size); from != nil {
			delete(state.Files, old)
			state.Files[path] = &fileState{Inode: sys.Ino, Size: -1, MtimeNs: from.MtimeNs, Offset: from.Offset, TsHint: from.TsHint, Sum: from.Sum}
			offset, hint = from.Offset, from.TsHint
		}
	}

	if info.Kind != kindTranscript {
		content, err := io.ReadAll(io.LimitReader(f, maxSideFileBytes))
		if err != nil {
			st.FileErrors++
			return nil
		}
		row, _ := json.Marshal(sideFileRow{OsUser: user, Project: info.Project, SessionID: info.Session,
			Path: path, Kind: info.Kind.String(), Mtime: fi.ModTime().UTC().Format(time.RFC3339Nano), Content: string(content)})
		if err := cfg.DB.insert(insertFiles, "", append(row, '\n')); err != nil {
			return errDB{err}
		}
		// claude.files holds text, and JSON turns bytes that are not UTF-8
		// into U+FFFD, so a binary tool result (a fetched PDF) also goes to
		// claude.home_files as base64, which restore prefers.
		if rel := transcriptRel(user, path); rel != "" && !utf8.Valid(content) && fi.Size() <= maxSideFileBytes {
			hrow, _ := json.Marshal(homeFileRow{OsUser: user, Path: rel, Kind: homeKind(rel), Mtime: fi.ModTime().UTC().Format(time.RFC3339Nano),
				Mode: uint32(fi.Mode().Perm()), Size: size, Encoding: "base64", Content: base64.StdEncoding.EncodeToString(content)})
			if err := cfg.DB.insert(insertHomeFiles, "", append(hrow, '\n')); err != nil {
				return errDB{err}
			}
			st.HomeFiles++
		}
		st.SideFiles++
		state.Files[path] = &fileState{Inode: sys.Ino, Size: size, MtimeNs: mtime, Offset: size}
		return nil
	}

	return appendLines(cfg, state, st, path, f, sys.Ino, size, mtime, offset, hint, "", insertLines,
		func(off int64, line []byte, h string) ([]byte, error) {
			row := lineRow{OsUser: user, Project: info.Project, SessionID: info.Session, AgentID: info.Agent,
				File: path, ByteOffset: off, Raw: string(line)}
			if h != "" {
				hv := h
				row.TsHint = &hv
			}
			st.Lines++
			return json.Marshal(row)
		})
}

// appendLines sends the complete lines of f from offset on, in batches, with
// query. mkRow turns one line into its JSONEachRow row. The state is
// recorded after every accepted batch.
func appendLines(cfg ingestConfig, state *ingestState, st *ingestStats, path string, f *os.File, inode uint64, size, mtime, offset int64, hint, gen, query string,
	mkRow func(off int64, line []byte, hint string) ([]byte, error)) error {
	// A transcript's running SHA-256 (fileState.Sum), carried on from the
	// last run or, for a state written before it existed or a run that died
	// mid-file, read again from the file's first offset bytes.
	var sum hash.Hash
	if gen == "" {
		if prev := state.Files[path]; offset == 0 {
			sum = sha256.New()
		} else if prev != nil && prev.Sum != "" && prev.Offset == offset {
			sum = sha256.New()
			if b, err := base64.StdEncoding.DecodeString(prev.Sum); err != nil || sum.(encoding.BinaryUnmarshaler).UnmarshalBinary(b) != nil {
				sum = nil
			}
		}
		if sum == nil && offset > 0 {
			sum, _ = prefixSum(f, offset)
		}
	}
	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		st.FileErrors++
		return nil
	}
	// The token names the file version: a transcript Claude Code rewrote
	// (a new inode) is read again from 0, and a token equal to the old
	// file's would make ClickHouse drop that batch, new lines included.
	tokenKey := path + "@" + strconv.FormatUint(inode, 10)
	if gen != "" {
		tokenKey = path + "#" + gen
	}
	bt := newBatcher(cfg.Budget, func(token string, body []byte) error {
		if err := cfg.DB.insert(query, token, body); err != nil {
			return errDB{err}
		}
		return nil
	})
	bt.onCommit = func(_ string, end int64, h string) {
		// Recorded after every accepted batch, so a crash re-sends at most the
		// batch in flight, which the dedup token then drops.
		// Size -1 marks the file as part-done: if the run dies here, the next
		// one must not mistake an unchanged size and mtime for "all sent".
		state.Files[path] = &fileState{Inode: inode, Size: -1, MtimeNs: mtime, Offset: end, TsHint: h, Gen: gen}
		persistState(cfg.StatePath, state)
	}
	var sumW io.Writer
	if sum != nil {
		sumW = sum
	}
	end, lastHint, err := readNewLinesSum(io.LimitReader(f, size-offset), offset, hint, sumW, func(off int64, line []byte, h string) error {
		b, err := mkRow(off, line, h)
		if err != nil {
			return err
		}
		if err := bt.add(tokenKey, off, b); err != nil {
			return err
		}
		bt.setCommitPoint(off+int64(len(line))+1, h)
		st.Bytes += int64(len(line)) + 1
		return nil
	})
	if err == nil {
		err = bt.flush()
	}
	if err != nil {
		var dbe errDB
		if errors.As(err, &dbe) {
			return dbe.error
		}
		st.FileErrors++
		return nil
	}
	state.Files[path] = &fileState{Inode: inode, Size: size, MtimeNs: mtime, Offset: end, TsHint: lastHint, Gen: gen, Sum: sumState(sum)}
	return nil
}

// projectsMarker is where a user's Claude Code project directories start in a
// path.
const projectsMarker = "/.claude/projects/"

// moveKey names a file the way a move leaves it: Claude Code moves a
// session's files to another project directory when the session enters or
// leaves a worktree, and Codex moves a rollout from sessions/<date>/ to
// archived_sessions/ (and back). Two paths with the same key are one file
// that moved. ok is false for files that are not moved this way.
func moveKey(path string) (key string, ok bool) {
	if i := strings.Index(path, projectsMarker); i >= 0 {
		rest := path[i+len(projectsMarker):]
		if j := strings.IndexByte(rest, '/'); j >= 0 {
			return path[:i+len(projectsMarker)] + "\x00" + rest[j+1:], true
		}
		return "", false
	}
	for _, dir := range []string{"/.codex/sessions/", "/.codex/archived_sessions/"} {
		if i := strings.Index(path, dir); i >= 0 {
			if base := filepath.Base(path); strings.HasPrefix(base, "rollout-") {
				return path[:i] + "/.codex\x00" + base, true
			}
		}
	}
	return "", false
}

// movedEntry finds the state entry of the path a newly seen file was moved
// from: same moveKey, gone from disk, and same(entry) holds. It returns that
// path and its entry, or a nil entry when there is none.
func movedEntry(state *ingestState, path string, same func(*fileState) bool) (string, *fileState) {
	key, ok := moveKey(path)
	if !ok {
		return "", nil
	}
	for p, s := range state.Files {
		if p == path {
			continue
		}
		if k, ok := moveKey(p); !ok || k != key {
			continue
		}
		if _, err := os.Lstat(p); !errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if same(s) {
			return p, s
		}
	}
	return "", nil
}

// movedFrom finds where a newly seen transcript was moved from: an entry
// whose sent bytes f starts with.
func movedFrom(state *ingestState, path string, f *os.File, size int64) (string, *fileState) {
	return movedEntry(state, path, func(s *fileState) bool {
		if s.Sum == "" || s.Offset <= 0 || size < s.Offset {
			return false
		}
		h, err := prefixSum(f, s.Offset)
		return err == nil && sumState(h) == s.Sum
	})
}

// adoptMoved carries the state of a moved file over to its new path abs, so
// nothing already stored is sent again: a file sent whole needs the same
// inode, size and mtime (a rename); a file sent by lines (home_lines,
// codex_lines) the same inode, and it goes on from the stored offset in the
// same generation. Transcripts go through movedFrom instead.
func adoptMoved(state *ingestState, abs string, d fs.DirEntry) {
	if state.Files[abs] != nil {
		return
	}
	fi, err := d.Info()
	if err != nil {
		return
	}
	sys, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return
	}
	size, mtime := fi.Size(), fi.ModTime().UnixNano()
	old, from := movedEntry(state, abs, func(s *fileState) bool {
		if s.Inode != sys.Ino {
			return false
		}
		if s.Gen != "" {
			return size >= s.Offset
		}
		return s.Size == size && s.MtimeNs == mtime
	})
	if from == nil {
		return
	}
	moved := *from
	if moved.Gen != "" {
		moved.Size = -1 // read on from Offset
	}
	delete(state.Files, old)
	state.Files[abs] = &moved
}

// prefixSum hashes the first n bytes of f.
func prefixSum(f *os.File, n int64) (hash.Hash, error) {
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	h := sha256.New()
	if _, err := io.CopyN(h, f, n); err != nil {
		return nil, err
	}
	return h, nil
}

// sumState is the hash's running state, base64, or "" for none.
func sumState(h hash.Hash) string {
	if h == nil {
		return ""
	}
	b, err := h.(encoding.BinaryMarshaler).MarshalBinary()
	if err != nil {
		return ""
	}
	return base64.StdEncoding.EncodeToString(b)
}

// parseEnvFile reads KEY=VALUE lines (the systemd EnvironmentFile shape).
func parseEnvFile(s string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(s, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v)-1] == v[0] {
			v = v[1 : len(v)-1]
		}
		out[strings.TrimSpace(k)] = v
	}
	return out
}
