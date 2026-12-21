package main

import (
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

// Viber is a READ-ONLY backend, and unlike wa/messenger/instagram it is not a
// browser automation: Viber has no web client. Instead a Windows host (Proxmox
// VM 300) runs Viber Desktop logged in, a frida live-export copies Viber's own
// unlocked database to a plaintext SQLite file, and that file is synced here.
// `read` and `contacts` parse the synced file; `viber-sync` refreshes it.
// There is no `send`: Viber has the highest, least-reversible ban exposure of
// the four platforms and no supported automation path, so homelab never writes.
// Design + host setup: docs/runbooks/viber-read.md.

//go:embed message_viber.py
var messageViberPy string

//go:embed message_viber_sync.py
var messageViberSyncPy string

// viberCacheDir holds the synced export DB and the self-number sidecar.
func viberCacheDir() string {
	if v := os.Getenv("VIBER_CACHE_DIR"); v != "" {
		return v
	}
	if h, err := os.UserHomeDir(); err == nil {
		return filepath.Join(h, ".local", "share", "homelab", "viber")
	}
	return filepath.Join(".", "viber")
}

func viberDBPath() string { return filepath.Join(viberCacheDir(), "viber_export.db") }

// runEmbeddedPy writes an embedded Python helper to a temp file and runs it with
// uv (stdlib only, no deps), wiring stdout/stderr to the terminal plus extra env.
func runEmbeddedPy(src string, args []string, extraEnv []string) error {
	uv, err := uvPath()
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp("", "homelab-viber-*.py")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.WriteString(src); err != nil {
		tmp.Close()
		return err
	}
	tmp.Close()

	full := append([]string{"run", "--quiet", "--no-project", "--python", "3.12", "--",
		"python", "-I", tmp.Name()}, args...)
	cmd := exec.Command(uv, full...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Env = append(os.Environ(), extraEnv...)
	return cmd.Run()
}

// viberPVEToken reads the Proxmox API token from Vault as "<id>=<secret>".
func viberPVEToken() (string, error) {
	id, err := vaultField("secret/viktor", "proxmox_pm_api_token_id")
	if err != nil {
		return "", err
	}
	secret, err := vaultField("secret/viktor", "proxmox_pm_api_token_secret")
	if err != nil {
		return "", err
	}
	return id + "=" + secret, nil
}

// vaultField reads one field of a KV path with the vault CLI (OIDC token).
func vaultField(path, field string) (string, error) {
	cmd := exec.Command("vault", "kv", "get", "-field="+field, path)
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("vault kv get %s#%s failed (run `vault login -method=oidc`): %w", path, field, err)
	}
	return strings.TrimSpace(string(out)), nil
}

// messageViberSync refreshes the local export DB from the Viber host.
func messageViberSync(args []string) error {
	o, err := parseMessageArgs("viber-sync", args)
	if err != nil {
		return err
	}
	if o.help {
		fmt.Print(messageHelp())
		return nil
	}
	tok, err := viberPVEToken()
	if err != nil {
		return err
	}
	return runEmbeddedPy(messageViberSyncPy, nil, []string{
		"PVE_TOKEN=" + tok,
		"VIBER_CACHE_DIR=" + viberCacheDir(),
	})
}

// messageReadViber refreshes (unless --cached) then prints one chat.
func messageReadViber(o messageOpts) error {
	if !o.cached {
		if err := refreshViber(); err != nil {
			return err
		}
	}
	if _, err := os.Stat(viberDBPath()); err != nil {
		return fmt.Errorf("no Viber export yet at %s; run `homelab message viber-sync`", viberDBPath())
	}
	return runEmbeddedPy(messageViberPy, []string{
		"read", "--db", viberDBPath(), "--to", o.to, "--limit", strconv.Itoa(o.limit),
	}, nil)
}

// messageContactsViber refreshes (unless --cached) then lists chats.
func messageContactsViber(o messageOpts) error {
	if !o.cached {
		if err := refreshViber(); err != nil {
			return err
		}
	}
	if _, err := os.Stat(viberDBPath()); err != nil {
		return fmt.Errorf("no Viber export yet at %s; run `homelab message viber-sync`", viberDBPath())
	}
	return runEmbeddedPy(messageViberPy, []string{
		"contacts", "--db", viberDBPath(), "--search", o.search,
	}, nil)
}

// refreshViber pulls a fresh export; shared by read and contacts.
func refreshViber() error {
	tok, err := viberPVEToken()
	if err != nil {
		return err
	}
	return runEmbeddedPy(messageViberSyncPy, nil, []string{
		"PVE_TOKEN=" + tok,
		"VIBER_CACHE_DIR=" + viberCacheDir(),
	})
}
