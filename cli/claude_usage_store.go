package main

// The aggregate `claude-usage` report reads what the claude-sessions store
// (ADR-0039) already holds and only the bytes the hourly ingest has not sent
// yet from disk. Reading every transcript in a window from disk cost 9-35 s
// for one day and 302 s (1.38 GB) for seven; the store answers the same
// figures in about a second, and a session's unsent tail is a few MB at most.
//
// The store is a cache here, never the authority: a session's stored figures
// are used only when the line the store last holds sits at the same byte
// offset on disk, with the same uuid. Anything else (no store credentials, the
// store down, a rewritten file, an ingest landing mid-query) reads that file,
// or every file, from disk as before. So the report covers the same files as
// the disk scan, with the same permissions: a user whose home this account
// cannot list is still reported as not included.

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"os"
	"reflect"
	"regexp"
	"strings"
	"time"
)

type sessionKey struct{ User, Session string }

// storedSession is what the store holds of one main transcript.
type storedSession struct {
	// EndOff is the byte offset of the last line the store holds, and
	// EndUUID that line's uuid ("" when the line has none).
	EndOff  int64
	EndUUID string
	// Counted says a stored line fell inside the window, so the file is a
	// session in it whatever its tail holds.
	Counted bool
	// Stats are the stored lines' figures inside the window.
	Stats *userStats
}

// sessionStore returns what the store holds of these users' sessions. A
// session it leaves out is read from disk.
type sessionStore func(users, sessions []string, since time.Time) (map[sessionKey]*storedSession, error)

func scanTranscriptsVia(roots []userRoot, since time.Time, store sessionStore) (*usageReport, error) {
	rep := &usageReport{
		Users: map[string]map[harness]*userStats{},
		Files: map[harness]int{harnessClaude: 0, harnessPi: 0},
		Since: since,
	}
	var files []claudeFile
	copies := map[sessionKey]int{}
	for _, root := range roots {
		if root.Pi {
			scanPi(rep, root.User, root.Home, since)
		}
		if root.Claude {
			files = append(files, claudeFiles(root, since, copies)...)
		}
	}
	stored := storedFor(files, copies, since, store)
	for _, f := range files {
		rep.Files[harnessClaude]++
		scanOneFile(rep, f, since, stored[sessionKey{f.User, f.Session}])
	}
	return rep, nil
}

// safeSessionName keeps a file name out of the SQL unless it is a plain
// session id; any other name is read from disk.
var safeSessionName = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)

// storedFor asks the store about the files' sessions. copies counts every
// main transcript of a session on disk, in the window or not. A session with
// two files on disk is left to the disk scan: the store keys lines by
// session, and a moved file keeps its byte offsets, so it cannot tell such
// copies apart.
func storedFor(files []claudeFile, copies map[sessionKey]int, since time.Time, store sessionStore) map[sessionKey]*storedSession {
	if store == nil || len(files) == 0 {
		return nil
	}
	userSet, sessionSet := map[string]bool{}, map[string]bool{}
	for _, f := range files {
		k := sessionKey{f.User, f.Session}
		if copies[k] == 1 && safeSessionName.MatchString(k.Session) {
			userSet[k.User], sessionSet[k.Session] = true, true
		}
	}
	if len(sessionSet) == 0 {
		return nil
	}
	stored, err := store(sortedKeys(userSet), sortedKeys(sessionSet), since)
	if err != nil {
		fmt.Fprintf(os.Stderr, "claude-usage: session store unavailable, reading transcripts from disk: %v\n", err)
		return nil
	}
	for k := range stored {
		if copies[k] != 1 {
			delete(stored, k)
		}
	}
	return stored
}

