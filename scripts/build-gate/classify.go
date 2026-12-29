package main

// What counts as heavy and what is an agent: specs/010-build-gate/contracts/
// classification.md. The daemon classifies a held process's full argv here,
// the BPF candidates and roots maps are generated from these tables at load,
// and the Claude hook's would-wait question is answered from them, so the
// kernel, the daemon and the hook cannot disagree.

import (
	"fmt"
	"path"
	"strings"
)

// Verdict is the result of classifying one command.
type Verdict struct {
	Heavy bool
	Rule  string // the table row that matched, for logs; empty when light
}

var light = Verdict{}

func heavy(rule string) Verdict { return Verdict{Heavy: true, Rule: rule} }

// rule classifies the words after the program name.
type rule func(prog string, args []string, depth int) Verdict

// rules is the "Heavy" table, keyed by program name.
var rules = map[string]rule{}

func init() {
	for name, r := range map[string]rule{
		"docker":     dockerRule,
		"bun":        bunRule,
		"bunx":       runnerRule,
		"npx":        runnerRule,
		"npm":        packageRule,
		"pnpm":       packageRule,
		"yarn":       packageRule,
		"go":         goRule,
		"cargo":      cargoRule,
		"uv":         uvRule,
		"pip":        pipRule,
		"pip3":       pipRule,
		"node":       nodeRule,
		"pytest":     always,
		"vitest":     always,
		"jest":       always,
		"playwright": playwrightRule,
		"tsc":        tscRule,
		"gradle":     always,
		"gradlew":    always,
		"env":        envRule,
	} {
		rules[name] = r
	}
	for _, name := range pythonNames() {
		rules[name] = pythonRule
	}
}

// pythonNames lists python, python3 and python3.N: comm is an exact map key
// in the kernel, so the versions are spelled out.
func pythonNames() []string {
	names := []string{"python", "python3"}
	for minor := 6; minor <= 20; minor++ {
		names = append(names, fmt.Sprintf("python3.%d", minor))
	}
	return names
}

// CandidateComms is the BPF candidates map: every comm with a rule, env
// included. The kernel stops these in agent trees; Classify decides.
func CandidateComms() []string {
	out := make([]string, 0, len(rules))
	for name := range rules {
		out = append(out, name)
	}
	return out
}

const commLen = 15 // TASK_COMM_LEN minus the NUL

func commOf(word string) string {
	b := path.Base(word)
	if len(b) > commLen {
		b = b[:commLen]
	}
	return b
}

// programStart skips interpreter words: a `#!/usr/bin/env node` script
// arrives as `/usr/bin/env node /usr/bin/npm ci`, so the program starts at
// the first word whose basename, cut like a comm, equals comm.
func programStart(comm string, argv []string) (string, []string) {
	for i, w := range argv {
		if commOf(w) == comm {
			return path.Base(w), argv[i+1:]
		}
	}
	if len(argv) == 0 {
		return comm, nil
	}
	return comm, argv[1:]
}

// Classify decides whether one exec is heavy, from the kernel's comm and the
// process's full argv.
func Classify(comm string, argv []string) Verdict {
	prog, args := programStart(comm, argv)
	return classifyProgram(prog, args, 0)
}

// ClassifyArgv classifies a command whose first word is the program, as a
// shell would run it.
func ClassifyArgv(argv []string) Verdict {
	if len(argv) == 0 {
		return light
	}
	return classifyProgram(path.Base(argv[0]), argv[1:], 0)
}

const maxDepth = 6

func classifyProgram(prog string, args []string, depth int) Verdict {
	if depth > maxDepth {
		return light
	}
	r, ok := rules[prog]
	if !ok {
		return light
	}
	return r(prog, args, depth)
}

