package main

// `homelab claude-sessions refill`: sends again the transcript lines the
// store is missing, read from the live files on disk (infra#394).
//
// Until 2026-12-27 a session that moved back from a worktree project
// directory was read again from offset 0 under the dedup token its first
// batch had carried before the move, and ClickHouse dropped that whole
// batch, new lines included. That left a hole in the middle of five
// transcripts. The ingest only reads forward from its stored offset, so it
// never sends those bytes again; this verb does, once.
//
// For every transcript (os_user, session_id, agent_id, path below the project
// directory) it asks the store, as reader, where the stored lines leave a
// hole. It then reads exactly those bytes from the one live file with that
// name, checks that the stored lines on each side of the hole are what the
// file holds there, and inserts the lines in between as the ingest does.
// A transcript whose stored lines overlap (two different files with one
// session id, such as a copy Claude Code wrote into another project with a
// different cwd) is left alone, as is a name found under two project
// directories: neither says which file the hole belongs to.

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
)

// refillGapsSQL lists the holes of one user's transcripts: prev_off is the
// offset of the stored line before the hole (-1 for a hole at the start),
// gap_start the byte after it, gap_end the offset of the next stored line.
// A line's length on disk is its stored raw plus the base64 of each image cut
// out of it (ADR-0063).
const refillGapsSQL = `
WITH (SELECT CAST((groupArray(hash), groupArray(4 * intDiv(length(data) + 2, 3))), 'Map(FixedString(32), UInt64)') FROM claude.images) AS img_b64
SELECT session_id, agent_id, rel, g.1 AS prev_off, g.2 AS gap_start, g.3 AS gap_end
FROM (
  SELECT session_id, agent_id, rel,
    arraySort(x -> x.1, groupArray((toInt64(byte_offset), toInt64(byte_offset + len + 1)))) AS r,
    arrayMap(x -> x.1, r) AS starts, arrayMap(x -> x.2, r) AS ends
  FROM (
    SELECT session_id, agent_id, replaceRegexpOne(lines_store.file, '^.*/\\.claude/projects/[^/]+/', '') AS rel, byte_offset,
      any(length(raw) + arraySum(arrayMap(h -> img_b64[h], image_hashes))) AS len
    FROM claude.lines_store WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String})
    GROUP BY session_id, agent_id, rel, byte_offset)
  GROUP BY session_id, agent_id, rel
  HAVING NOT arrayExists((e, s) -> s < e, arrayPopBack(ends), arrayPopFront(starts)))
ARRAY JOIN arrayConcat(if(starts[1] > 0, [(toInt64(-1), toInt64(0), starts[1])], []),
  arrayFilter(t -> t.3 > t.2, arrayZip(arrayPopBack(starts), arrayPopBack(ends), arrayPopFront(starts)))) AS g
ORDER BY session_id, agent_id, rel, gap_start`

// refillEdgesSQL reads the stored lines on each side of one hole.
const refillEdgesSQL = `
WITH (SELECT CAST((groupArray(hash), groupArray(4 * intDiv(length(data) + 2, 3))), 'Map(FixedString(32), UInt64)') FROM claude.images
  WHERE hash IN (SELECT arrayJoin(image_hashes) FROM claude.lines_store
    WHERE os_user = {u:String} AND session_id = {s:String} AND agent_id = {a:String} AND byte_offset IN ({p:Int64}, {n:Int64}))) AS img_b64
SELECT byte_offset, any(empty(image_hashes)) AS plain,
  any(length(raw) + arraySum(arrayMap(h -> img_b64[h], image_hashes))) AS len,
  any(hex(SHA256(raw))) AS sha, any(formatDateTime(ts_hint, '%Y-%m-%dT%H:%i:%S.%fZ')) AS ts_hint
FROM claude.lines_store
WHERE os_user = {u:String} AND session_id = {s:String} AND agent_id = {a:String} AND byte_offset IN ({p:Int64}, {n:Int64})
  AND replaceRegexpOne(lines_store.file, '^.*/\\.claude/projects/[^/]+/', '') = {t:String}
GROUP BY byte_offset`

type refillGap struct {
	Session string `json:"session_id"`
	Agent   string `json:"agent_id"`
	Rel     string `json:"rel"`
	PrevOff int64  `json:"prev_off"`
	Start   int64  `json:"gap_start"`
	End     int64  `json:"gap_end"`
}

