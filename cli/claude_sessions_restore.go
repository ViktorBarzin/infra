package main

// `homelab claude-sessions restore`: write a user's ~/.claude, ~/.codex and
// ~/.pi/agent back from the session store, so `claude --resume` (and `codex
// resume`, and Pi's session picker) work on a rebuilt devvm
// (docs/plans/2026-11-11-disposable-devvm.md, ADR-0051).
//
// It writes transcripts and subagent transcripts (claude.lines, a view that
// puts the stored images back, ADR-0063), their side
// files (claude.files), Codex rollouts (claude.codex_lines), Pi session files
// (claude.pi_lines), and the rest of the three directories (claude.home_files
// and claude.home_lines). Files that already exist are left alone unless
// --force. A settings file the ingest redacted is written under its real name
// without the redacted keys (provisioning fills the secrets back in from
// Vault). When the real file is already there, the stored copy goes beside it
// as <name>.from-store; --rebuild merges it in instead.
//
// It reads with the reader account, whose results are capped (100,000 rows,
// 200 MB, cut silently). Every query here is a keyset page well under the
// caps, so a cut page only means one more query. Line files are paged by
// byte_offset up to the last offset the store holds (linePage), and runs of
// small transcripts of one session share a query (readTranscripts).

import (
	"archive/tar"
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net/url"
	"os"
	"os/user"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type storedRef struct {
	Path    string `json:"path"`
	Session string `json:"session_id"`
	Agent   string `json:"agent_id"`
	// Tail is a transcript's path below its project directory, which names
	// it across moves: agent_id alone does not, every workflow run's
	// journal.jsonl has agent_id "journal".
	Tail       string `json:"tail"`
	Generation string `json:"generation"`
	MtimeMs    int64  `json:"mtime_ms"`
	// Last is the offset of the file's last stored line and Lines how many
	// lines the store holds for it (of the generation read). Paging stops at
	// Last instead of asking for one more, empty, page, and every restored
	// line file is checked against both (lineJoiner.check).
	Last  uint64 `json:"last_offset"`
	Lines uint64 `json:"line_count"`
}

// storedLine is one line of a line file; Agent and Tail name its transcript
// when one query reads several (sqlSource.transcriptLines).
type storedLine struct {
	Agent  string `json:"agent_id"`
	Tail   string `json:"tail"`
	Offset uint64 `json:"byte_offset"`
	Raw    string `json:"raw"`
}

// linePage bounds one query for line files: rows under the reader's 100,000
// row cap, and bytes of the original file (byte_offset counts them, images
// included) well under its 200 MB result cap. Every query against
// claude.lines reads the raw column of the whole session, however few rows it
// returns (a file's lines are spread among the session's other lines), so a
// restore costs about one such read per query: pages are as large as the caps
// allow.
var linePage = struct {
	rows  int
	bytes uint64
}{rows: 50000, bytes: 32 << 20}

type storedFile struct {
	Path     string `json:"path"`
	MtimeMs  int64  `json:"mtime_ms"`
	Mode     uint32 `json:"mode"`
	Encoding string `json:"encoding"`
	Redacted bool   `json:"redacted"`
	Content  string `json:"content"`
}

// restoreSource is the store as restore sees it; sqlSource is the real one.
type restoreSource interface {
	transcriptFiles(user, session string) ([]storedRef, error)
	// transcriptLines reads the lines at offsets [from, to) of files, all of
	// one session, sorted by file and offset.
	transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error)
	sideFiles(user, session, after string, limit int) ([]storedFile, error)
	homeFiles(user, session, after string, limit int) ([]storedFile, error)
	homeLineFiles(user, session string) ([]storedRef, error)
	homeLines(user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error)
	agentLineFiles(t agentLinesTable, user, session string) ([]storedRef, error)
	agentLines(t agentLinesTable, user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error)
}

// agentLinesTable is a per-harness line table. sqlSource puts it into the
// query text, so it only ever holds one of the consts below.
type agentLinesTable string

const (
	codexLinesTable agentLinesTable = "claude.codex_lines"
	piLinesTable    agentLinesTable = "claude.pi_lines"
)

// restoreSink writes one file; it returns false when the file was left alone
// because it already exists.
type restoreSink interface {
	put(rel string, mode fs.FileMode, mtime time.Time, content []byte) (bool, error)
}

// settingsKeeper is a sink that takes a redacted settings file whose real
// name already exists itself (the rebuild merges it in), instead of restore
// writing it beside as <name>.from-store.
type settingsKeeper interface {
	keepSettings(rel string, mode fs.FileMode, content []byte)
}

type restoreStats struct {
	Written int
	Skipped int // already there
	Omitted int // over the ingest size cap, stored without content
	Refused int // a stored path outside .claude/, .codex/ or .pi/agent/
	Bytes   int64
	// Redacted names settings files written without their secret keys.
	Redacted []string
	// Beside names stored settings files written as <name>.from-store,
	// because the real file was there already: merge by hand.
	Beside []string
	// Gapped names line files with bytes missing between two stored lines:
	// they are written as stored, with the missing lines left out.
	Gapped []string
	// Files is every file handed to the sink, for the rebuild's ingest state.
	Files []restoredFile
}

