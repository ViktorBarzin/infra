package main

// `homelab hook <name>`: the fast path in front of the agent hooks in
// scripts/workstation/agent-hooks. Claude Code runs scan-guard, rm-guard,
// sleep-guard and build-gate before every Bash call and fixer-suggest after
// it. As Python scripts each spent 40-55 ms starting the interpreter for a
// check that takes 1-11 ms, so every Bash call waited about 80 ms before and
// 80 ms after it (2026-12-30: ~21,000 calls a day).
//
// The rendered hook command (hooks.json) pipes the payload here first:
//
//	in=$(cat); printf %s "$in" | /usr/local/bin/homelab hook NAME 2>/dev/null && exit 0
//	printf %s "$in" | python3 -I -S /usr/local/libexec/agent-hooks/NAME.py
//
// Exit 0 means this process handled the call and its stdout, if any, is the
// hook's answer. Any other exit, including a missing or older homelab that
// has no `hook`, runs the Python script exactly as before. So the guards
// stay the source of truth, and this side may only say "handled" when the
// script would have printed nothing and exited 0:
//
//   - scan-guard, rm-guard, sleep-guard, etcd-exec-guard and fixer-suggest:
//     a pre-filter. It answers "handled" (allow) only when the command
//     cannot contain anything the script reacts to; whenever in doubt it
//     hands the call to the script. It never blocks anything itself.
//   - build-gate: a full port. It asks the build-gate daemon the same
//     question and prints the same answer, and like the script it changes
//     nothing when the daemon is missing, slow or confused.
//
// The pre-filters work on text, not on a shell parse, wherever they can:
// a word the script matches as a shell token has to appear in the command
// with its quotes and backslashes removed, between characters that end a
// token. Only scripts a command runs by path need tokens (shlexWords). The
// parity test (scripts/workstation/agent-hooks/test_hook_fast_path.py) runs
// every case of the Python tests and a corpus of real commands through both.

import (
	"bytes"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	hookHandled    = 0
	hookNotHandled = 1
)

// hookMain is `homelab hook <name>`; it returns the process exit code.
func hookMain(args []string, stdin io.Reader, stdout io.Writer) int {
	if len(args) != 1 {
		return hookNotHandled
	}
	raw, err := io.ReadAll(stdin)
	if err != nil {
		return hookNotHandled
	}
	p, ok := parseHookPayload(raw)
	if !ok {
		return hookNotHandled
	}
	switch args[0] {
	case "scan-guard":
		return verdict(scanGuardAllows(p))
	case "rm-guard":
		return verdict(rmGuardAllows(p))
	case "sleep-guard":
		return verdict(sleepGuardAllows(p))
	case "etcd-exec-guard":
		return verdict(etcdGuardAllows(p))
	case "fixer-suggest":
		return verdict(fixerSuggestQuiet(p))
	case "build-gate":
		out, ok := buildGateDecide(p, buildGateSocket, os.Getenv)
		if !ok {
			return hookNotHandled
		}
		if out != nil {
			if _, err := stdout.Write(append(out, '\n')); err != nil {
				return hookNotHandled
			}
		}
		return hookHandled
	}
	return hookNotHandled
}

func verdict(handled bool) int {
	if handled {
		return hookHandled
	}
	return hookNotHandled
}

// ---- payload ---------------------------------------------------------------

// hookPayload is the hook input with its keys matched exactly, as Python's
// dict.get does (encoding/json would match struct fields case-insensitively).
type hookPayload map[string]json.RawMessage

// loneSurrogate finds a \uD800-\uDFFF escape, which Python keeps as a lone
// surrogate and Go turns into U+FFFD; such input goes to the script.
var loneSurrogate = regexp.MustCompile(`\\u[dD][89abAB]`)

func parseHookPayload(raw []byte) (hookPayload, bool) {
	if !utf8.Valid(raw) || loneSurrogate.Match(raw) {
		return nil, false
	}
	var p hookPayload
	if err := json.Unmarshal(raw, &p); err != nil || p == nil {
		return nil, false
	}
	return p, true
}

// jsonKind classifies a JSON value as Python sees it after json.load.
type jsonKind int

const (
	kindMissing jsonKind = iota // absent or null: dict.get returns None
	kindFalsy                   // false, 0, "", [] or {}
	kindString                  // a non-empty string
	kindObject                  // a non-empty object
	kindOther                   // any other truthy value
)

