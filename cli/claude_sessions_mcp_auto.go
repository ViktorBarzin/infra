package main

// `homelab claude-sessions mcp-secrets auto-capture`: the capture an admin
// used to run by hand after every deliberate MCP config change (a new server,
// the MCP sync rewriting an entry). Run as root by
// claude-sessions-mcp-capture.service after each successful ingest, with the
// devvm's own Vault token in mcpCaptureTokenFile (policy devvm-mcp-capture,
// which reads and writes only secret/workstation/+/mcp). t3-provision-users
// mints that token on an admin pass when it is missing or dead.
//
// A user is captured only when a live entry is new or changed since the last
// capture, and only once their home is settled: the live box ("already
// ingesting"), or a rebuilt home whose MCP secrets fill has run. Before the
// fill, a restored home holds its entries without their secrets; capturing
// it then would make the record forget the entries the fill has yet to put
// back and hide them from ClaudeSessionsMCPSecretsUnfilled. An entry that was
// only removed (nothing new) still waits for a hand capture, since on a
// rebuilt box that is how a failed fill looks.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

const mcpCaptureTokenFile = "/var/lib/claude-sessions-ingest/mcp-capture.vault-token"

// mcpHomeSettled reports whether the user's home holds its MCP secrets as
// the user left them, by the markers restore --rebuild and t3-provision-users
// write in the ingest state directory.
func mcpHomeSettled(stateDir, user string) bool {
	b, err := os.ReadFile(filepath.Join(stateDir, "restored", user))
	if err != nil {
		return false
	}
	if strings.HasPrefix(string(b), "already ingesting") {
		return true
	}
	_, err = os.Lstat(filepath.Join(stateDir, "mcp-filled", user))
	return err == nil
}

// autoCaptureMCP captures every settled home under homesRoot that has new or
// changed MCP entries, and returns how many it captured. A failure for one
// user is logged and the rest go on; the first error is returned.
func autoCaptureMCP(kv mcpKV, homesRoot, stateDir string, writerFor func(user, home string) (homeWriter, error), log io.Writer) (int, error) {
	homes, err := os.ReadDir(homesRoot)
	if err != nil {
		return 0, err
	}
	var first error
	captured := 0
	for _, h := range homes {
		who, home := h.Name(), filepath.Join(homesRoot, h.Name())
		if !h.IsDir() || !restoreUserRe().MatchString(who) || !mcpHomeSettled(stateDir, who) {
			continue
		}
		pending, err := uncapturedMCPEntries(home)
		if err == nil && len(pending) == 0 {
			continue
		}
		var names []string
		if err == nil {
			var w homeWriter
			if w, err = writerFor(who, home); err == nil {
				names, err = captureAndRecord(kv, who, home, w)
			}
		}
		if err != nil {
			fmt.Fprintf(log, "mcp-secrets auto-capture WARN user=%s: %v\n", who, err)
			if first == nil {
				first = fmt.Errorf("user %s: %w", who, err)
			}
			continue
		}
		captured++
		fmt.Fprintf(log, "mcp-secrets auto-capture user=%s: %d entries kept in %s, new or changed: %s\n",
			who, len(names), mcpSecretsPath(who), strings.Join(pending, ", "))
	}
	return captured, first
}

// mcpAutoCapture is the verb: it reads the devvm's capture token, renews it
// (a periodic token lives while it is renewed; this runs hourly), and
// captures.
func mcpAutoCapture(args []string) error {
	if len(args) > 0 {
		return fmt.Errorf("auto-capture takes no arguments\n%s", mcpSecretsUsage)
	}
	if os.Geteuid() != 0 {
		return errors.New("auto-capture reads every user's home: run it as root")
	}
	tok, err := os.ReadFile(mcpCaptureTokenFile)
	if errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("%s is missing: an admin pass of t3-provision-users mints it (docs/runbooks/devvm-credentials.md)", mcpCaptureTokenFile)
	} else if err != nil {
		return err
	}
	os.Setenv("VAULT_TOKEN", strings.TrimSpace(string(tok)))
	ensureVaultAddr()
	if out, err := exec.Command("vault", "token", "renew", "-format=json").CombinedOutput(); err != nil {
		return fmt.Errorf("renewing the capture token in %s: %v: %s (an admin pass of t3-provision-users mints a new one)",
			mcpCaptureTokenFile, err, lastLine(string(out)))
	}
	n, err := autoCaptureMCP(vaultCLI{}, "/home", filepath.Dir(claudeSessionsState), func(who, home string) (homeWriter, error) {
		u, err := user.Lookup(who)
		if err != nil {
			return nil, err
		}
		fi, err := os.Lstat(home)
		if err != nil {
			return nil, err
		}
		return mcpHomeWriter(who, u, home, strconv.FormatUint(uint64(fi.Sys().(*syscall.Stat_t).Uid), 10))
	}, os.Stderr)
	fmt.Fprintf(os.Stderr, "mcp-secrets auto-capture status=%s users_captured=%d\n", map[bool]string{true: "ok", false: "error"}[err == nil], n)
	return err
}