// restoredFile is one file restore wrote, as the ingest state needs it.
type restoredFile struct {
	Rel   string
	Size  int64
	Mtime time.Time
	Gen   string // the stored generation of a home_lines, codex_lines or pi_lines file
}

// safeRel accepts only a clean relative path inside .claude/, .codex/ or
// .pi/agent/ (not the rest of .pi/).
func safeRel(rel string) bool {
	if rel == "" || path.IsAbs(rel) || path.Clean(rel) != rel {
		return false
	}
	for _, p := range strings.Split(rel, "/") {
		if p == ".." || p == "." || p == "" {
			return false
		}
	}
	for _, x := range homeExtraFiles {
		if rel == x {
			return true
		}
	}
	return strings.HasPrefix(rel, ".claude/") || strings.HasPrefix(rel, ".codex/") || strings.HasPrefix(rel, ".pi/agent/")
}

// transcriptRel maps a stored absolute transcript path (/home/<user>/.claude/...)
// to its path relative to the home directory.
func transcriptRel(user, abs string) string {
	marker := "/" + user + "/.claude/"
	i := strings.Index(abs, marker)
	if i < 0 {
		return ""
	}
	rel := abs[i+len(user)+2:]
	if !safeRel(rel) {
		return ""
	}
	return rel
}

func msTime(ms int64) time.Time {
	if ms <= 0 {
		return time.Now()
	}
	return time.UnixMilli(ms)
}

func (st *restoreStats) put(sink restoreSink, rel string, mode fs.FileMode, mtime time.Time, content []byte) error {
	return st.putGen(sink, rel, "", mode, mtime, content)
}

// putSettings writes a redacted settings file under its real name with the
// redacted keys left out. If the real file is there already, a
// settingsKeeper sink takes it; any other sink gets it as <name>.from-store.
func (st *restoreStats) putSettings(sink restoreSink, f storedFile, content []byte) error {
	clean := withoutRedacted(path.Base(f.Path), content)
	before := st.Written
	if err := st.put(sink, f.Path, fileMode(f.Mode), msTime(f.MtimeMs), clean); err != nil {
		return err
	}
	if st.Written > before || !safeRel(f.Path) {
		st.Redacted = append(st.Redacted, f.Path)
		return nil
	}
	if k, ok := sink.(settingsKeeper); ok {
		k.keepSettings(f.Path, fileMode(f.Mode), clean)
		return nil
	}
	if d, ok := sink.(*dirSink); ok {
		if b, err := os.ReadFile(filepath.Join(d.root, filepath.FromSlash(f.Path))); err == nil && bytes.Equal(b, clean) {
			return nil // restored by an earlier run
		}
	}
	beside := f.Path + ".from-store"
	st.Beside = append(st.Beside, beside)
	return st.put(sink, beside, fileMode(f.Mode), msTime(f.MtimeMs), clean)
}

func (st *restoreStats) putGen(sink restoreSink, rel, gen string, mode fs.FileMode, mtime time.Time, content []byte) error {
	if !safeRel(rel) {
		st.Refused++
		return nil
	}
	ok, err := sink.put(rel, mode, mtime, content)
	if err != nil {
		return fmt.Errorf("%s: %w", rel, err)
	}
	if ok {
		st.Written++
		st.Bytes += int64(len(content))
		st.Files = append(st.Files, restoredFile{Rel: rel, Size: int64(len(content)), Mtime: mtime, Gen: gen})
	} else {
		st.Skipped++
	}
	return nil
}

// lineJoiner joins a line file's stored lines, in offset order, back
// together, up to the file's Last offset (lines stored after the file list
// was read are left for the next restore). It also counts how many bytes
// are missing: each stored line should start where the one before it ended,
// and the ingest never skips a line that is not blank, so a jump means lines
// the store does not hold.
type lineJoiner struct {
	ref     storedRef
	buf     bytes.Buffer
	next    uint64
	missing int64
	lines   uint64
	last    uint64
}

func (j *lineJoiner) add(r storedLine) {
	if r.Offset > j.ref.Last || (j.lines > 0 && r.Offset <= j.last) {
		return
	}
	if r.Offset > j.next {
		j.missing += int64(r.Offset - j.next)
	}
	j.buf.WriteString(r.Raw)
	j.buf.WriteByte('\n')
	j.next = r.Offset + uint64(len(r.Raw)) + 1
	j.lines++
	j.last = r.Offset
}