// refillEdge is a stored line next to a hole. Plain is a line with no image
// cut out, whose raw is the line on disk byte for byte, so Sha can be
// compared; for the others only the length can.
type refillEdge struct {
	Offset int64  `json:"byte_offset"`
	Plain  uint8  `json:"plain"`
	Len    int64  `json:"len"`
	Sha    string `json:"sha"`
	TsHint string `json:"ts_hint"`
}

type refillConfig struct {
	HomesRoot string
	OnlyUser  string
	Session   string
	DryRun    bool
	Reader    dbConn
	Ingest    dbConn
	Budget    int
	Out       io.Writer
}

type refillStats struct {
	Gaps, Filled, Skipped, Lines int
	Bytes                        int64
}

func runRefill(cfg refillConfig) (refillStats, error) {
	var st refillStats
	if cfg.Budget <= 0 {
		cfg.Budget = 8 << 20
	}
	homes, err := os.ReadDir(cfg.HomesRoot)
	if err != nil {
		return st, err
	}
	src := sqlSource{db: cfg.Reader}
	for _, h := range homes {
		user := h.Name()
		if !h.IsDir() || (cfg.OnlyUser != "" && user != cfg.OnlyUser) {
			continue
		}
		home := filepath.Join(cfg.HomesRoot, user)
		hfi, err := os.Lstat(home)
		if err != nil || !hfi.IsDir() {
			continue
		}
		owner := hfi.Sys().(*syscall.Stat_t).Uid
		gaps, err := queryRows[refillGap](src, refillGapsSQL, map[string]string{"u": user, "s": cfg.Session})
		if err != nil {
			return st, fmt.Errorf("listing the holes of %s: %w", user, err)
		}
		for _, g := range gaps {
			st.Gaps++
			n, why, err := refillOne(cfg, src, user, owner, home, g)
			if err != nil {
				return st, err
			}
			status := "filled"
			if why != "" {
				status = "skipped"
				st.Skipped++
			} else {
				st.Filled++
				st.Lines += n
				st.Bytes += g.End - g.Start
			}
			if cfg.DryRun && why == "" {
				status = "would-fill"
			}
			fmt.Fprintf(cfg.Out, "claude-sessions-refill user=%s session=%s agent=%q path=%s bytes=%d-%d (%d) status=%s lines=%d%s\n",
				user, g.Session, g.Agent, g.Rel, g.Start, g.End, g.End-g.Start, status, n, reasonSuffix(why))
		}
	}
	return st, nil
}

func reasonSuffix(why string) string {
	if why == "" {
		return ""
	}
	return " reason=" + strconv.Quote(why)
}