// tailAfter checks that the store's last line of the session starts at
// s.EndOff in fh, and returns a reader positioned just after it.
func tailAfter(fh *os.File, s *storedSession) (io.Reader, bool) {
	if s.EndOff < 0 {
		return nil, false
	}
	if s.EndOff > 0 {
		b := make([]byte, 1)
		if _, err := fh.ReadAt(b, s.EndOff-1); err != nil || b[0] != '\n' {
			return nil, false
		}
	}
	if _, err := fh.Seek(s.EndOff, io.SeekStart); err != nil {
		return nil, false
	}
	br := bufio.NewReaderSize(fh, 1<<20)
	line, err := br.ReadBytes('\n')
	// The ingest sends complete lines only, so the stored last line ends in
	// a newline on disk.
	if err != nil || lineUUID(line) != s.EndUUID {
		return nil, false
	}
	return br, true
}

// lineUUID is the uuid field of a transcript line, or "".
func lineUUID(line []byte) string {
	var v struct {
		UUID string `json:"uuid"`
	}
	_ = json.Unmarshal(line, &v)
	return v.UUID
}

// sinceLiteral renders since for SQL, rounded up to the millisecond. The
// store keeps timestamps to the millisecond, as transcripts write them, so
// ts >= the rounded value holds exactly when the disk scan's !ts.Before(since)
// does.
func sinceLiteral(since time.Time) string {
	t := since.UTC()
	if r := t.Truncate(time.Millisecond); r.Before(t) {
		t = r.Add(time.Millisecond)
	}
	return t.Format("2006-01-02 15:04:05.000")
}