// check fails unless the joined file has every line the store holds for it,
// up to the same last offset: a line lost between the store and the file
// (a page cut short, a paging bug) stops the restore, naming the file,
// instead of being written as a file with a hole in it.
func (j *lineJoiner) check() error {
	if j.lines == j.ref.Lines && j.last == j.ref.Last {
		return nil
	}
	return fmt.Errorf("%s: read %d lines ending at offset %d, the store holds %d ending at %d; restore stopped before writing it",
		j.ref.Path, j.lines, j.last, j.ref.Lines, j.ref.Last)
}

// collectLines pages through one line file up to its last stored offset,
// linePage.bytes of the file at a time, and checks it (lineJoiner.check).
func collectLines(page func(from, to uint64) ([]storedLine, error), ref storedRef) ([]byte, int64, error) {
	j := lineJoiner{ref: ref}
	for from := uint64(0); from <= ref.Last; {
		to := from + linePage.bytes
		rows, err := page(from, to)
		if err != nil {
			return nil, 0, err
		}
		if len(rows) == 0 {
			from = to // missing lines span the whole page
			continue
		}
		for _, r := range rows {
			j.add(r)
		}
		from = rows[len(rows)-1].Offset + 1 // a page cut at the row cap goes on from there
	}
	if err := j.check(); err != nil {
		return nil, 0, err
	}
	return j.buf.Bytes(), j.missing, nil
}

// readTranscripts reads transcripts in order and hands each to put. A run of
// small files of one session is read with one query, which costs about what
// a query for one of them does (linePage); a file larger than a page is paged
// on its own. A file that does not pass lineJoiner.check from a shared query
// (the result was cut at a cap) is read again on its own, and fails the
// restore if it still does not.
func readTranscripts(src restoreSource, user string, refs []storedRef, put func(ref storedRef, content []byte, missing int64) error) error {
	alone := func(ref storedRef) error {
		content, missing, err := collectLines(func(from, to uint64) ([]storedLine, error) {
			return src.transcriptLines(user, []storedRef{ref}, from, to, linePage.rows)
		}, ref)
		if err != nil {
			return err
		}
		return put(ref, content, missing)
	}
	for i := 0; i < len(refs); {
		j, rows, size := i, uint64(0), uint64(0)
		for j < len(refs) && refs[j].Session == refs[i].Session &&
			rows+refs[j].Lines <= uint64(linePage.rows) && size+refs[j].Last < linePage.bytes {
			rows += refs[j].Lines
			size += refs[j].Last
			j++
		}
		if j <= i+1 {
			if err := alone(refs[i]); err != nil {
				return err
			}
			i++
			continue
		}
		batch := refs[i:j]
		got, err := src.transcriptLines(user, batch, 0, math.MaxUint64, linePage.rows)
		if err != nil {
			return err
		}
		byFile := map[[2]string][]storedLine{}
		for _, r := range got {
			k := [2]string{r.Agent, r.Tail}
			byFile[k] = append(byFile[k], r)
		}
		for _, ref := range batch {
			jn := lineJoiner{ref: ref}
			for _, r := range byFile[[2]string{ref.Agent, ref.Tail}] {
				jn.add(r)
			}
			if jn.check() != nil {
				if err := alone(ref); err != nil {
					return err
				}
				continue
			}
			if err := put(ref, jn.buf.Bytes(), jn.missing); err != nil {
				return err
			}
		}
		i = j
	}
	return nil
}

func (st *restoreStats) noteGap(rel string, missing int64) {
	if missing > 0 {
		st.Gapped = append(st.Gapped, fmt.Sprintf("%s (%d bytes missing)", rel, missing))
	}
}

func decodeStored(f storedFile) ([]byte, bool) {
	switch f.Encoding {
	case "base64":
		b, err := base64.StdEncoding.DecodeString(f.Content)
		return b, err == nil
	case "omitted":
		return nil, false
	}
	return []byte(f.Content), true
}

func fileMode(m uint32) fs.FileMode {
	if m == 0 {
		return 0o600
	}
	return fs.FileMode(m) & fs.ModePerm
}

// sessionRelocator returns a function that moves a path under
// .claude/projects/<project>/ to the project directory the session's
// transcript is restored to. Claude Code moves all of a session's files
// together when the session enters or leaves a worktree, and the store keeps
// each file under the path it was first sent from (the ingest follows the
// move without sending it again), so a session's files can sit under several
// projects in the store. Paths of other sessions, and other paths, are
// returned as they are.
func sessionRelocator(user string, transcripts []storedRef) func(rel string) string {
	const prefix = ".claude/projects/"
	current := map[string]string{}
	for _, ref := range transcripts {
		rel := transcriptRel(user, ref.Path)
		proj, _, ok := strings.Cut(strings.TrimPrefix(rel, prefix), "/")
		if !ok || !strings.HasPrefix(rel, prefix) {
			continue
		}
		if _, seen := current[ref.Session]; !seen || ref.Agent == "" {
			current[ref.Session] = proj
		}
	}
	return func(rel string) string {
		rest, ok := strings.CutPrefix(rel, prefix)
		if !ok {
			return rel
		}
		proj, sub, ok := strings.Cut(rest, "/")
		if !ok {
			return rel
		}
		sess, _, _ := strings.Cut(sub, "/")
		sess = strings.TrimSuffix(sess, ".jsonl")
		if cur, ok := current[sess]; ok && cur != proj {
			return prefix + cur + "/" + sub
		}
		return rel
	}
}