func kindOf(v json.RawMessage) jsonKind {
	t := bytes.TrimSpace(v)
	if len(t) == 0 || string(t) == "null" {
		return kindMissing
	}
	switch t[0] {
	case '"':
		if string(t) == `""` {
			return kindFalsy
		}
		return kindString
	case '{':
		var m map[string]json.RawMessage
		if json.Unmarshal(t, &m) == nil && len(m) == 0 {
			return kindFalsy
		}
		return kindObject
	case '[':
		var a []json.RawMessage
		if json.Unmarshal(t, &a) == nil && len(a) == 0 {
			return kindFalsy
		}
		return kindOther
	case 'f':
		return kindFalsy
	case 't':
		return kindOther
	}
	var f float64
	if json.Unmarshal(t, &f) == nil && f == 0 {
		return kindFalsy
	}
	return kindOther
}

func jsonString(v json.RawMessage) (string, bool) {
	var s string
	if json.Unmarshal(v, &s) != nil {
		return "", false
	}
	return s, true
}

// toolNameIsBash answers `str(payload.get("tool_name") or "").lower() ==
// "bash"`; ok is false when only Python can answer.
func toolNameIsBash(p hookPayload) (isBash, ok bool) {
	v := p["tool_name"]
	switch kindOf(v) {
	case kindMissing, kindFalsy:
		return false, true
	case kindString:
		s, _ := jsonString(v)
		if !isASCII(s) {
			return false, false
		}
		return strings.ToLower(s) == "bash", true
	}
	return false, false
}