func sqlStrings(xs []string) string {
	q := make([]string, len(xs))
	for i, x := range xs {
		q[i] = "'" + strings.NewReplacer(`\`, `\\`, `'`, `\'`).Replace(x) + "'"
	}
	return strings.Join(q, ",")
}

// usageSessionsSQL sums each session's stored lines the way scanClaudeLines
// sums disk lines. w is "inside the window": a line with its own timestamp at
// or after since. A line without one counts toward Counted wherever it is, as
// on disk. Grouping by byte offset drops the copies a move between project
// directories left before 2026-12-27: a moved file keeps its byte offsets.
// Three marks send a session to the disk scan instead, each a difference a
// full comparison against disk found or could find:
//   - conflict: two different lines at one offset (a file rewritten with other
//     content and sent again from 0);
//   - gaps: the stored lines do not cover the file from byte 0 to the last one
//     without a hole (lines the ingest never sent; seen on two sessions that
//     moved between worktrees). A line's length on disk is its stored raw plus
//     the base64 of the images cut out of it;
//   - unparsed: a stored line ClickHouse could not read as JSON, which the disk
//     scan counts as skipped (seen where two writes interleaved in one line).
const usageSessionsSQL = `
WITH (SELECT CAST((groupArray(hash), groupArray(4 * intDiv(length(data) + 2, 3))), 'Map(FixedString(32), UInt64)')
  FROM claude.images WHERE hash IN (SELECT arrayJoin(image_hashes) FROM claude.lines_store
    WHERE agent_id = '' AND os_user IN (%[1]s) AND session_id IN (%[2]s))) AS img_b64
SELECT os_user, session_id,
  max(byte_offset) AS end_off,
  argMax(l_uuid, byte_offset) AS end_uuid,
  countIf(w OR NOT l_own_ts) > 0 AS counted,
  countIf(w AND l_type = 'user') AS turns,
  sumIf(l_in, w AND l_type = 'assistant') AS input_tokens,
  sumIf(l_out, w AND l_type = 'assistant') AS output_tokens,
  sumIf(l_cr, w AND l_type = 'assistant') AS cache_read_tokens,
  sumIf(l_cw, w AND l_type = 'assistant') AS cache_write_tokens,
  CAST(sumMapIf([toString(l_model)], [toUInt64(1)], w AND l_type = 'assistant' AND l_model != '') AS Map(String, UInt64)) AS models,
  minIf(l_ts, w) AS first_seen,
  maxIf(l_ts, w) AS last_seen,
  max(variants) > 1 AS conflict,
  countIf(nxt != 0 AND nxt != byte_offset + l_len + 1) + (min(byte_offset) != 0) AS gaps,
  countIf(l_type = '') AS unparsed
FROM (
  SELECT *, leadInFrame(byte_offset) OVER (PARTITION BY os_user, session_id ORDER BY byte_offset
    ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) AS nxt
  FROM (
    SELECT os_user, session_id, byte_offset,
      any(uuid) AS l_uuid, any(has_own_ts) AS l_own_ts, any(type) AS l_type, any(model) AS l_model, any(ts) AS l_ts,
      any(input_tokens) AS l_in, any(output_tokens) AS l_out,
      any(cache_read_tokens) AS l_cr, any(cache_creation_tokens) AS l_cw,
      l_own_ts AND %[3]s AS w,
      uniqExact(uuid, type, ts) AS variants,
      any(length(raw) + arraySum(arrayMap(h -> img_b64[h], image_hashes))) AS l_len
    FROM claude.lines_store
    WHERE agent_id = '' AND os_user IN (%[1]s) AND session_id IN (%[2]s)
    GROUP BY os_user, session_id, byte_offset
  )
)
GROUP BY os_user, session_id
FORMAT JSONEachRow`

// usageToolsSQL counts the tool_use blocks of the stored assistant lines
// inside the window. It reads raw, so it reads only the window; claude.blocks
// would be faster but holds fewer tool_use rows than the lines do for some
// sessions. max_off is checked against end_off: a session that grew between
// the two queries is read from disk.
const usageToolsSQL = `
SELECT os_user, session_id, max(byte_offset) AS max_off,
  CAST(sumMap(names, arrayMap(n -> toUInt64(1), names)) AS Map(String, UInt64)) AS tools
FROM (
  SELECT os_user, session_id, byte_offset,
    arrayMap(b -> JSONExtractString(b, 'name'),
      arrayFilter(b -> JSONExtractString(b, 'type') = 'tool_use' AND JSONExtractString(b, 'name') != '',
        JSONExtractArrayRaw(raw, 'message', 'content'))) AS names
  FROM claude.lines_store
  WHERE agent_id = '' AND os_user IN (%[1]s) AND session_id IN (%[2]s)
    AND type = 'assistant' AND has_own_ts AND %[3]s
  LIMIT 1 BY os_user, session_id, byte_offset
)
GROUP BY os_user, session_id
FORMAT JSONEachRow`

type usageSessionRow struct {
	User             string         `json:"os_user"`
	Session          string         `json:"session_id"`
	EndOff           int64          `json:"end_off"`
	EndUUID          string         `json:"end_uuid"`
	Counted          int            `json:"counted"`
	Turns            int            `json:"turns"`
	InputTokens      int            `json:"input_tokens"`
	OutputTokens     int            `json:"output_tokens"`
	CacheReadTokens  int            `json:"cache_read_tokens"`
	CacheWriteTokens int            `json:"cache_write_tokens"`
	Models           map[string]int `json:"models"`
	FirstSeen        time.Time      `json:"first_seen"`
	LastSeen         time.Time      `json:"last_seen"`
	Tools            map[string]int `json:"tools"`
	MaxOff           int64          `json:"max_off"`
	Conflict         int            `json:"conflict"`
	Gaps             int            `json:"gaps"`
	Unparsed         int            `json:"unparsed"`
}

// usageQueryTimeout bounds each store query; past it the report falls back
// to disk rather than wait out the 5-minute ingest client timeout.
const usageQueryTimeout = 30 * time.Second

// sessionsStoreFor is the live store, or nil when this account has no store
// credentials (the store is admin-only): those users get the disk scan.
func sessionsStoreFor() sessionStore {
	c, err := sessionsConn("reader")
	if err != nil {
		if !errors.Is(err, fs.ErrPermission) && !strings.Contains(err.Error(), "admins only") {
			fmt.Fprintf(os.Stderr, "claude-usage: no session store (%v), reading transcripts from disk\n", err)
		}
		return nil
	}
	c.Timeout = usageQueryTimeout
	return func(users, sessions []string, since time.Time) (map[sessionKey]*storedSession, error) {
		window := func(col string) string {
			if since.IsZero() {
				return "1"
			}
			return col + " >= toDateTime64('" + sinceLiteral(since) + "', 3, 'UTC')"
		}
		u, s := sqlStrings(users), sqlStrings(sessions)
		rows, err := storeUsageQuery(c, fmt.Sprintf(usageSessionsSQL, u, s, window("l_ts")))
		if err != nil {
			return nil, err
		}
		out := map[sessionKey]*storedSession{}
		for _, r := range rows {
			if r.Conflict != 0 || r.Gaps != 0 || r.Unparsed != 0 {
				continue
			}
			st := newUserStats()
			st.Turns, st.InputTokens, st.OutputTokens = r.Turns, r.InputTokens, r.OutputTokens
			st.CacheReadTokens, st.CacheWriteTokens = r.CacheReadTokens, r.CacheWriteTokens
			for k, v := range r.Models {
				st.Models[k] = v
			}
			// minIf/maxIf over no rows is the epoch.
			if r.FirstSeen.Unix() > 0 {
				st.FirstSeen, st.LastSeen = r.FirstSeen, r.LastSeen
			}
			out[sessionKey{r.User, r.Session}] = &storedSession{EndOff: r.EndOff, EndUUID: r.EndUUID, Counted: r.Counted != 0, Stats: st}
		}
		tools, err := storeUsageQuery(c, fmt.Sprintf(usageToolsSQL, u, s, window("ts")))
		if err != nil {
			return nil, err
		}
		for _, r := range tools {
			k := sessionKey{r.User, r.Session}
			ss := out[k]
			if ss == nil {
				continue
			}
			if r.MaxOff > ss.EndOff {
				delete(out, k)
				continue
			}
			for name, n := range r.Tools {
				ss.Stats.Tools[name] += n
				ss.Stats.ToolCalls += n
			}
		}
		return out, nil
	}
}

func storeUsageQuery(c dbConn, q string) ([]usageSessionRow, error) {
	s := url.Values{}
	s.Set("output_format_json_quote_64bit_integers", "0")
	s.Set("date_time_output_format", "iso")
	// The query goes in the body: the session list can run to ~100 KB.
	out, err := c.do("", s, strings.NewReader(q), false)
	if err != nil {
		return nil, err
	}
	var rows []usageSessionRow
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if line == "" {
			continue
		}
		var r usageSessionRow
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			return nil, fmt.Errorf("reading the store's answer: %w", err)
		}
		rows = append(rows, r)
	}
	return rows, nil
}