// runRestore writes everything the store holds for user (or for one session)
// into sink. pageRows bounds each query.
func runRestore(src restoreSource, user, session string, sink restoreSink, pageRows int) (restoreStats, error) {
	var st restoreStats
	if pageRows <= 0 {
		pageRows = 500
	}
	// Transcripts first, for where each session is now: a session's other
	// files are written next to it (relocate).
	transcripts, err := src.transcriptFiles(user, session)
	if err != nil {
		return st, err
	}
	relocate := sessionRelocator(user, transcripts)
	// Paths home_files holds, so a binary tool result's base64 copy there
	// wins over its lossy text copy in claude.files.
	inHomeFiles := map[string]bool{}
	// Whole home files: plans, tasks, file-history, settings, ...
	for after := ""; ; {
		rows, err := src.homeFiles(user, session, after, pageRows)
		if err != nil {
			return st, err
		}
		if len(rows) == 0 {
			break
		}
		for _, f := range rows {
			after = f.Path
			f.Path = relocate(f.Path)
			inHomeFiles[f.Path] = true
			content, ok := decodeStored(f)
			if !ok {
				st.Omitted++
				continue
			}
			if f.Redacted {
				if err := st.putSettings(sink, f, content); err != nil {
					return st, err
				}
				continue
			}
			if err := st.put(sink, f.Path, fileMode(f.Mode), msTime(f.MtimeMs), content); err != nil {
				return st, err
			}
		}
	}
	// Codex rollouts and Pi session files, each from its own table. A path
	// written here is skipped in home_lines below: until the backfill's
	// DELETE has run, a rollout is in both tables.
	inAgentLines := map[string]bool{}
	for _, t := range []agentLinesTable{codexLinesTable, piLinesTable} {
		refs, err := src.agentLineFiles(t, user, session)
		if err != nil {
			return st, err
		}
		for _, ref := range refs {
			content, missing, err := collectLines(func(from, to uint64) ([]storedLine, error) {
				return src.agentLines(t, user, ref, from, to, linePage.rows)
			}, ref)
			if err != nil {
				return st, err
			}
			st.noteGap(ref.Path, missing)
			if err := st.putGen(sink, ref.Path, ref.Generation, 0o600, msTime(ref.MtimeMs), content); err != nil {
				return st, err
			}
			inAgentLines[ref.Path] = true
		}
	}
	// Append-only home files: history.jsonl, Codex session_index.jsonl, Pi
	// subagent-artifacts transcripts.
	refs, err := src.homeLineFiles(user, session)
	if err != nil {
		return st, err
	}
	for _, ref := range refs {
		if inAgentLines[ref.Path] {
			continue
		}
		content, missing, err := collectLines(func(from, to uint64) ([]storedLine, error) {
			return src.homeLines(user, ref, from, to, linePage.rows)
		}, ref)
		if err != nil {
			return st, err
		}
		st.noteGap(ref.Path, missing)
		if err := st.putGen(sink, ref.Path, ref.Generation, 0o600, msTime(ref.MtimeMs), content); err != nil {
			return st, err
		}
	}
	// Side files: tool results and subagent metadata.
	for after := ""; ; {
		rows, err := src.sideFiles(user, session, after, pageRows)
		if err != nil {
			return st, err
		}
		if len(rows) == 0 {
			break
		}
		for _, f := range rows {
			after = f.Path
			rel := relocate(transcriptRel(user, f.Path))
			if rel == "" {
				st.Refused++
				continue
			}
			if inHomeFiles[rel] {
				continue
			}
			if err := st.put(sink, rel, 0o600, msTime(f.MtimeMs), []byte(f.Content)); err != nil {
				return st, err
			}
		}
	}
	// Transcripts, main and subagent.
	var wanted []storedRef
	for _, ref := range transcripts {
		if transcriptRel(user, ref.Path) == "" {
			st.Refused++
			continue
		}
		wanted = append(wanted, ref)
	}
	err = readTranscripts(src, user, wanted, func(ref storedRef, content []byte, missing int64) error {
		rel := relocate(transcriptRel(user, ref.Path))
		st.noteGap(rel, missing)
		return st.put(sink, rel, 0o600, msTime(ref.MtimeMs), content)
	})
	return st, err
}

// pathsSource restores only the named home files (--path): no transcripts,
// no side files. The SQL source filters in the query too (sqlSource.paths),
// so a one-file restore does not page through a whole home.
type pathsSource struct {
	restoreSource
	paths map[string]bool
}