// refillOne fills one hole. A reason is returned for a hole it leaves alone;
// an error only for a store that failed.
func refillOne(cfg refillConfig, src sqlSource, user string, owner uint32, home string, g refillGap) (int, string, error) {
	projects := filepath.Join(home, ".claude", "projects")
	path, why := refillFindFile(projects, g.Rel)
	if why != "" {
		return 0, why, nil
	}
	info, ok := classifyTranscriptPath(projects, path)
	if !ok || info.Kind != kindTranscript || info.Session != g.Session || info.Agent != g.Agent {
		return 0, "the file on disk names another session or agent", nil
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return 0, "cannot open: " + err.Error(), nil
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || fi.Sys().(*syscall.Stat_t).Uid != owner {
		return 0, "not a regular file of the home's owner", nil
	}
	edges, err := queryRows[refillEdge](src, refillEdgesSQL, map[string]string{
		"u": user, "s": g.Session, "a": g.Agent, "t": g.Rel,
		"p": strconv.FormatInt(g.PrevOff, 10), "n": strconv.FormatInt(g.End, 10)})
	if err != nil {
		return 0, "", fmt.Errorf("reading the lines around %s %d-%d: %w", path, g.Start, g.End, err)
	}
	var prev, next *refillEdge
	for i := range edges {
		switch edges[i].Offset {
		case g.PrevOff:
			prev = &edges[i]
		case g.End:
			next = &edges[i]
		}
	}
	rows, why := refillRows(f, fi.Size(), user, path, info, g, prev, next)
	if why != "" {
		return 0, why, nil
	}
	if cfg.DryRun || len(rows) == 0 {
		return len(rows), "", nil
	}
	token := path + "@" + strconv.FormatUint(fi.Sys().(*syscall.Stat_t).Ino, 10) + ":refill"
	bt := newBatcher(cfg.Budget, func(tok string, body []byte) error {
		return cfg.Ingest.insert(insertLines, tok, body)
	})
	for _, r := range rows {
		if err := bt.add(token, r.off, r.row); err != nil {
			return 0, "", err
		}
	}
	if err := bt.flush(); err != nil {
		return 0, "", err
	}
	return len(rows), "", nil
}

// refillFindFile finds the one live file named rel below any project
// directory: the session may have moved since the hole was made.
func refillFindFile(projects, rel string) (string, string) {
	dirs, err := os.ReadDir(projects)
	if err != nil {
		return "", "no ~/.claude/projects"
	}
	var found []string
	for _, d := range dirs {
		if !d.IsDir() {
			continue
		}
		p := filepath.Join(projects, d.Name(), rel)
		if fi, err := os.Lstat(p); err == nil && fi.Mode().IsRegular() {
			found = append(found, p)
		}
	}
	switch len(found) {
	case 0:
		return "", "not on disk any more"
	case 1:
		return found[0], ""
	}
	return "", fmt.Sprintf("%d files with this name on disk", len(found))
}

type refillRow struct {
	off int64
	row []byte
}

// refillRows checks the file against the stored lines around the hole and
// returns the lines inside it as lines_in rows. The checks: the stored line
// before the hole is the file's line at prev_off and ends right at gap_start,
// the stored line after it is the file's line at gap_end, and the bytes in
// between are whole lines.
func refillRows(f io.ReaderAt, size int64, user, path string, info pathInfo, g refillGap, prev, next *refillEdge) ([]refillRow, string) {
	if g.End > size {
		return nil, "the file is shorter than the stored lines"
	}
	if next == nil {
		return nil, "the stored line after the hole was not found"
	}
	if why := refillCheckLine(f, size, g.End, next); why != "" {
		return nil, "line after the hole: " + why
	}
	hint := ""
	if g.PrevOff >= 0 {
		if prev == nil {
			return nil, "the stored line before the hole was not found"
		}
		if g.PrevOff+prev.Len+1 != g.Start {
			return nil, "the stored line before the hole does not end where the hole starts"
		}
		if why := refillCheckLine(f, size, g.PrevOff, prev); why != "" {
			return nil, "line before the hole: " + why
		}
		hint = prev.TsHint
	}
	var rows []refillRow
	end, _, err := readNewLines(io.NewSectionReader(f, g.Start, g.End-g.Start), g.Start, hint, func(off int64, line []byte, h string) error {
		row := lineRow{OsUser: user, Project: info.Project, SessionID: info.Session, AgentID: info.Agent,
			File: path, ByteOffset: off, Raw: string(line)}
		if h != "" {
			hv := h
			row.TsHint = &hv
		}
		b, err := json.Marshal(row)
		if err != nil {
			return err
		}
		rows = append(rows, refillRow{off: off, row: b})
		return nil
	})
	if err != nil {
		return nil, "reading the hole: " + err.Error()
	}
	if end != g.End {
		return nil, "the hole does not end on a line boundary"
	}
	return rows, ""
}

// refillCheckLine reports how the file's line at off differs from the stored
// line e, or "" when it matches.
func refillCheckLine(f io.ReaderAt, size, off int64, e *refillEdge) string {
	if off+e.Len+1 > size {
		return "the file ends inside it"
	}
	if off > 0 {
		b := make([]byte, 1)
		if _, err := f.ReadAt(b, off-1); err != nil || b[0] != '\n' {
			return "it does not start a line in the file"
		}
	}
	line, err := bufio.NewReader(io.NewSectionReader(f, off, e.Len+1)).ReadBytes('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return err.Error()
	}
	if int64(len(line)) != e.Len+1 || line[len(line)-1] != '\n' {
		return "its length differs"
	}
	if e.Plain != 0 {
		sum := sha256.Sum256(bytes.TrimSuffix(line, []byte("\n")))
		if !bytes.EqualFold([]byte(hex.EncodeToString(sum[:])), []byte(e.Sha)) {
			return "its content differs"
		}
	}
	return ""
}
