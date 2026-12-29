package main

import (
	"sort"
	"strings"
	"testing"
)

// One case per row of specs/010-build-gate/contracts/classification.md,
// light rows included. comm is what the kernel reports at exec: the basename
// of the path passed to exec, cut to 15 bytes.
type classCase struct {
	row   string // the table row or argv rule the case covers
	comm  string
	argv  string // split on spaces
	heavy bool
}

var classCases = []classCase{
	// docker | heavy.image-builds
	{"docker build", "docker", "docker build .", true},
	{"docker buildx build", "docker", "docker buildx build -t x .", true},
	{"docker buildx bake", "docker", "docker buildx bake", true},
	{"docker compose build", "docker", "docker compose build", true},
	{"docker compose up --build", "docker", "docker compose up -d --build", true},
	{"docker image build", "docker", "docker image build .", true},
	{"docker global flag --context", "docker", "docker --context remote build .", true},
	{"docker global flag -H", "docker", "docker -H unix:///x.sock build .", true},
	{"docker compose -f", "docker", "docker compose -f c.yml build", true},
	{"docker light ps", "docker", "docker ps", false},
	{"docker light compose up", "docker", "docker compose up -d", false},
	{"docker light run", "docker", "docker run --rm alpine true", false},
	{"docker light buildx ls", "docker", "docker buildx ls", false},

	// bun | heavy.installs, heavy.tests
	{"bun install", "bun", "bun install", true},
	{"bun i", "bun", "bun i", true},
	{"bun add", "bun", "bun add zod", true},
	{"bun test", "bun", "bun test", true},
	{"bun run test*", "bun", "bun run test:unit", true},
	{"bun run build", "bun", "bun run build", true},
	{"bun global flag --cwd", "bun", "bun --cwd app install", true},
	{"bun light run dev", "bun", "bun run dev", false},
	{"bun light script", "bun", "bun scripts/seed.ts", false},

	// bunx, npx | heavy.tests, heavy.compilers
	{"npx vitest", "npx", "npx vitest run", true},
	{"npx jest", "npx", "npx jest", true},
	{"npx playwright test", "npx", "npx playwright test", true},
	{"npx tsc -b", "npx", "npx tsc -b", true},
	{"npx tsc --build", "npx", "npx tsc --build", true},
	{"npx -y vitest", "npx", "npx -y vitest@2.1.0", true},
	{"npx --package value flag", "npx", "npx --package vitest vitest", true},
	{"bunx vitest", "bunx", "bunx vitest", true},
	{"bunx --bun vitest", "bunx", "bunx --bun vitest", true},
	{"npx light playwright show-report", "npx", "npx playwright show-report", false},
	{"npx light prettier", "npx", "npx prettier --write .", false},
	{"npx light tsc --noEmit", "npx", "npx tsc --noEmit", false},

	// npm, pnpm, yarn | heavy.installs, heavy.tests
	{"npm install", "npm", "npm install", true},
	{"npm i", "npm", "npm i", true},
	{"npm ci", "npm", "npm ci", true},
	{"npm test", "npm", "npm test", true},
	{"npm t", "npm", "npm t", true},
	{"npm run test*", "npm", "npm run test:e2e", true},
	{"npm run build", "npm", "npm run build", true},
	{"npm exec vitest", "npm", "npm exec -- vitest", true},
	{"npm global flag --prefix", "npm", "npm --prefix x ci", true},
	{"pnpm install", "pnpm", "pnpm install", true},
	{"pnpm add", "pnpm", "pnpm add zod", true},
	{"pnpm exec vitest", "pnpm", "pnpm exec vitest run", true},
	{"pnpm global flag -C", "pnpm", "pnpm -C d install", true},
	{"pnpm global flag --filter", "pnpm", "pnpm --filter web test", true},
	{"yarn bare", "yarn", "yarn", true},
	{"yarn install", "yarn", "yarn install", true},
	{"yarn test", "yarn", "yarn test", true},
	{"yarn global flag --cwd", "yarn", "yarn --cwd x install", true},
	{"npm light view", "npm", "npm view react version", false},
	{"npm light run dev", "npm", "npm run dev", false},
	{"pnpm light exec prettier", "pnpm", "pnpm exec prettier .", false},
	{"yarn bare with flags", "yarn", "yarn --frozen-lockfile", true},
	{"yarn light --version", "yarn", "yarn --version", false},

	// go | heavy.compilers, heavy.tests
	{"go build", "go", "go build ./...", true},
	{"go test", "go", "go test ./...", true},
	{"go install", "go", "go install ./cmd/x", true},
	{"go vet", "go", "go vet ./...", true},
	{"go global flag -C", "go", "go -C d test ./...", true},
	{"go light version", "go", "go version", false},
	{"go light env", "go", "go env GOPATH", false},
	{"go light mod tidy", "go", "go mod tidy", false},

	// cargo | heavy.compilers
	{"cargo build", "cargo", "cargo build --release", true},
	{"cargo test", "cargo", "cargo test", true},
	{"cargo check", "cargo", "cargo check", true},
	{"cargo install", "cargo", "cargo install ripgrep", true},
	{"cargo +toolchain", "cargo", "cargo +nightly build", true},
	{"cargo light fmt", "cargo", "cargo fmt", false},

	// uv | heavy.installs, heavy.tests
	{"uv sync", "uv", "uv sync", true},
	{"uv pip install", "uv", "uv pip install -r req.txt", true},
	{"uv run pytest", "uv", "uv run pytest -x", true},
	{"uv run python -m pytest", "uv", "uv run python -m pytest", true},
	{"uv global flag --directory", "uv", "uv --directory d sync", true},
	{"uv light run ruff", "uv", "uv run ruff check", false},
	{"uv light pip list", "uv", "uv pip list", false},

	// pip, pip3 | heavy.installs
	{"pip install", "pip", "pip install requests", true},
	{"pip3 install", "pip3", "pip3 install -e .", true},
	{"pip light list", "pip", "pip list", false},

	// python, python3, python3.* | heavy.tests, heavy.installs
	{"python -m pytest", "python", "python -m pytest", true},
	{"python3 -m pytest", "python3", "python3 -u -m pytest tests", true},
	{"python3.12 -m pytest", "python3.12", "python3.12 -m pytest", true},
	{"python3 -m pip install", "python3", "python3 -m pip install x", true},
	{"python3 script .venv/bin/pytest", "python3", "python3 /home/u/repo/.venv/bin/pytest -q", true},
	{"python3 light script", "python3", "python3 manage.py runserver", false},
	{"python3 light -c", "python3", "python3 -c pass", false},
	{"python3 light -m pip list", "python3", "python3 -m pip list", false},

	// node | heavy.tests, heavy.compilers
	{"node /vitest.mjs", "node", "node /r/node_modules/vitest/vitest.mjs run", true},
	{"node /vitest", "node", "node /r/node_modules/.bin/vitest", true},
	{"node /jest", "node", "node /r/node_modules/.bin/jest", true},
	{"node /jest.js", "node", "node /r/node_modules/jest/bin/jest.js", true},
	{"node /playwright test", "node", "node /r/node_modules/.bin/playwright test", true},
	{"node /tsc -b", "node", "node /r/node_modules/.bin/tsc -b", true},
	{"node light playwright show-report", "node", "node /r/node_modules/.bin/playwright show-report", false},
	{"node light server", "node", "node server.js", false},
	{"node light -e", "node", "node -e 1", false},
	{"node light claude", "node", "node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js", false},

	// pytest, vitest, jest | heavy.tests
	{"pytest", "pytest", "/home/u/repo/.venv/bin/python /home/u/repo/.venv/bin/pytest", true},
	{"vitest", "vitest", "/usr/bin/env node node_modules/.bin/vitest run", true},
	{"jest", "jest", "/usr/bin/env node node_modules/.bin/jest", true},

	// playwright | heavy.tests
	{"playwright test", "playwright", "/usr/bin/env node node_modules/.bin/playwright test", true},
	{"playwright light install", "playwright", "/usr/bin/env node node_modules/.bin/playwright install", false},

	// tsc | heavy.compilers
	{"tsc -b", "tsc", "/usr/bin/env node node_modules/.bin/tsc -b", true},
	{"tsc --build", "tsc", "tsc --build", true},
	{"tsc light --noEmit", "tsc", "tsc --noEmit", false},

	// gradle, gradlew | heavy.compilers
	{"gradlew by path", "gradlew", "/bin/sh ./gradlew test", true},
	{"gradle", "gradle", "gradle build", true},

	// interpreter words: start after the first word whose basename is comm
	{"interpreter npm ci", "npm", "/usr/bin/env node /usr/bin/npm ci", true},
	{"interpreter node npm ci", "node", "node /usr/bin/npm ci", true},
	{"interpreter node npm-cli.js", "node", "node /usr/lib/node_modules/npm/bin/npm-cli.js install", true},
	{"interpreter node pnpm.cjs", "node", "node /usr/lib/node_modules/pnpm/bin/pnpm.cjs i", true},
	{"interpreter npm view", "npm", "/usr/bin/env node /usr/bin/npm view x", false},
	{"interpreter env go test", "env", "env CGO_ENABLED=0 go test ./...", true},
	{"interpreter env -u flag", "env", "env -u GOFLAGS go build", true},
	{"interpreter env node script", "env", "/usr/bin/env node /usr/bin/npm ci", true},
	{"interpreter env light", "env", "env", false},
	{"interpreter bun script", "bun", "bun /r/node_modules/.bin/vitest", true},
	{"comm cut to 15 bytes", "playwright-test", "/usr/bin/env node /r/bin/playwright-test-runner", false},

	// everything else | heavy.light-passes
	{"light git status", "git", "git status", false},
	{"light make test", "make", "make test", false},
	{"light ls", "ls", "ls -la", false},
}