func onlyPaths(src restoreSource, paths []string) restoreSource {
	m := map[string]bool{}
	for _, p := range paths {
		m[p] = true
	}
	if s, ok := src.(sqlSource); ok {
		s.paths = paths
		src = s
	}
	return pathsSource{restoreSource: src, paths: m}
}

func (p pathsSource) transcriptFiles(string, string) ([]storedRef, error) { return nil, nil }
func (p pathsSource) sideFiles(string, string, string, int) ([]storedFile, error) {
	return nil, nil
}

func (p pathsSource) homeFiles(user, session, after string, limit int) ([]storedFile, error) {
	for {
		rows, err := p.restoreSource.homeFiles(user, session, after, limit)
		if err != nil || len(rows) == 0 {
			return nil, err
		}
		var out []storedFile
		for _, r := range rows {
			if p.paths[r.Path] {
				out = append(out, r)
			}
		}
		if len(out) > 0 {
			return out, nil
		}
		after = rows[len(rows)-1].Path
	}
}

func (p pathsSource) homeLineFiles(user, session string) ([]storedRef, error) {
	refs, err := p.restoreSource.homeLineFiles(user, session)
	return p.only(refs), err
}

func (p pathsSource) agentLineFiles(t agentLinesTable, user, session string) ([]storedRef, error) {
	refs, err := p.restoreSource.agentLineFiles(t, user, session)
	return p.only(refs), err
}

func (p pathsSource) only(refs []storedRef) []storedRef {
	var out []storedRef
	for _, r := range refs {
		if p.paths[r.Path] {
			out = append(out, r)
		}
	}
	return out
}

// ---- sinks -----------------------------------------------------------------

// dirSink writes into a home directory as the user running the command.
type dirSink struct {
	root  string
	force bool
}