// scriptName turns a script path into the program it stands for:
// /usr/lib/node_modules/npm/bin/npm-cli.js is npm, pnpm.cjs is pnpm,
// vitest.mjs is vitest.
func scriptName(p string) string {
	b := path.Base(p)
	for _, ext := range []string{".js", ".mjs", ".cjs", ".py"} {
		b = strings.TrimSuffix(b, ext)
	}
	return strings.TrimSuffix(b, "-cli")
}

// classifyScript classifies `<interpreter> <script> args` as the script.
func classifyScript(script string, args []string, depth int) Verdict {
	return classifyProgram(scriptName(script), args, depth+1)
}

// skipFlags drops global flags before a subcommand. A flag in valued takes
// the next word as its value unless written --flag=value; any other word
// starting with "-" is skipped alone, as is a cargo `+toolchain`. "--" ends
// the flags.
func skipFlags(args []string, valued map[string]bool) []string {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			return args[i+1:]
		case strings.HasPrefix(a, "-") && len(a) > 1:
			if valued[a] {
				i++
			}
		case strings.HasPrefix(a, "+"):
		default:
			return args[i:]
		}
	}
	return nil
}

func set(words ...string) map[string]bool {
	m := make(map[string]bool, len(words))
	for _, w := range words {
		m[w] = true
	}
	return m
}

func has(args []string, words ...string) bool {
	for _, a := range args {
		for _, w := range words {
			if a == w {
				return true
			}
		}
	}
	return false
}

func first(args []string) string {
	if len(args) == 0 {
		return ""
	}
	return args[0]
}

func always(prog string, _ []string, _ int) Verdict { return heavy(prog) }

