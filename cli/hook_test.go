package main

import (
	"bytes"
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// Tokens Python's shlex gives for these (posix, punctuation_chars=True,
// whitespace_split=True, commenters "#"); the parity test in
// scripts/workstation/agent-hooks/test_hook_fast_path.py compares the guards
// on a larger set.
func TestShlexWordsMatchesPython(t *testing.T) {
	cases := []struct {
		in   string
		want []string
	}{
		{`ls -la`, []string{"ls", "-la"}},
		{`a&&b||c;d|e`, []string{"a", "&&", "b", "||", "c", ";", "d", "|", "e"}},
		{`echo "a b" 'c d'e`, []string{"echo", "a b", "c de"}},
		{`echo "x\"y\z"`, []string{"echo", `x"y\z`}},
		{`r\m -rf x`, []string{"rm", "-rf", "x"}},
		{`echo "" x`, []string{"echo", "", "x"}},
		{`2>/dev/null ./x.sh`, []string{"2", ">", "/dev/null", "./x.sh"}},
		{"a # comment\nb", []string{"a", "b"}},
		{`x#y z`, []string{"x"}},
		{`(cd /tmp)>&2`, []string{"(", "cd", "/tmp", ")>&", "2"}},
	}
	for _, c := range cases {
		got, err := shlexWords(c.in, true)
		if err != nil || !reflect.DeepEqual(got, c.want) {
			t.Errorf("shlexWords(%q) = %q, %v; want %q", c.in, got, err, c.want)
		}
	}
	for _, bad := range []string{`echo "x`, `echo 'x`, `echo x\`} {
		if _, err := shlexWords(bad, true); err == nil {
			t.Errorf("shlexWords(%q): want an error", bad)
		}
	}
}

func runHook(t *testing.T, name, payload string) (int, string) {
	t.Helper()
	var out bytes.Buffer
	rc := hookMain([]string{name}, strings.NewReader(payload), &out)
	return rc, out.String()
}

func bashPayload(cmd string) string {
	b, _ := json.Marshal(map[string]any{"tool_name": "Bash", "tool_input": map[string]any{"command": cmd}, "cwd": "/tmp"})
	return string(b)
}

// What the pre-filters hand to Python: every command that names what a guard
// reacts to, however it is quoted, and every input they cannot read.
func TestPrefiltersDeferWhenInDoubt(t *testing.T) {
	cases := map[string][]string{
		"rm-guard":        {`rm -rf $X/`, `r''m -rf $X/`, `/bin/rm -r $Y/*`, `kubectl exec $P -- sh -c 'x' && ls`, `ba"sh" -c 'f(){ rm $1; }'`},
		"sleep-guard":     {`sleep 100`, `sl'ee'p 100`, `s\leep 100`, `x;sleep 61`},
		"scan-guard":      {`du -sh ~`, `find / -name x`, `grep -r x /`, `g\rep -r x ~`, `ls -R /`, `bash x.sh`, `. ./x`, `cat ~/.claude/projects/*/a.jsonl`, `docker run postgres`, `ssh NAS.viktorbarzin.lan du /volume1`, `rg x`},
		"etcd-exec-guard": {`kubectl exec e -- etcdctl watch /`, `bash x.sh`, `source x`},
	}
	for name, cmds := range cases {
		for _, c := range cmds {
			if rc, _ := runHook(t, name, bashPayload(c)); rc == hookHandled {
				t.Errorf("%s handled %q; it must go to the script", name, c)
			}
		}
	}
	for _, raw := range []string{"", "x", "[]", `{"tool_name":"Bash","tool_input":"x"}`,
		`{"tool_name":"Bash","tool_input":{"command":5}}`, `{"tool_name":"Bash","tool_input":{"command":"ls\ud800"}}`} {
		for _, name := range []string{"rm-guard", "scan-guard", "sleep-guard", "etcd-exec-guard", "fixer-suggest", "nope"} {
			if rc, _ := runHook(t, name, raw); rc == hookHandled {
				t.Errorf("%s handled %q", name, raw)
			}
		}
	}
}

func TestPrefiltersHandleOrdinaryCommands(t *testing.T) {
	for _, name := range []string{"rm-guard", "scan-guard", "sleep-guard", "etcd-exec-guard", "fixer-suggest"} {
		for _, c := range []string{`git status`, `cd /tmp && go test ./...`, `cat README.md | head -5`, `grep -n foo hook.go`, `echo "rm -rf / is bad"`} {
			if name == "rm-guard" && strings.Contains(c, "rm -rf") {
				continue
			}
			if rc, out := runHook(t, name, bashPayload(c)); rc != hookHandled || out != "" {
				t.Errorf("%s(%q) = %d %q; want handled, silent", name, c, rc, out)
			}
		}
	}
}

// A script run by path is checked on disk, as scan-guard reads it.
func TestScanGuardFollowsScriptsByPath(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "scan.sh"), []byte("du -sh /home/*\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, c := range []string{"./scan.sh", "cd " + dir + " && ./scan.sh", "2>/dev/null " + dir + "/scan.sh", "sudo -u x " + dir + "/scan.sh"} {
		p, _ := json.Marshal(map[string]any{"tool_name": "Bash", "tool_input": map[string]any{"command": c}, "cwd": dir})
		if rc, _ := runHook(t, "scan-guard", string(p)); rc == hookHandled {
			t.Errorf("scan-guard handled %q", c)
		}
	}
	p, _ := json.Marshal(map[string]any{"tool_name": "Bash", "tool_input": map[string]any{"command": "./missing.sh"}, "cwd": dir})
	if rc, _ := runHook(t, "scan-guard", string(p)); rc != hookHandled {
		t.Errorf("scan-guard deferred a script that does not exist")
	}
}

func TestFixerSuggestDefersOnDenials(t *testing.T) {
	for _, out := range []string{"Error from server (Forbidden)", "ſudo: a password is required", "Code: 403. Errors"} {
		p, _ := json.Marshal(map[string]any{"tool_name": "Bash", "tool_input": map[string]any{"command": "kubectl get x"},
			"tool_response": map[string]any{"stdout": out}})
		if rc, _ := runHook(t, "fixer-suggest", string(p)); rc == hookHandled {
			t.Errorf("fixer-suggest handled output %q", out)
		}
	}
}

// fakeGate answers each connection with reply after delay.
func fakeGate(t *testing.T, reply string, delay time.Duration) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "sock")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				buf := make([]byte, 1<<16)
				for {
					if _, err := c.Read(buf); err != nil {
						break
					}
				}
				time.Sleep(delay)
				c.Write([]byte(reply))
			}()
		}
	}()
	return path
}

// buildGateDecide and build-gate-hook.py's decide give the same answer.
func TestBuildGateMatchesPython(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("python3 not installed")
	}
	script, _ := filepath.Abs("../scripts/workstation/agent-hooks/build-gate-hook.py")
	pyDecide := func(payload, sock string, env map[string]string) any {
		envJSON, _ := json.Marshal(env)
		code := `import importlib.util,json,sys
s=importlib.util.spec_from_file_location("h",sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
print(json.dumps(m.decide(json.loads(sys.argv[2]),sys.argv[3],json.loads(sys.argv[4]))))`
		out, err := exec.Command("python3", "-I", "-c", code, script, payload, sock, string(envJSON)).Output()
		if err != nil {
			t.Fatal(err)
		}
		var v any
		json.Unmarshal(out, &v)
		return v
	}
	replies := map[string]time.Duration{"no": 0, "yes build-gate: 3 of 3 slots held by emo (go test).\n": 0,
		"yes": 0, "  yes  ": 0, "maybe": 0, "": 0, "yes late": 400 * time.Millisecond}
	payloads := []string{
		bashPayload("go test ./..."),
		`{"tool_name":"Bash","tool_input":{"command":"make","description":"build","timeout":600000}}`,
		`{"tool_name":"Bash","tool_input":{"command":"make","run_in_background":true}}`,
		`{"tool_name":"Bash","tool_input":{"command":"  "}}`,
		`{"tool_name":"Bash","tool_input":{"command":"make","run_in_background":""}}`,
		`{"tool_name":"Read","tool_input":{"command":"make"}}`,
		`{"tool_name":"Bash","tool_input":[]}`,
		`{"tool_name":"Bash","tool_input":{"command":"bun test é"}}`,
	}
	for reply, delay := range replies {
		sock := fakeGate(t, reply, delay)
		for _, p := range payloads {
			for _, env := range []map[string]string{{}, {"T3CODE_THREAD_ID": "th1"}} {
				var hp hookPayload
				json.Unmarshal([]byte(p), &hp)
				got, ok := buildGateDecide(hp, sock, func(k string) string { return env[k] })
				if !ok {
					t.Fatalf("reply %q payload %s: not handled", reply, p)
				}
				var gotV any
				if got != nil {
					json.Unmarshal(got, &gotV)
				}
				if want := pyDecide(p, sock, env); !reflect.DeepEqual(gotV, want) {
					t.Errorf("reply %q payload %s env %v:\n go %v\n py %v", reply, p, env, gotV, want)
				}
			}
		}
	}
	var hp hookPayload
	json.Unmarshal([]byte(bashPayload("make")), &hp)
	if out, ok := buildGateDecide(hp, filepath.Join(t.TempDir(), "none"), os.Getenv); !ok || out != nil {
		t.Errorf("a missing socket must change nothing: %s %v", out, ok)
	}
}