// verifyStore compares, file by file, the report's store+tail figures with a
// whole-file disk read and prints every file that differs. A file appended
// to while it was compared can differ for that reason alone and is counted
// apart. Hidden flag: claude-usage --verify [--since ...] [--user ...].
func verifyStore(roots []userRoot, since time.Time, store sessionStore) int {
	var files []claudeFile
	copies := map[sessionKey]int{}
	for _, r := range roots {
		if r.Claude {
			files = append(files, claudeFiles(r, since, copies)...)
		}
	}
	stored := storedFor(files, copies, since, store)
	same, writing, differ, viaStore := 0, 0, 0, 0
	for _, f := range files {
		before, _ := os.Stat(f.Path)
		s := stored[sessionKey{f.User, f.Session}]
		a := &usageReport{Users: map[string]map[harness]*userStats{}}
		scanOneFile(a, f, since, s)
		b := &usageReport{Users: map[string]map[harness]*userStats{}}
		scanOneFile(b, f, since, nil)
		if s != nil {
			viaStore++
		}
		after, _ := os.Stat(f.Path)
		switch {
		case reflect.DeepEqual(a.Users, b.Users) && a.Skipped == b.Skipped:
			same++
		case before == nil || after == nil || !before.ModTime().Equal(after.ModTime()) || before.ModTime().After(time.Now().Add(-time.Minute)):
			writing++
		default:
			differ++
			fmt.Printf("DIFF %s %s stored=%v\n  store+tail %+v\n  disk       %+v\n", f.User, f.Path, s != nil, a.Users[f.User][harnessClaude], b.Users[f.User][harnessClaude])
		}
	}
	fmt.Printf("files=%d identical=%d differ=%d being_written=%d from_store=%d\n", len(files), same, differ, writing, viaStore)
	return differ
}