func TestClassifyContractRows(t *testing.T) {
	for _, c := range classCases {
		got := Classify(c.comm, strings.Fields(c.argv))
		if got.Heavy != c.heavy {
			t.Errorf("%s: Classify(%q, %q).Heavy = %v, want %v", c.row, c.comm, c.argv, got.Heavy, c.heavy)
		}
	}
}

// classification.md, "BPF candidates": every comm of the first column plus
// env. A comm missing here is never stopped, so its heavy rows never wait.
func TestCandidateCommsCoverEveryRow(t *testing.T) {
	got := map[string]bool{}
	for _, c := range CandidateComms() {
		if len(c) > 15 {
			t.Errorf("candidate %q is longer than a comm", c)
		}
		got[c] = true
	}
	want := []string{"docker", "bun", "bunx", "npx", "npm", "pnpm", "yarn", "go", "cargo", "uv",
		"pip", "pip3", "python", "python3", "python3.12", "node", "pytest", "vitest", "jest",
		"playwright", "tsc", "gradle", "gradlew", "env"}
	for _, w := range want {
		if !got[w] {
			t.Errorf("candidate comm %q missing", w)
		}
	}
	for _, c := range classCases {
		if c.heavy && !got[c.comm] {
			t.Errorf("%s: heavy row's comm %q is not a candidate", c.row, c.comm)
		}
	}
	for _, light := range []string{"git", "make", "ls", "sh", "bash", "zsh", "claude", "tmux"} {
		if got[light] {
			t.Errorf("%q must not be a candidate", light)
		}
	}
}

