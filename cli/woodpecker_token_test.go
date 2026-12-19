package main

import (
	"os"
	"path/filepath"
	"testing"
)

// A shell that never read the user's profile (Pi's bash tool, a non-login
// agent subprocess) has no VAULT_ADDR. wpToken must still ask the cluster
// Vault, not the vault CLI's 127.0.0.1:8200 default, or `homelab work land`
// and `homelab ci watch` report "no woodpecker token" with a valid login.
func TestWPTokenDefaultsVaultAddr(t *testing.T) {
	dir := t.TempDir()
	fake := "#!/bin/sh\nprintf '%s' \"$VAULT_ADDR\"\n"
	if err := os.WriteFile(filepath.Join(dir, "vault"), []byte(fake), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("WOODPECKER_TOKEN", "")
	t.Setenv("WP_TOKEN", "")
	t.Setenv("VAULT_ADDR", "")

	if got := wpToken(); got != vaultAddrDefault {
		t.Fatalf("vault child saw VAULT_ADDR %q, want %q", got, vaultAddrDefault)
	}
}

func TestWPTokenKeepsExplicitVaultAddr(t *testing.T) {
	dir := t.TempDir()
	fake := "#!/bin/sh\nprintf '%s' \"$VAULT_ADDR\"\n"
	if err := os.WriteFile(filepath.Join(dir, "vault"), []byte(fake), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("WOODPECKER_TOKEN", "")
	t.Setenv("WP_TOKEN", "")
	t.Setenv("VAULT_ADDR", "https://vault.example.test")

	if got := wpToken(); got != "https://vault.example.test" {
		t.Fatalf("vault child saw VAULT_ADDR %q, want the explicit one", got)
	}
}