var (
	dockerFlags  = set("-c", "--context", "-H", "--host", "--config", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey")
	composeFlags = set("-f", "--file", "-p", "--project-name", "--profile", "--env-file", "--project-directory", "--ansi", "--parallel", "--progress")
	buildxFlags  = set("--builder")
)

func dockerRule(_ string, args []string, _ int) Verdict {
	rest := skipFlags(args, dockerFlags)
	sub := skipFlags(tail(rest), nil)
	switch first(rest) {
	case "build":
		return heavy("docker build")
	case "buildx":
		sub = skipFlags(tail(rest), buildxFlags)
		if s := first(sub); s == "build" || s == "bake" {
			return heavy("docker buildx " + s)
		}
	case "compose":
		sub = skipFlags(tail(rest), composeFlags)
		switch first(sub) {
		case "build":
			return heavy("docker compose build")
		case "up":
			if has(sub[1:], "--build") {
				return heavy("docker compose up --build")
			}
		}
	case "image":
		if first(sub) == "build" {
			return heavy("docker image build")
		}
	}
	return light
}

func tail(args []string) []string {
	if len(args) == 0 {
		return nil
	}
	return args[1:]
}

var bunFlags = set("--cwd", "-c", "--config")

func bunRule(_ string, args []string, depth int) Verdict {
	rest := skipFlags(args, bunFlags)
	sub := first(rest)
	switch sub {
	case "install", "i", "add", "test":
		return heavy("bun " + sub)
	case "run":
		return runScript("bun", skipFlags(rest[1:], bunFlags))
	case "":
		return light
	}
	if looksLikeScript(sub) {
		return classifyScript(sub, rest[1:], depth)
	}
	return light
}

// looksLikeScript tells a script path from a subcommand: bun x.ts, bun ./a.
func looksLikeScript(word string) bool {
	if strings.Contains(word, "/") {
		return true
	}
	for _, ext := range []string{".js", ".mjs", ".cjs", ".ts", ".mts", ".tsx"} {
		if strings.HasSuffix(word, ext) {
			return true
		}
	}
	return false
}

// runScript is `<tool> run <script>`: test* and build are heavy.
func runScript(tool string, rest []string) Verdict {
	name := first(rest)
	if strings.HasPrefix(name, "test") || name == "build" {
		return heavy(tool + " run " + name)
	}
	return light
}

var runnerFlags = set("-p", "--package")

// runnerRule is the bunx, npx row and the `exec` of npm, pnpm and yarn: the
// first non-flag word is the tool, with an @version allowed.
func runnerRule(prog string, args []string, _ int) Verdict {
	rest := skipFlags(args, runnerFlags)
	tool := packageName(first(rest))
	more := tail(rest)
	switch tool {
	case "vitest", "jest":
		return heavy(prog + " " + tool)
	case "playwright":
		if first(skipFlags(more, nil)) == "test" {
			return heavy(prog + " playwright test")
		}
	case "tsc":
		if has(more, "-b", "--build") {
			return heavy(prog + " tsc -b")
		}
	}
	return light
}

// packageName drops a version: vitest@2.1.0 is vitest, @scope/x@1 is @scope/x.
func packageName(spec string) string {
	if i := strings.LastIndex(spec, "@"); i > 0 {
		return spec[:i]
	}
	return spec
}

var packageFlags = map[string]map[string]bool{
	"npm":  set("--prefix", "-w", "--workspace", "--userconfig", "--cache", "--registry", "--loglevel"),
	"pnpm": set("-C", "--dir", "--filter", "-F", "--reporter", "--loglevel"),
	"yarn": set("--cwd"),
}

func packageRule(prog string, args []string, depth int) Verdict {
	rest := skipFlags(args, packageFlags[prog])
	if len(rest) == 0 {
		// Bare yarn installs; yarn --version and yarn --help do not.
		if prog == "yarn" && !has(args, "--version", "-v", "--help", "-h") {
			return heavy("yarn")
		}
		return light
	}
	switch sub := rest[0]; sub {
	case "install", "i", "ci", "add", "test", "t":
		return heavy(prog + " " + sub)
	case "run", "run-script":
		return runScript(prog, skipFlags(rest[1:], nil))
	case "exec":
		return runnerRule(prog+" exec", rest[1:], depth)
	}
	return light
}

func goRule(_ string, args []string, _ int) Verdict {
	switch sub := first(skipFlags(args, set("-C"))); sub {
	case "build", "test", "install", "vet":
		return heavy("go " + sub)
	}
	return light
}

func cargoRule(_ string, args []string, _ int) Verdict {
	switch sub := first(skipFlags(args, set("-Z", "--config", "--color", "-C"))); sub {
	case "build", "test", "check", "install":
		return heavy("cargo " + sub)
	}
	return light
}

var (
	uvFlags    = set("--directory", "--project", "--cache-dir", "-p", "--python", "--config-file")
	uvRunFlags = set("--with", "--with-requirements", "--python", "-p", "--package", "--extra",
		"--group", "--directory", "--project", "--env-file", "--from")
)

func uvRule(_ string, args []string, depth int) Verdict {
	rest := skipFlags(args, uvFlags)
	switch first(rest) {
	case "sync":
		return heavy("uv sync")
	case "pip":
		if first(skipFlags(rest[1:], nil)) == "install" {
			return heavy("uv pip install")
		}
	case "run":
		cmd := skipFlags(rest[1:], uvRunFlags)
		if len(cmd) > 0 {
			if v := classifyProgram(path.Base(cmd[0]), cmd[1:], depth+1); v.Heavy {
				return heavy("uv run " + v.Rule)
			}
		}
	}
	return light
}

var pipFlags = set("--python", "--log", "--proxy", "--cache-dir", "--retries", "--timeout")

func pipRule(prog string, args []string, _ int) Verdict {
	if first(skipFlags(args, pipFlags)) == "install" {
		return heavy(prog + " install")
	}
	return light
}

var pythonValueFlags = set("-W", "-X", "-Q")

func pythonRule(prog string, args []string, depth int) Verdict {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "-m":
			mod, rest := "", []string(nil)
			if i+1 < len(args) {
				mod, rest = args[i+1], args[i+2:]
			}
			switch mod {
			case "pytest":
				return heavy(prog + " -m pytest")
			case "pip":
				if pipRule("pip", rest, depth).Heavy {
					return heavy(prog + " -m pip install")
				}
			}
			return light
		case a == "-c":
			return light
		case strings.HasPrefix(a, "-"):
			if pythonValueFlags[a] {
				i++
			}
		default:
			return classifyScript(a, args[i+1:], depth)
		}
	}
	return light
}