// bashCommand returns tool_input.command for a guard that reads
// `(payload.get("tool_input") or {}).get("command", "")`. empty is true when
// the guard exits 0 at `if not cmd`; ok is false when only Python can answer
// (a tool_input or command of a type the guard does not expect).
func bashCommand(p hookPayload) (cmd string, empty, ok bool) {
	ti := p["tool_input"]
	switch kindOf(ti) {
	case kindMissing, kindFalsy:
		return "", true, true
	case kindObject:
	default:
		return "", false, false
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(ti, &m) != nil {
		return "", false, false
	}
	c := m["command"]
	switch kindOf(c) {
	case kindMissing, kindFalsy:
		return "", true, true
	case kindString:
		s, _ := jsonString(c)
		return s, false, true
	}
	return "", false, false
}

// payloadCwd is the guards' `payload.get("cwd")` when it is a non-empty
// string, else the process's own directory, as os.getcwd() gives it.
func payloadCwd(p hookPayload) (string, bool) {
	if kindOf(p["cwd"]) == kindString {
		if s, ok := jsonString(p["cwd"]); ok {
			return s, true
		}
	}
	wd, err := os.Getwd()
	return wd, err == nil
}

// bashGuardCommand is the common prologue of rm-guard, scan-guard and
// etcd-exec-guard. done is true when the guard exits 0 before looking at
// the command.
func bashGuardCommand(p hookPayload) (cmd string, done, ok bool) {
	isBash, ok := toolNameIsBash(p)
	if !ok {
		return "", false, false
	}
	if !isBash {
		return "", true, true
	}
	cmd, empty, ok := bashCommand(p)
	if !ok {
		return "", false, false
	}
	return cmd, empty, true
}

// ---- text helpers ------------------------------------------------------------

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

// unquoted drops every quote and backslash. A shell token is its source text
// without the quotes and escapes that shaped it, so a word a guard reads as a
// token is always a substring of this.
func unquoted(cmd string) string {
	return strings.Map(func(r rune) rune {
		if r == '\'' || r == '"' || r == '\\' {
			return -1
		}
		return r
	}, cmd)
}

func wordish(c byte) bool {
	return c == '_' || c == '.' || c == '-' ||
		('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || ('0' <= c && c <= '9')
}

// hasWord reports whether w appears in text as a token or the last path part
// of one: not touching a letter, digit, _, . or -. A guard's token ends at
// whitespace, a shell operator or the end, and its basename starts after a
// /, so this is never narrower than what the guard matches.
func hasWord(text string, words ...string) bool {
	for _, w := range words {
		for i := 0; ; {
			j := strings.Index(text[i:], w)
			if j < 0 {
				break
			}
			at := i + j
			end := at + len(w)
			if (at == 0 || !wordish(text[at-1])) && (end == len(text) || !wordish(text[end])) {
				return true
			}
			i = at + 1
		}
	}
	return false
}

// hasDotCommand reports a `.` (source) command word: a token that is `.` or
// ends in `/.`.
func hasDotCommand(text string) bool {
	before := func(c byte) bool { return c == '/' || strings.IndexByte(" \t\r\n();<>|&", c) >= 0 }
	after := func(c byte) bool { return strings.IndexByte(" \t\r\n();<>|&", c) >= 0 }
	for i := 0; i < len(text); i++ {
		if text[i] == '.' && (i == 0 || before(text[i-1])) && (i+1 == len(text) || after(text[i+1])) {
			return true
		}
	}
	return false
}

// ---- sleep-guard ---------------------------------------------------------------

// sleepGuardAllows is true when sleep-guard.py would exit 0 silently. The
// guard's count of foreground seconds is above zero only through a `sleep`
// command, so a command without the word cannot reach the limit.
func sleepGuardAllows(p hookPayload) bool {
	tn := p["tool_name"]
	if kindOf(tn) != kindString {
		return true // payload.get("tool_name") != "Bash"
	}
	if s, _ := jsonString(tn); s != "Bash" {
		return true
	}
	ti := p["tool_input"]
	switch kindOf(ti) {
	case kindMissing, kindFalsy:
		return true // cmd = ""
	case kindObject:
	default:
		return false
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(ti, &m) != nil {
		return false
	}
	if string(bytes.TrimSpace(m["run_in_background"])) == "true" {
		return true
	}
	switch kindOf(m["command"]) {
	case kindMissing, kindFalsy:
		return true
	case kindString:
		cmd, _ := jsonString(m["command"])
		return !strings.Contains(unquoted(cmd), "sleep")
	}
	return false
}

// ---- rm-guard --------------------------------------------------------------------

// rmGuardAllows is true when rm-guard.py would exit 0 silently. Every shape
// it blocks runs either rm or a shell's -c script, so it needs one of these
// words as a command.
func rmGuardAllows(p hookPayload) bool {
	cmd, done, ok := bashGuardCommand(p)
	if !ok {
		return false
	}
	if done {
		return true
	}
	return !hasWord(unquoted(cmd), "rm", "sh", "bash", "zsh", "dash", "ksh", "ash")
}

// ---- scan-guard -------------------------------------------------------------------

var (
	// A variable set to an ssh command, which scan-guard substitutes before
	// it parses (SSH_ASSIGN, without its lookbehind).
	scanSSHAssign = regexp.MustCompile(`[A-Za-z_][A-Za-z0-9_]*=["'](?:\S*/)?ssh\s`)
	// A short option with r or R in it: grep -r, -rn, -R, --recursive.
	scanRecursiveFlag = regexp.MustCompile(`-[A-Za-z]*[rR]`)
	scanLsRecursive   = regexp.MustCompile(`-[A-Za-z]*R|--recursive`)
)

// scanGuardAllows is true when scan-guard.py would exit 0 silently. Each
// rule below is one of the guard's blocks with the conditions it can be
// decided by from the text; a script the command runs is checked on disk the
// way the guard finds it.
func scanGuardAllows(p hookPayload) bool {
	cmd, done, ok := bashGuardCommand(p)
	if !ok {
		return false
	}
	if done {
		return true
	}
	cwd, ok := payloadCwd(p)
	if !ok {
		return false
	}
	text := unquoted(cmd)
	lower := strings.ToLower(text)
	// Transcripts, ~/.claude and T3 logs, by name, through a variable from
	// tmux's @claude_transcript, or as the session's directory.
	if strings.Contains(text, ".claude") || strings.Contains(text, "claude_transcript") ||
		strings.Contains(text, ".t3/userdata/logs") || strings.Contains(cwd, ".t3/userdata/logs") {
		return false
	}
	if scanSSHAssign.MatchString(cmd) {
		return false
	}
	switch {
	case hasWord(text, "sh", "bash", "ash", "zsh", "dash", "source"), hasDotCommand(text):
		return false // a script or -c string the guard reads
	case hasWord(text, "find", "du", "rg"):
		return false // walkers; their roots can come from variables and loops
	case hasWord(text, "grep", "egrep", "fgrep", "ugrep") && scanRecursiveFlag.MatchString(text) &&
		scanRecursiveGrep(cmd):
		return false
	case hasWord(text, "ls") && scanLsRecursive.MatchString(text):
		return false
	case hasWord(text, "docker", "podman") && (strings.Contains(text, "postgres") ||
		strings.Contains(text, "postgis") || strings.Contains(text, "pgvector") ||
		strings.Contains(text, "timescaledb")):
		return false
	case strings.Contains(lower, "192.168.1.13") || strings.Contains(lower, "nas.viktorbarzin.lan"):
		return false
	}
	return !scanRunsOwnScript(cmd, cwd)
}

// scanRecursiveGrep reports a grep, egrep, fgrep or ugrep command with a
// recursive flag, the only way scan-guard blocks one outside the trees
// handled above (_recursive over every option, values included). It answers
// true whenever it cannot tell.
func scanRecursiveGrep(cmd string) bool {
	if !isASCII(cmd) {
		return true // see scanRunsOwnScript
	}
	toks, err := shlexWords(newlinesToSemicolons(stripHeredocs(cmd)), true)
	if err != nil {
		return true
	}
	for _, argv := range scanSegments(toks) {
		argv = scanUnwrap(argv)
		if len(argv) == 0 || strings.HasSuffix(argv[0], "/") {
			continue
		}
		switch filepath.Base(argv[0]) {
		case "grep", "egrep", "fgrep", "ugrep":
		default:
			continue
		}
		for _, a := range argv[1:] {
			if strings.HasPrefix(a, "--recursive") || strings.HasPrefix(a, "--dereference-recursive") ||
				grepRecursiveOpt.MatchString(a) {
				return true
			}
		}
	}
	return false
}

var grepRecursiveOpt = regexp.MustCompile(`^-[A-Za-z]*[rR]`)

// scanRunsOwnScript mirrors how scan-guard finds a script run by path
// (`./x.sh`, `/tmp/y`): the first word of a simple command, after keywords,
// assignments and wrappers, holds a / and names a regular file of at most
// 64 KiB that this user owns, relative to the directory the cds before it
// lead to. It answers true whenever it cannot tell.
func scanRunsOwnScript(cmd, cwd string) bool {
	toks, err := shlexWords(newlinesToSemicolons(stripHeredocs(cmd)), true)
	if err != nil {
		return true
	}
	var cands []string
	if !isASCII(cmd) {
		// Python's str.isdigit, used to drop a redirection's fd number,
		// accepts more digits than ASCII; take every word with a /.
		for _, t := range toks {
			if strings.Contains(t, "/") {
				cands = append(cands, t)
			}
		}
	}
	base := cwd
	home := os.Getenv("HOME")
	for _, argv := range scanSegments(toks) {
		argv = scanUnwrap(argv)
		if len(argv) == 0 {
			continue
		}
		name := filepath.Base(argv[0])
		if strings.HasSuffix(argv[0], "/") {
			name = ""
		}
		if name == "cd" {
			target := "~"
			if len(argv) > 1 {
				target = argv[1]
			}
			t, ok := expandUser(target, home)
			if !ok {
				return true
			}
			if !strings.HasPrefix(t, "$") {
				base = joinPath(base, t)
			}
			continue
		}
		if strings.Contains(argv[0], "/") {
			path, ok := expandUser(argv[0], home)
			if !ok {
				return true
			}
			if strings.HasPrefix(argv[0], "$") {
				continue
			}
			if ownScript(joinPath(base, path), 64*1024) {
				return true
			}
		}
	}
	for _, c := range cands {
		if strings.HasPrefix(c, "$") {
			continue
		}
		path, ok := expandUser(c, home)
		if !ok || ownScript(joinPath(cwd, path), 64*1024) {
			return true
		}
	}
	return false
}

// expandUser is os.path.expanduser for "~" and "~/..."; ok is false for
// "~user", which needs the password database.
func expandUser(p, home string) (string, bool) {
	if !strings.HasPrefix(p, "~") {
		return p, true
	}
	if home == "" {
		return "", false
	}
	if p == "~" {
		return home, true
	}
	if strings.HasPrefix(p, "~/") {
		return strings.TrimSuffix(home, "/") + p[1:], true
	}
	return "", false
}

func joinPath(base, p string) string {
	if filepath.IsAbs(p) {
		return filepath.Clean(p)
	}
	return filepath.Clean(filepath.Join(base, p))
}

// ownScript: a regular file this user owns, at most max bytes, which is when
// the guards read a script.
func ownScript(path string, max int64) bool {
	st, err := os.Stat(path)
	if err != nil || !st.Mode().IsRegular() || st.Size() > max {
		return false
	}
	sys, ok := st.Sys().(*syscall.Stat_t)
	return !ok || int(sys.Uid) == os.Geteuid() || int(sys.Uid) == os.Getuid()
}

func isPunctToken(t string) bool {
	if t == "" {
		return false
	}
	for i := 0; i < len(t); i++ {
		if strings.IndexByte("();<>|&", t[i]) < 0 {
			return false
		}
	}
	return true
}

// scanSegments is scan-guard's _segments: simple commands, without
// redirections, their targets and the fd number before them.
func scanSegments(toks []string) [][]string {
	var segs [][]string
	var cur []string
	skip := false
	for _, tok := range toks {
		if skip {
			skip = false
			continue
		}
		if isPunctToken(tok) {
			if strings.ContainsAny(tok, "<>") {
				skip = true
				if n := len(cur); n > 0 && isASCIIDigits(cur[n-1]) {
					cur = cur[:n-1]
				}
				continue
			}
			if len(cur) > 0 {
				segs = append(segs, cur)
			}
			cur = nil
			continue
		}
		cur = append(cur, tok)
	}
	if len(cur) > 0 {
		segs = append(segs, cur)
	}
	return segs
}

func isASCIIDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

var (
	scanKeywords = map[string]bool{"do": true, "then": true, "else": true, "elif": true, "if": true,
		"while": true, "until": true, "!": true, "{": true, "}": true}
	scanWrappers = map[string]bool{"sudo": true, "timeout": true, "nice": true, "ionice": true,
		"env": true, "command": true, "time": true, "nohup": true, "stdbuf": true, "exec": true}
	assignPrefix = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=`)
)

// scanUnwrap is scan-guard's _unwrap.
func scanUnwrap(argv []string) []string {
	i := 0
	for i < len(argv) {
		tok := argv[i]
		if scanKeywords[tok] || assignPrefix.MatchString(tok) {
			i++
			continue
		}
		name := filepath.Base(tok)
		if strings.HasSuffix(tok, "/") {
			name = ""
		}
		if !scanWrappers[name] {
			break
		}
		i++
		for i < len(argv) && strings.HasPrefix(argv[i], "-") {
			opt := argv[i]
			i++
			switch {
			case name == "sudo" && (opt == "-u" || opt == "-g" || opt == "-C" || opt == "-D" || opt == "-h" || opt == "-p"):
				i++
			case name == "nice" && opt == "-n":
				i++
			case name == "ionice" && (opt == "-c" || opt == "-n" || opt == "-p"):
				i++
			}
		}
		if name == "timeout" && i < len(argv) {
			i++
		}
	}
	if i > len(argv) {
		return nil
	}
	return argv[i:]
}

// ---- etcd-exec-guard ------------------------------------------------------------------

// etcdGuardAllows is true when etcd-exec-guard.py would exit 0 silently: the
// command names no etcdctl, runs no shell, and runs no script of this user's
// by path, in its own text or a heredoc body.
func etcdGuardAllows(p hookPayload) bool {
	cmd, done, ok := bashGuardCommand(p)
	if !ok {
		return false
	}
	if done {
		return true
	}
	cwd, ok := payloadCwd(p)
	if !ok {
		return false
	}
	text := unquoted(cmd)
	if strings.Contains(text, "etcdctl") || hasWord(text, "bash", "sh", "dash", "zsh", "source") || hasDotCommand(text) {
		return false
	}
	return !etcdRunsOwnScript(cmd, cwd, 0)
}

func etcdRunsOwnScript(cmd, cwd string, depth int) bool {
	if depth > 3 {
		return false
	}
	body, heredocs := splitHeredocs(cmd)
	for _, h := range heredocs {
		if etcdRunsOwnScript(h, cwd, depth+1) {
			return true
		}
	}
	toks, err := shlexWords(newlinesToSemicolons(body), true)
	if err != nil {
		return false // the guard allows what it cannot tokenize
	}
	home := os.Getenv("HOME")
	// Split at every operator token: never fewer command starts than the
	// guard's _segments, which keeps NAME=(a b) arrays whole.
	var seg []string
	flush := func() bool {
		defer func() { seg = nil }()
		for _, w := range seg {
			if assignPrefix.MatchString(w) {
				continue
			}
			if !(strings.HasPrefix(w, "./") || strings.HasPrefix(w, "/") || strings.HasPrefix(w, "~/")) ||
				strings.HasSuffix(w, ".py") || strings.HasSuffix(w, ".go") {
				return false
			}
			path, ok := expandUser(w, home)
			if !ok {
				return true
			}
			return ownScript(joinPath(cwd, path), 256*1024)
		}
		return false
	}
	for _, t := range toks {
		if isPunctToken(t) {
			if flush() {
				return true
			}
			continue
		}
		seg = append(seg, t)
	}
	return flush()
}

// ---- fixer-suggest --------------------------------------------------------------------

// fixerSuggestQuiet is true when fixer-suggest.py would print nothing: the
// command runs none of the programs that can be refused, or the output holds
// none of the words every refusal it recognises contains.
func fixerSuggestQuiet(p hookPayload) bool {
	isBash, ok := toolNameIsBash(p)
	if !ok {
		return false
	}
	if !isBash {
		return true
	}
	cmd, empty, ok := bashCommand(p)
	if !ok {
		return false
	}
	if empty {
		return true
	}
	if !hasWord(cmd, "kubectl", "helm", "vault", "sudo", "terragrunt", "terraform", "gh", "az",
		"aws", "docker", "systemctl", "forgejo") &&
		!(hasWord(cmd, "git") && strings.Contains(cmd, "push")) {
		return true
	}
	out, ok := fixerOutputText(p)
	if !ok {
		return false
	}
	// re.IGNORECASE in Python also matches İ and ı to i and ſ to s.
	folded := strings.ToLower(strings.NewReplacer("İ", "i", "ı", "i", "ſ", "s").Replace(out))
	for _, w := range []string{"forbidden", "cannot", "permission denied", "403", "sudo"} {
		if strings.Contains(folded, w) {
			return false
		}
	}
	return true
}

// fixerOutputText is fixer-suggest's output_text; ok is false for a value
// Python would stringify (a number or list where text is expected).
func fixerOutputText(p hookPayload) (string, bool) {
	r := p["tool_response"]
	switch kindOf(r) {
	case kindString:
		s, _ := jsonString(r)
		return s, true
	case kindObject:
	case kindFalsy:
		if s, ok := jsonString(r); ok {
			return s, true // ""
		}
		return "", true
	default:
		return "", true
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(r, &m) != nil {
		return "", false
	}
	var parts []string
	for _, k := range []string{"stdout", "stderr", "output", "error", "content"} {
		switch kindOf(m[k]) {
		case kindMissing, kindFalsy:
		case kindString:
			s, _ := jsonString(m[k])
			parts = append(parts, s)
		default:
			return "", false
		}
	}
	return strings.Join(parts, "\n"), true
}

// ---- build-gate -------------------------------------------------------------------------

const (
	buildGateSocket            = "/run/build-gate/sock"
	buildGateBudget            = 200 * time.Millisecond
	buildGateBackgroundTimeout = 2 * 60 * 60 * 1000
	buildGateNote              = "build-gate: no build slot you may use is free, so this command was moved to the " +
		"background with a 2-hour timeout. It is queued and starts when a slot frees. Gate: %s. " +
		"Wait for it to finish before you end your turn; you are told when it exits."
	buildGateT3Note = " In T3 Code, hold the turn with t3_background_wait " +
		`{"taskIds": ["<this command's background task id>"]}.`
)

// buildGateDecide is build-gate-hook.py's decide: the hook's JSON output, or
// nil to change nothing. ok is false when only the script can answer.
func buildGateDecide(p hookPayload, socket string, getenv func(string) string) ([]byte, bool) {
	tn := p["tool_name"]
	if kindOf(tn) != kindString {
		return nil, true
	}
	if s, _ := jsonString(tn); s != "Bash" {
		return nil, true
	}
	var ti map[string]json.RawMessage
	if kindOf(p["tool_input"]) != kindObject && kindOf(p["tool_input"]) != kindFalsy {
		return nil, true // not a dict
	}
	if json.Unmarshal(p["tool_input"], &ti) != nil {
		return nil, true // [] is falsy but not a dict
	}
	if k := kindOf(ti["run_in_background"]); k == kindString || k == kindObject || k == kindOther {
		return nil, true
	}
	if kindOf(ti["command"]) != kindString {
		if kindOf(ti["command"]) == kindFalsy || kindOf(ti["command"]) == kindMissing {
			return nil, true
		}
		return nil, true // not a str
	}
	command, _ := jsonString(ti["command"])
	if strings.TrimFunc(command, isPySpace) == "" {
		return nil, true
	}
	reply, ok := askBuildGate(command, socket, buildGateBudget)
	if !ok {
		return nil, true
	}
	if !utf8.ValidString(reply) {
		return nil, false // the script decodes with errors="replace"
	}
	reply = strings.TrimFunc(reply, isPySpace)
	if !strings.HasPrefix(reply, "yes") {
		return nil, true
	}
	notice := strings.TrimFunc(reply[3:], isPySpace)
	notice = strings.TrimPrefix(notice, "build-gate:")
	notice = strings.TrimRight(strings.TrimFunc(notice, isPySpace), ".")
	note := strings.Replace(buildGateNote, "%s", notice, 1)
	if getenv("T3CODE_THREAD_ID") != "" {
		note += buildGateT3Note
	}
	ti["run_in_background"] = json.RawMessage("true")
	ti["timeout"] = json.RawMessage("7200000")
	out, err := json.Marshal(map[string]any{"hookSpecificOutput": map[string]any{
		"hookEventName":     "PreToolUse",
		"updatedInput":      ti,
		"additionalContext": note,
	}})
	if err != nil {
		return nil, false
	}
	return out, true
}

// askBuildGate sends `would-wait <command>` and returns the reply; ok is
// false on any error or when the reply is not complete within budget.
func askBuildGate(command, socket string, budget time.Duration) (string, bool) {
	deadline := time.Now().Add(budget)
	c, err := net.DialTimeout("unix", socket, budget)
	if err != nil {
		return "", false
	}
	defer c.Close()
	if err := c.SetDeadline(deadline); err != nil {
		return "", false
	}
	if _, err := c.Write([]byte("would-wait " + command)); err != nil {
		return "", false
	}
	if uc, ok := c.(*net.UnixConn); ok {
		if err := uc.CloseWrite(); err != nil {
			return "", false
		}
	}
	reply, err := io.ReadAll(c)
	if err != nil {
		return "", false
	}
	return string(reply), true
}

// isPySpace is Python's str.isspace: Go's unicode.IsSpace and the four
// information separators U+001C-U+001F.
func isPySpace(r rune) bool {
	return unicode.IsSpace(r) || (r >= 0x1c && r <= 0x1f)
}

// ---- shell text, as the guards read it ------------------------------------------------------

// heredocStart finds what the guards' regex <<-?\s*(['"]?)([A-Za-z_]\w*)\1
// finds in a line, and returns the delimiter.
func heredocStart(line string) (string, bool) {
	for i := 0; i+1 < len(line); i++ {
		if line[i] != '<' || line[i+1] != '<' {
			continue
		}
		j := i + 2
		if j < len(line) && line[j] == '-' {
			j++
		}
		for j < len(line) {
			r, n := utf8.DecodeRuneInString(line[j:])
			if !isPySpace(r) {
				break
			}
			j += n
		}
		q := byte(0)
		if j < len(line) && (line[j] == '\'' || line[j] == '"') {
			q = line[j]
			j++
		}
		k := j
		for k < len(line) && (line[k] == '_' || ('a' <= line[k] && line[k] <= 'z') ||
			('A' <= line[k] && line[k] <= 'Z') || (k > j && '0' <= line[k] && line[k] <= '9')) {
			k++
		}
		if k == j || (q != 0 && (k >= len(line) || line[k] != q)) {
			continue
		}
		return line[j:k], true
	}
	return "", false
}

// splitHeredocs is the guards' heredoc handling: the command without heredoc
// bodies and their closing lines, and the bodies.
func splitHeredocs(cmd string) (string, []string) {
	lines := strings.Split(cmd, "\n")
	var out, bodies []string
	for i := 0; i < len(lines); {
		out = append(out, lines[i])
		delim, ok := heredocStart(lines[i])
		i++
		if ok {
			var body []string
			for i < len(lines) && strings.TrimFunc(lines[i], isPySpace) != delim {
				body = append(body, lines[i])
				i++
			}
			bodies = append(bodies, strings.Join(body, "\n"))
			i++
		}
	}
	return strings.Join(out, "\n"), bodies
}

func stripHeredocs(cmd string) string {
	s, _ := splitHeredocs(cmd)
	return s
}

// newlinesToSemicolons is scan-guard's and etcd-exec-guard's
// _newlines_to_semicolons.
func newlinesToSemicolons(cmd string) string {
	var b strings.Builder
	inS, inD := false, false
	for i := 0; i < len(cmd); {
		r, n := utf8.DecodeRuneInString(cmd[i:])
		if r == '\\' && !inS && i+n < len(cmd) {
			_, m := utf8.DecodeRuneInString(cmd[i+n:])
			b.WriteString(cmd[i : i+n+m])
			i += n + m
			continue
		}
		switch {
		case r == '\'' && !inD:
			inS = !inS
		case r == '"' && !inS:
			inD = !inD
		case r == '\n' && !inS && !inD:
			b.WriteString("\n ; ")
			i += n
			continue
		}
		b.WriteString(cmd[i : i+n])
		i += n
	}
	return b.String()
}

// shlexWords is Python's list(shlex.shlex(s, posix=True,
// punctuation_chars=True)) with whitespace_split = True; comments says
// whether # starts a comment (the default commenters).
func shlexWords(s string, comments bool) ([]string, error) {
	const (
		punct = "();<>|&"
		ws    = " \t\r\n"
	)
	rs := []rune(s)
	pos := 0
	var pushback []rune
	read := func() (rune, bool) {
		if n := len(pushback); n > 0 {
			r := pushback[n-1]
			pushback = pushback[:n-1]
			return r, true
		}
		if pos >= len(rs) {
			return 0, false
		}
		pos++
		return rs[pos-1], true
	}
	readline := func() {
		for pos < len(rs) {
			pos++
			if rs[pos-1] == '\n' {
				return
			}
		}
	}
	in := func(r rune, set string) bool { return strings.ContainsRune(set, r) }
	isComment := func(r rune) bool { return comments && r == '#' }

	var out []string
	state := ' ' // ' ', 'a', 'c', '\'', '"', '\\', or 0 at end of input
	for state != 0 {
		var tok []rune
		quoted := false
		escaped := ' '
	token:
		for {
			r, ok := read()
			switch {
			case state == ' ':
				switch {
				case !ok:
					state = 0
					break token
				case in(r, ws):
					if len(tok) > 0 || quoted {
						break token
					}
				case isComment(r):
					readline()
				case r == '\\':
					escaped = 'a'
					state = '\\'
				case in(r, punct):
					tok = []rune{r}
					state = 'c'
				case r == '\'' || r == '"':
					state = r
				default:
					tok = []rune{r}
					state = 'a'
				}
			case state == '\'' || state == '"':
				quoted = true
				switch {
				case !ok:
					return nil, errNoClosingQuote
				case r == state:
					state = 'a'
				case r == '\\' && state == '"':
					escaped = state
					state = '\\'
				default:
					tok = append(tok, r)
				}
			case state == '\\':
				if !ok {
					return nil, errNoClosingQuote
				}
				if (escaped == '\'' || escaped == '"') && r != state && r != escaped {
					tok = append(tok, state)
				}
				tok = append(tok, r)
				state = escaped
			default: // 'a' or 'c'
				switch {
				case !ok:
					state = 0
					break token
				case in(r, ws):
					state = ' '
					if len(tok) > 0 || quoted {
						break token
					}
				case isComment(r):
					readline()
					state = ' '
					if len(tok) > 0 || quoted {
						break token
					}
				case state == 'c':
					if in(r, punct) {
						tok = append(tok, r)
					} else {
						if !in(r, ws) {
							pushback = append(pushback, r)
						}
						state = ' '
						break token
					}
				case r == '\'' || r == '"':
					state = r
				case r == '\\':
					escaped = 'a'
					state = '\\'
				case !in(r, punct):
					tok = append(tok, r)
				default:
					pushback = append(pushback, r)
					state = ' '
					if len(tok) > 0 || quoted {
						break token
					}
				}
			}
		}
		if len(tok) > 0 || quoted {
			out = append(out, string(tok))
		}
	}
	return out, nil
}

type hookError string

func (e hookError) Error() string { return string(e) }

const errNoClosingQuote = hookError("no closing quotation")