// classification.md, "Agent roots"; the --roots flag's default.
func TestDefaultRoots(t *testing.T) {
	roots, err := ParseRoots(DefaultRoots)
	if err != nil {
		t.Fatal(err)
	}
	byComm := map[string][]string{}
	for _, r := range roots {
		byComm[r.Comm] = append(byComm[r.Comm], r.Needle)
	}
	for _, comm := range []string{"claude", "codex", "pi"} {
		if n := byComm[comm]; len(n) != 1 || n[0] != "" {
			t.Errorf("root %q: needles %q, want any argv", comm, n)
		}
	}
	node := byComm["node"]
	sort.Strings(node)
	if strings.Join(node, ",") != "/pi-coding-agent/,@anthropic-ai/claude-code/cli.js" {
		t.Errorf("node needles = %q", node)
	}
}

func TestRootMatches(t *testing.T) {
	roots, err := ParseRoots(DefaultRoots)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		comm, cmdline string
		want          bool
	}{
		{"claude", "claude --resume", true},
		{"codex", "/usr/bin/env node /usr/bin/codex", true},
		{"pi", "pi", true},
		{"node", "node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js -p", true},
		{"node", "node /home/u/.npm/lib/node_modules/@mariozechner/pi-coding-agent/dist/cli.js", true},
		{"node", "node server.js", false},
		{"t3", "t3 serve", false},
		{"sshd", "sshd: u@pts/0", false},
		{"tmux", "tmux new -d", false},
	}
	for _, c := range cases {
		if got := RootMatches(roots, c.comm, c.cmdline); got != c.want {
			t.Errorf("RootMatches(%q, %q) = %v, want %v", c.comm, c.cmdline, got, c.want)
		}
	}
}

