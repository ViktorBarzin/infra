package main

import (
	"bufio"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func fleetCommands() []Command {
	return []Command{
		{Path: []string{"fleet"}, Tier: TierRead,
			Summary: "ha-fleet Home Assistant boxes: fleet add|list|remove (run `homelab fleet` for help)",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "add"}, Tier: TierWrite,
			Summary: "allow-list a box: fleet add <slug> <service-tag> --profile <p> (site list, apply, Headscale key, boot entry, Vaultwarden)",
			Run:     fleetAddCmd},
		{Path: []string{"fleet", "list"}, Tier: TierRead,
			Summary: "one row per site: service tag, profile, URL, boot state, Headscale node [--json]",
			Run:     fleetListCmd},
		{Path: []string{"fleet", "remove"}, Tier: TierWrite,
			Summary: "retire a site: boot entry, Headscale nodes, site list, apply (destroys tunnel, DNS, repo, secrets)",
			Run:     fleetRemoveCmd},
	}
}

func fleetHelp() string {
	return `homelab fleet — the ha-fleet Home Assistant boxes at client sites
(docs/architecture/ha-fleet.md)

  homelab fleet add <slug> <service-tag> --profile <profile>
                    [--location TEXT] [--timezone Europe/Sofia] [--expires-days 30]
      Allow-list one box by its Dell service tag. In order: checks the profile
      file in ha-fleet/fleet, adds the site to secret/ha-fleet/_sites
      (check-and-set), runs homelab tf apply ha-fleet, mints a single-use
      tag:fleet Headscale key that expires with the entry, puts the sealed
      bundle on the boot server, and stores the site's admin login in your
      Vaultwarden. Prints the URL, service tag, expiry and the Installer's
      instructions. Safe to rerun: on an existing slug with the same service
      tag it re-arms the box (new install token, new key); omitted flags keep
      the stored location and time zone. A service tag already on another
      slug, or a slug on another service tag, is refused.

  homelab fleet list [--json]
      One row per site: slug, service tag, profile, URL, boot server state
      (allowed, claimed, ready, failed, or no entry) and Headscale node
      status. Prints no secret and no location.

  homelab fleet remove <slug> [--yes]
      Deletes the boot server entry and the site's Headscale nodes
      (fleet-<slug>, tag:fleet), removes the site from _sites and applies
      ha-fleet, which destroys its tunnel, DNS name, site repo (with the box's
      configuration exports) and secrets. Asks you to type the slug, or pass
      --yes. The Vaultwarden item stays: homelab vault has no delete verb.
      Power the box off first: Cloudflare refuses to delete the tunnel of a
      box that is still online. Safe to rerun after a failure.

Slug: ^[a-z0-9][a-z0-9-]{1,30}$, a neutral code, never the client's name.
Service tag: 5 to 20 letters and digits, upper-cased for you.
Needs your own Vault token (vault login -method=oidc). add and remove run the
apply from the infra checkout you are in, or ~/code/infra.
`
}

// fleetRealEnv wires the verbs to Vault, the two APIs and this binary.
func fleetRealEnv(infraRoot string) fleetEnv {
	ensureVaultAddr() // the caller's own token, as `vault kv` uses
	return fleetEnv{
		kv:         vaultCLIKV{run: realRunner, runStdin: realRunnerStdin},
		client:     &http.Client{Timeout: 60 * time.Second},
		bootURL:    "https://fleet-boot.viktorbarzin.me",
		profileURL: "https://forgejo.viktorbarzin.me/ha-fleet/fleet/raw/branch/main/profiles/",
		homelab:    selfHomelab(infraRoot, os.Stderr),
		now:        time.Now,
		stdout:     os.Stdout,
		stderr:     os.Stderr,
	}
}

// selfHomelab runs a sub-verb of this same binary in dir. Running it as a
// child keeps each verb's own process setup (the presence claim of tf apply,
// the scoped token of the Vaultwarden verbs) out of this process.
func selfHomelab(dir string, stderr io.Writer) func(capture bool, args ...string) (string, error) {
	return func(capture bool, args ...string) (string, error) {
		exe, err := os.Executable()
		if err != nil {
			return "", err
		}
		cmd := exec.Command(exe, args...)
		cmd.Dir = dir
		cmd.Stderr = stderr
		if capture {
			out, err := cmd.Output()
			return strings.TrimRight(string(out), "\r\n"), err
		}
		cmd.Stdout = stderr
		return "", cmd.Run()
	}
}

// fleetInfraRoot is the checkout the apply runs in: the one the caller is in,
// else ~/code/infra. It must hold the stack in plaintext, or the apply
// would read git-crypt ciphertext.
func fleetInfraRoot() (string, error) {
	root := ""
	if cwd, err := os.Getwd(); err == nil {
		root, _ = findInfraRoot(cwd)
	}
	if root == "" {
		home, _ := os.UserHomeDir()
		root = filepath.Join(home, "code", "infra")
	}
	if !isDir(filepath.Join(root, "stacks", fleetStack)) {
		return "", fmt.Errorf("%s has no stacks/%s; run this from an infra checkout that has it", root, fleetStack)
	}
	if head, err := os.ReadFile(filepath.Join(root, "config.tfvars")); err == nil && strings.HasPrefix(string(head), gitCryptMagic) {
		return "", fmt.Errorf("%s holds git-crypt ciphertext; run this from an unlocked infra checkout", root)
	}
	return root, nil
}

func fleetAddCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	hardenProcess()
	o, err := parseFleetAddArgs(args)
	if err != nil {
		return err
	}
	root, err := fleetInfraRoot()
	if err != nil {
		return err
	}
	return fleetAdd(fleetRealEnv(root), o)
}

func fleetListCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	asJSON := false
	for _, a := range args {
		switch name, _, _ := flagToken(a); name {
		case "json":
			asJSON = true
		default:
			return fmt.Errorf("unexpected argument %q; fleet list takes only --json", a)
		}
	}
	hardenProcess()
	return fleetList(fleetRealEnv(""), asJSON)
}

func fleetRemoveCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	hardenProcess()
	slug, yes, err := parseFleetRemoveArgs(args)
	if err != nil {
		return err
	}
	if !yes {
		if fi, err := os.Stdin.Stat(); err != nil || fi.Mode()&os.ModeCharDevice == 0 {
			return fmt.Errorf("fleet remove destroys site %s's tunnel, DNS name, repo and secrets; pass --yes to confirm", slug)
		}
		fmt.Fprintf(os.Stderr, "This destroys site %s: boot entry, Headscale nodes, tunnel, DNS name, site repo and secrets.\nType the slug to confirm: ", slug)
		line, _ := bufio.NewReader(os.Stdin).ReadString('\n')
		if strings.TrimSpace(line) != slug {
			return fmt.Errorf("not confirmed; nothing removed")
		}
	}
	root, err := fleetInfraRoot()
	if err != nil {
		return err
	}
	return fleetRemove(fleetRealEnv(root), slug)
}