func (d *dirSink) put(rel string, mode fs.FileMode, mtime time.Time, content []byte) (bool, error) {
	p := filepath.Join(d.root, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return false, err
	}
	flags := os.O_WRONLY | os.O_CREATE | syscall.O_NOFOLLOW
	if d.force {
		flags |= os.O_TRUNC
	} else {
		flags |= os.O_EXCL
	}
	f, err := os.OpenFile(p, flags, mode)
	if errors.Is(err, fs.ErrExist) && !d.force {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if _, err := f.Write(content); err != nil {
		f.Close()
		return false, err
	}
	if err := f.Chmod(mode); err != nil {
		f.Close()
		return false, err
	}
	if err := f.Close(); err != nil {
		return false, err
	}
	return true, os.Chtimes(p, mtime, mtime)
}

// tarSink writes a tar stream, for restoring into another user's home:
// extracting it as that user (runuser ... tar -x) keeps root's hands off a
// directory the user controls.
type tarSink struct {
	tw   *tar.Writer
	dirs map[string]bool
}

func newTarSink(w io.Writer) *tarSink { return &tarSink{tw: tar.NewWriter(w), dirs: map[string]bool{}} }

func (t *tarSink) put(rel string, mode fs.FileMode, mtime time.Time, content []byte) (bool, error) {
	var parents []string
	for d := path.Dir(rel); d != "." && !t.dirs[d]; d = path.Dir(d) {
		parents = append(parents, d)
	}
	for i := len(parents) - 1; i >= 0; i-- {
		t.dirs[parents[i]] = true
		if err := t.tw.WriteHeader(&tar.Header{Name: parents[i] + "/", Typeflag: tar.TypeDir, Mode: 0o700, ModTime: mtime, Format: tar.FormatPAX}); err != nil {
			return false, err
		}
	}
	h := &tar.Header{Name: rel, Typeflag: tar.TypeReg, Mode: int64(mode), Size: int64(len(content)), ModTime: mtime, Format: tar.FormatPAX}
	if err := t.tw.WriteHeader(h); err != nil {
		return false, err
	}
	_, err := t.tw.Write(content)
	return err == nil, err
}

func (t *tarSink) Close() error { return t.tw.Close() }

// ---- the ClickHouse source -------------------------------------------------

type sqlSource struct {
	db    dbConn
	paths []string // only these home files (--path); empty means all
}

// chString quotes s as a ClickHouse string literal, for array parameters.
func chString(s string) string {
	return "'" + strings.NewReplacer(`\`, `\\`, `'`, `\'`).Replace(s) + "'"
}

// pathFilter is the SQL condition and parameter for sqlSource.paths.
func (s sqlSource) pathFilter(params map[string]string) string {
	if len(s.paths) == 0 {
		return ""
	}
	q := make([]string, len(s.paths))
	for i, p := range s.paths {
		q[i] = chString(p)
	}
	params["only"] = "[" + strings.Join(q, ",") + "]"
	return " AND has({only:Array(String)}, path)"
}

func (s sqlSource) query(q string, params map[string]string, each func(line []byte) error) error {
	v := url.Values{}
	v.Set("output_format_json_quote_64bit_integers", "0")
	for k, p := range params {
		v.Set("param_"+k, p)
	}
	out, err := s.db.do(q+" FORMAT JSONEachRow", v, nil, false)
	if err != nil {
		return err
	}
	sc := bufio.NewScanner(bytes.NewReader(out))
	sc.Buffer(make([]byte, 1<<20), len(out)+1)
	for sc.Scan() {
		if len(bytes.TrimSpace(sc.Bytes())) == 0 {
			continue
		}
		if err := each(sc.Bytes()); err != nil {
			return err
		}
	}
	return sc.Err()
}

func queryRows[T any](s sqlSource, q string, params map[string]string) ([]T, error) {
	var out []T
	err := s.query(q, params, func(line []byte) error {
		var r T
		if err := json.Unmarshal(line, &r); err != nil {
			return err
		}
		out = append(out, r)
		return nil
	})
	return out, err
}

func (s sqlSource) transcriptFiles(user, session string) ([]storedRef, error) {
	return queryRows[storedRef](s, `SELECT argMax(lines.file, ingested_at) AS path, session_id, agent_id,
		replaceRegexpOne(lines.file, '^.*/\\.claude/projects/[^/]+/', '') AS tail, toUnixTimestamp64Milli(max(ts)) AS mtime_ms,
		max(byte_offset) AS last_offset, uniqExact(byte_offset) AS line_count
		FROM claude.lines WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String})
		GROUP BY session_id, agent_id, tail ORDER BY path`, map[string]string{"u": user, "s": session})
}

func (s sqlSource) transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error) {
	if len(files) == 0 {
		return nil, nil
	}
	keys := make([]string, len(files))
	for i, f := range files {
		keys[i] = "(" + chString(f.Agent) + "," + chString(f.Tail) + ")"
	}
	return queryRows[storedLine](s, `SELECT agent_id, replaceRegexpOne(lines.file, '^.*/\\.claude/projects/[^/]+/', '') AS tail, byte_offset, raw
		FROM claude.lines
		WHERE os_user = {u:String} AND session_id = {s:String} AND has({f:Array(Tuple(String, String))}, (agent_id, tail))
		AND byte_offset >= `+strconv.FormatUint(from, 10)+` AND byte_offset < `+strconv.FormatUint(to, 10)+`
		ORDER BY agent_id, tail, byte_offset, ingested_at DESC LIMIT 1 BY agent_id, tail, byte_offset LIMIT `+strconv.Itoa(limit),
		map[string]string{"u": user, "s": files[0].Session, "f": "[" + strings.Join(keys, ",") + "]"})
}

func (s sqlSource) sideFiles(user, session, after string, limit int) ([]storedFile, error) {
	// A file Claude Code moved with its session is kept under each project
	// it was sent from; only the newest copy is read.
	return queryRows[storedFile](s, `SELECT path, toUnixTimestamp64Milli(mtime) AS mtime_ms, content FROM claude.files FINAL
		WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String}) AND path > {a:String}
		AND path IN (SELECT argMax(path, (mtime, path)) FROM claude.files FINAL
			WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String})
			GROUP BY session_id, replaceRegexpOne(path, '/\\.claude/projects/[^/]+/', '/.claude/projects/*/'))
		ORDER BY path LIMIT `+strconv.Itoa(limit), map[string]string{"u": user, "s": session, "a": after})
}

func (s sqlSource) homeFiles(user, session, after string, limit int) ([]storedFile, error) {
	params := map[string]string{"u": user, "s": session, "a": after}
	return queryRows[storedFile](s, `SELECT path, toUnixTimestamp64Milli(mtime) AS mtime_ms, mode, encoding, redacted, content
		FROM claude.home_files FINAL
		WHERE os_user = {u:String} AND path > {a:String} AND ({s:String} = '' OR position(path, concat('/', {s:String}, '/')) > 0 OR position(path, concat('_', {s:String}, '/')) > 0)`+s.pathFilter(params)+`
		AND (NOT startsWith(path, '.claude/projects/') OR path IN (SELECT argMax(path, (mtime, path)) FROM claude.home_files FINAL
			WHERE os_user = {u:String} AND startsWith(path, '.claude/projects/')
			GROUP BY replaceRegexpOne(path, '^\\.claude/projects/[^/]+/', '')))
		ORDER BY path LIMIT `+strconv.Itoa(limit), params)
}

func (s sqlSource) homeLineFiles(user, session string) ([]storedRef, error) {
	params := map[string]string{"u": user, "s": session}
	return queryRows[storedRef](s, `SELECT path, argMax(gen, newest) AS generation, toUnixTimestamp64Milli(argMax(mt, newest)) AS mtime_ms,
		argMax(lo, newest) AS last_offset, argMax(n, newest) AS line_count
		FROM (SELECT path, generation AS gen, max(ingested_at) AS newest, argMax(mtime, ingested_at) AS mt,
			max(byte_offset) AS lo, uniqExact(byte_offset) AS n
			FROM claude.home_lines WHERE os_user = {u:String} AND ({s:String} = '' OR position(path, {s:String}) > 0)`+s.pathFilter(params)+`
			GROUP BY path, gen)
		GROUP BY path ORDER BY path`, params)
}

func (s sqlSource) homeLines(user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error) {
	return queryRows[storedLine](s, `SELECT byte_offset, raw FROM claude.home_lines FINAL
		WHERE os_user = {u:String} AND path = {p:String} AND generation = {g:String}
		AND byte_offset >= `+strconv.FormatUint(from, 10)+` AND byte_offset < `+strconv.FormatUint(to, 10)+`
		ORDER BY byte_offset LIMIT `+strconv.Itoa(limit), map[string]string{"u": user, "p": ref.Path, "g": ref.Generation})
}

// agentLineFiles lists the stored files of one agent line table, with the
// last offset and line count of the newest generation. session_id is
// grouped, not taken from an aggregate: an aggregate aliased session_id
// would break the WHERE with ILLEGAL_AGGREGATION.
func (s sqlSource) agentLineFiles(t agentLinesTable, user, session string) ([]storedRef, error) {
	params := map[string]string{"u": user, "s": session}
	if t == codexLinesTable {
		// A rollout Codex moved to archived_sessions (or back) is one file:
		// the ingest follows the move in the same generation, so its lines
		// are kept under both paths. It is written once, at the newest one,
		// and counted under all of them, as agentLines reads it; --path picks
		// the rollouts that ever had the path.
		only := s.pathFilter(params)
		if only != "" {
			only = ` AND session_id IN (SELECT session_id FROM ` + string(t) + ` WHERE os_user = {u:String}` + only + `)`
		}
		return queryRows[storedRef](s, `SELECT argMax(p, newest) AS path, session_id, argMax(gen, newest) AS generation,
		toUnixTimestamp64Milli(argMax(mt, newest)) AS mtime_ms, argMax(lo, newest) AS last_offset, argMax(n, newest) AS line_count
		FROM (SELECT session_id, generation AS gen, max(ingested_at) AS newest, argMax(path, ingested_at) AS p,
			argMax(mtime, ingested_at) AS mt, max(byte_offset) AS lo, uniqExact(byte_offset) AS n
			FROM `+string(t)+` WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String})`+only+`
			GROUP BY session_id, gen)
		GROUP BY session_id ORDER BY path`, params)
	}
	return queryRows[storedRef](s, `SELECT path, session_id, argMax(gen, newest) AS generation,
		toUnixTimestamp64Milli(argMax(mt, newest)) AS mtime_ms, argMax(lo, newest) AS last_offset, argMax(n, newest) AS line_count
		FROM (SELECT path, session_id, generation AS gen, max(ingested_at) AS newest, argMax(mtime, ingested_at) AS mt,
			max(byte_offset) AS lo, uniqExact(byte_offset) AS n
			FROM `+string(t)+` WHERE os_user = {u:String} AND ({s:String} = '' OR session_id = {s:String})`+s.pathFilter(params)+`
			GROUP BY path, session_id, gen)
		GROUP BY path, session_id ORDER BY path`, params)
}

func (s sqlSource) agentLines(t agentLinesTable, user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error) {
	path := ` AND path = {p:String}`
	if t == codexLinesTable {
		path = "" // the rollout's lines under every path it had (agentLineFiles)
	}
	return queryRows[storedLine](s, `SELECT byte_offset, raw FROM `+string(t)+` FINAL
		WHERE os_user = {u:String} AND session_id = {s:String}`+path+` AND generation = {g:String}
		AND byte_offset >= `+strconv.FormatUint(from, 10)+` AND byte_offset < `+strconv.FormatUint(to, 10)+`
		ORDER BY byte_offset, ingested_at DESC LIMIT 1 BY byte_offset LIMIT `+strconv.Itoa(limit), map[string]string{"u": user, "s": ref.Session, "p": ref.Path, "g": ref.Generation})
}

// ---- the verb --------------------------------------------------------------

// A Linux user name (emo is three letters) and a session id.
var (
	restoreUserRe    = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,31}$`)
	restoreSessionRe = regexp.MustCompile(`^[A-Za-z0-9_-]{4,80}$`)
)

const restoreUsage = `usage: homelab claude-sessions restore --user <name> (--to <home-dir> | --tar <file|-> | --rebuild) [--session <id>] [--path <rel>]... [--force]
  --to DIR     write into DIR/.claude, DIR/.codex and DIR/.pi/agent as yourself; existing files are kept unless --force
  --tar FILE   write a tar stream instead ("-" for stdout); restore into another user's home with
               homelab claude-sessions restore --user emo --tar - | sudo runuser -u emo -- tar -x --skip-old-files -C /home/emo
  --rebuild    root, run by t3-provision-users on every pass: on a rebuilt devvm, put the user's
               whole state back into their home once, record it in the ingest state as already
               sent, and let the ingest start on that user; a no-op for a user this box already ingests.
               --home DIR and --state FILE replace the user's home and the ingest state, for a drill
  --session    only that session: its transcript, subagents, tool results, workflows and file-history; for Pi,
               its session file, runs, forks and its <ISO>_<id>/ directory (subagent-artifacts are
               named by run id, so only a full restore brings them back)
  --path P     only the stored home file P (repeatable), such as .claude.json, .codex/config.toml
               or .pi/agent/settings.json`

func claudeSessionsRestore(args []string) error {
	var who, to, tarOut, session, rbHome, rbState string
	var paths []string
	force, rebuild := false, false
	for i := 0; i < len(args); i++ {
		need := func() (string, error) {
			if i+1 >= len(args) {
				return "", fmt.Errorf("%s needs a value\n%s", args[i], restoreUsage)
			}
			i++
			return args[i], nil
		}
		var err error
		switch args[i] {
		case "--user":
			who, err = need()
		case "--to":
			to, err = need()
		case "--tar":
			tarOut, err = need()
		case "--session":
			session, err = need()
		case "--path":
			var p string
			if p, err = need(); err == nil {
				if !safeRel(p) {
					return fmt.Errorf("--path takes a stored path relative to the home, such as .claude.json, .codex/config.toml or .pi/agent/settings.json")
				}
				paths = append(paths, p)
			}
		case "--force":
			force = true
		case "--rebuild":
			rebuild = true
		case "--home":
			rbHome, err = need()
		case "--state":
			rbState, err = need()
		case "-h", "--help":
			fmt.Println(restoreUsage)
			return nil
		default:
			return fmt.Errorf("unknown argument %q\n%s", args[i], restoreUsage)
		}
		if err != nil {
			return err
		}
	}
	if who == "" {
		if u, err := user.Current(); err == nil {
			who = u.Username
		}
	}
	if !restoreUserRe.MatchString(who) || (session != "" && !restoreSessionRe.MatchString(session)) {
		return fmt.Errorf("--user and --session take a plain name or id\n%s", restoreUsage)
	}
	if rebuild {
		if to != "" || tarOut != "" || session != "" || force || len(paths) > 0 {
			return fmt.Errorf("--rebuild takes only --user, --home and --state\n%s", restoreUsage)
		}
		return claudeSessionsRebuild(who, rbHome, rbState)
	}
	if rbHome != "" || rbState != "" {
		return fmt.Errorf("--home and --state go with --rebuild\n%s", restoreUsage)
	}
	if (to == "") == (tarOut == "") {
		return fmt.Errorf("give exactly one of --to and --tar\n%s", restoreUsage)
	}
	if force && tarOut != "" {
		return fmt.Errorf("--force applies to --to; with --tar, tar's own flags decide")
	}

	var sink restoreSink
	var closeSink func() error
	if to != "" {
		fi, err := os.Lstat(to)
		if err != nil || !fi.IsDir() {
			return fmt.Errorf("--to %s: not a directory", to)
		}
		// Root writing into a directory someone else controls could be led
		// through a symlink anywhere; that case goes through --tar and runuser.
		if os.Geteuid() == 0 && fi.Sys().(*syscall.Stat_t).Uid != 0 {
			return fmt.Errorf("as root, restore into another user's directory with --tar - | runuser -u <user> -- tar -x --skip-old-files -C %s", to)
		}
		sink = &dirSink{root: to, force: force}
	} else {
		w := io.Writer(os.Stdout)
		if tarOut != "-" {
			f, err := os.OpenFile(tarOut, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
			if err != nil {
				return err
			}
			defer f.Close()
			w = f
		}
		ts := newTarSink(w)
		sink, closeSink = ts, ts.Close
	}

	c, err := sessionsConn("reader")
	if err != nil {
		return err
	}
	var src restoreSource = sqlSource{db: c}
	if len(paths) > 0 {
		src = onlyPaths(src, paths)
	}
	st, err := runRestore(src, who, session, sink, 500)
	if closeSink != nil {
		if cerr := closeSink(); err == nil {
			err = cerr
		}
	}
	fmt.Fprintf(os.Stderr, "claude-sessions restore user=%s session=%s written=%d kept_existing=%d omitted=%d refused=%d gapped=%d bytes=%d\n",
		who, session, st.Written, st.Skipped, st.Omitted, st.Refused, len(st.Gapped), st.Bytes)
	printRestoreNotes(st)
	return err
}

func printRestoreNotes(st restoreStats) {
	for _, r := range st.Redacted {
		fmt.Fprintf(os.Stderr, "  settings written without their secret keys, provisioning fills them from Vault: %s\n", r)
	}
	for _, r := range st.Beside {
		fmt.Fprintf(os.Stderr, "  the real file was there, stored copy written beside it, merge by hand: %s\n", r)
	}
	for _, g := range st.Gapped {
		fmt.Fprintf(os.Stderr, "  WARN lines missing from the store, written without them: %s\n", g)
	}
}