// The --roots flag for test daemons: a fake root comm, never a real agent.
func TestParseRootsOverride(t *testing.T) {
	roots, err := ParseRoots("bgtest-agent")
	if err != nil || len(roots) != 1 || roots[0].Comm != "bgtest-agent" || roots[0].Needle != "" {
		t.Fatalf("ParseRoots(bgtest-agent) = %+v, %v", roots, err)
	}
	if _, err := ParseRoots("a-comm-name-that-is-too-long"); err == nil {
		t.Error("a root comm over 15 bytes must be refused")
	}
	if _, err := ParseRoots("node:" + strings.Repeat("x", 49)); err == nil {
		t.Error("a needle over 48 bytes must be refused")
	}
	if _, err := ParseRoots(""); err == nil {
		t.Error("an empty root list must be refused")
	}
	if _, err := ParseRoots("tmux"); err == nil {
		t.Error("tmux clears marks and cannot be a root")
	}
}

// contracts/protocol.md: would-wait splits the shell text on ; && || | and
// newlines and classifies each simple command; any heavy part makes the whole
// command heavy.
func TestClassifyShell(t *testing.T) {
	cases := []struct {
		text  string
		heavy bool
	}{
		{"go test ./...", true},
		{"cd web && npm ci", true},
		{"git status; go test ./... | tee out.txt", true},
		{"go vet ./... || true", true},
		{"echo start\nnpm test\necho done", true},
		{"go test ./... &", true},
		{"FOO=1 BAR=2 go test ./...", true},
		{"timeout 600 go test ./...", true},
		{"time npm run build", true},
		{"nice -n 10 docker build .", true},
		{"for d in a b; do go test ./$d; done", true},
		{"(cd x && pytest -q)", true},
		{"npm --prefix web ci 2>&1 | tail -5", true},
		{"go test ./... > /tmp/out 2>&1", true},
		{"git status", false},
		{"docker ps && go version", false},
		{"echo 'go test ./...'", false},
		{"echo \"npm ci\" && ls", false},
		{"git commit -F - <<'EOF'\ngo test ./...\nnpm ci\nEOF", false},
		{"make test", false},
		{"bun run dev", false},
		{"# go test\nls", false},
		{"grep -rn 'go test' .", false},
	}
	for _, c := range cases {
		if got := ClassifyShell(c.text).Heavy; got != c.heavy {
			t.Errorf("ClassifyShell(%q).Heavy = %v, want %v", c.text, got, c.heavy)
		}
	}
}

// quickstart.md check 11 (BPF test 10), classification parity: the daemon's
// argv classification and the hook's would-wait text classification agree
// on every row of the table.
func TestClassifyParityWithShell(t *testing.T) {
	for _, c := range classCases {
		words := strings.Fields(c.argv)
		prog, args := programStart(c.comm, words)
		text := strings.Join(append([]string{prog}, args...), " ")
		if got, want := ClassifyShell(text).Heavy, Classify(c.comm, words).Heavy; got != want {
			t.Errorf("%s: ClassifyShell(%q) = %v, Classify = %v", c.row, text, got, want)
		}
	}
}