var nodeValueFlags = set("-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions")

func nodeRule(_ string, args []string, depth int) Verdict {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "-e" || a == "--eval" || a == "-p" || a == "--print":
			return light
		case strings.HasPrefix(a, "-"):
			if nodeValueFlags[a] {
				i++
			}
		default:
			return classifyScript(a, args[i+1:], depth)
		}
	}
	return light
}

func playwrightRule(_ string, args []string, _ int) Verdict {
	if first(skipFlags(args, nil)) == "test" {
		return heavy("playwright test")
	}
	return light
}

func tscRule(_ string, args []string, _ int) Verdict {
	if has(args, "-b", "--build") {
		return heavy("tsc -b")
	}
	return light
}

var envValueFlags = set("-u", "--unset", "-C", "--chdir", "-S", "--split-string")

// envRule is `env [flags] [NAME=value...] program args`.
func envRule(_ string, args []string, depth int) Verdict {
	i := 0
words:
	for i < len(args) {
		a := args[i]
		switch {
		case a == "--":
			i++
			break words
		case strings.HasPrefix(a, "-") && len(a) > 1:
			if envValueFlags[a] {
				i++
			}
			i++
		case strings.Contains(a, "="):
			i++
		default:
			break words
		}
	}
	if i >= len(args) {
		return light
	}
	return classifyProgram(path.Base(args[i]), args[i+1:], depth+1)
}

// Root is one row of the "Agent roots" table: an exec of Comm whose argv
// contains Needle (any argv when empty) marks its tree as an agent's.
type Root struct {
	Comm   string
	Needle string
}

// DefaultRoots is the agent roots table in the --roots flag's syntax:
// comma-separated comm or comm:needle.
const DefaultRoots = "claude,codex,pi,node:@anthropic-ai/claude-code/cli.js,node:/pi-coding-agent/"

// ClearComm is the comm whose exec clears both marks, so a tmux server an
// agent starts never marks a person's later panes.
const ClearComm = "tmux"

const (
	maxNeedle       = 48 // NEEDLE_LEN in gate.bpf.c
	maxNeedlesPerOp = 2  // NEEDLES in gate.bpf.c
)

// ParseRoots parses the --roots flag.
func ParseRoots(spec string) ([]Root, error) {
	var out []Root
	per := map[string]int{}
	for _, item := range strings.Split(spec, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		comm, needle, _ := strings.Cut(item, ":")
		switch {
		case len(comm) == 0 || len(comm) > commLen:
			return nil, fmt.Errorf("root %q: a comm is 1 to %d bytes", item, commLen)
		case len(needle) > maxNeedle:
			return nil, fmt.Errorf("root %q: a needle is at most %d bytes", item, maxNeedle)
		case comm == ClearComm:
			return nil, fmt.Errorf("root %q: %s clears marks and cannot be a root", item, ClearComm)
		}
		per[comm]++
		if per[comm] > maxNeedlesPerOp {
			return nil, fmt.Errorf("root %q: at most %d needles per comm", comm, maxNeedlesPerOp)
		}
		out = append(out, Root{Comm: comm, Needle: needle})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no agent roots in %q", spec)
	}
	return out, nil
}

// RootMatches is the kernel's root test in Go, for marking agent trees that
// were running before the programs were first loaded. cmdline is the argv
// joined with spaces; the kernel searches only its first 256 bytes.
func RootMatches(roots []Root, comm, cmdline string) bool {
	if len(cmdline) > 256 {
		cmdline = cmdline[:256]
	}
	for _, r := range roots {
		if r.Comm == comm && (r.Needle == "" || strings.Contains(cmdline, r.Needle)) {
			return true
		}
	}
	return false
}
