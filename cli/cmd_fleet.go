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
			Summary: "ha-fleet Home Assistant boxes: add, list, status, run, tunnel, connection, remove (run `homelab fleet` for help)",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "add"}, Tier: TierWrite,
			Summary: "allow-list a box: fleet add <slug> <service-tag> --profile <p> [--no-vaultwarden] (site list, apply, Headscale key, boot entry, Vaultwarden)",
			Run:     fleetAddCmd},
		{Path: []string{"fleet", "list"}, Tier: TierRead,
			Summary: "one row per site: service tag, profile, URL, boot state, Headscale node [--json]",
			Run:     fleetListCmd},
		{Path: []string{"fleet", "status"}, Tier: TierRead,
			Summary: "per site: VPN online and last seen, and fleet-ops status over SSH (last Run, Release, HA version) [--json]",
			Run:     fleetStatusCmd},
		{Path: []string{"fleet", "run"}, Tier: TierWrite,
			Summary: "start fleet-pull now on one box or every online box: fleet run <slug>|--all",
			Run:     fleetRunCmd},
		{Path: []string{"fleet", "tunnel"}, Tier: TierRead,
			Summary: "the Cloudflare tunnel of a site: fleet tunnel rotate|move",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "tunnel", "rotate"}, Tier: TierWrite,
			Summary: "new secret for a site's live tunnel, pushed to the box without downtime: fleet tunnel rotate <slug>",
			Run:     fleetTunnelRotateCmd},
		{Path: []string{"fleet", "tunnel", "move"}, Tier: TierWrite,
			Summary: "move sites to the next Cloudflare connection: fleet tunnel move <slug>|--all <domain>",
			Run:     fleetTunnelMoveCmd},
		{Path: []string{"fleet", "connection"}, Tier: TierRead,
			Summary: "the Cloudflare connections (slots a, b): fleet connection list|save|promote|app|connect|use",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "connection", "list"}, Tier: TierRead,
			Summary: "the Cloudflare connection slots, never the token [--json]",
			Run:     fleetConnectionListCmd},
		{Path: []string{"fleet", "connection", "save"}, Tier: TierWrite,
			Summary: "save the next Cloudflare connection, token on stdin: --domain D --host-prefix P --account-id A --zone-id Z",
			Run:     fleetConnectionSaveCmd},
		{Path: []string{"fleet", "connection", "promote"}, Tier: TierWrite,
			Summary: "make the next connection current once no site uses the current one",
			Run:     fleetConnectionPromoteCmd},
		{Path: []string{"fleet", "connection", "app"}, Tier: TierRead,
			Summary: "the OAuth app the fleet manager's Cloudflare sign-in uses: fleet connection app show",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "connection", "app", "show"}, Tier: TierRead,
			Summary: "the saved Cloudflare OAuth app's client id, never its secret [--json]",
			Run:     fleetConnectionAppShowCmd},
		{Path: []string{"fleet", "connection", "connect"}, Tier: TierWrite,
			Summary: "take a Cloudflare sign-in (code on stdin): keep its session 10 minutes in _cf_signin, print `domains: <d> ...` last",
			Run:     fleetConnectionConnectCmd},
		{Path: []string{"fleet", "connection", "use"}, Tier: TierWrite,
			Summary: "finish the waiting sign-in: fleet connection use <domain> [--host-prefix P] mints a permanent token, saves it as a connection, moves every site, promotes",
			Run:     fleetConnectionUseCmd},
		{Path: []string{"fleet", "remove"}, Tier: TierWrite,
			Summary: "retire a site (refused while it is online): boot entry, Headscale nodes, site list, apply (destroys tunnels, DNS, repo, secrets)",
			Run:     fleetRemoveCmd},
	}
}

func fleetHelp() string {
	return `homelab fleet — the ha-fleet Home Assistant boxes at client sites
(docs/architecture/ha-fleet.md)

  homelab fleet add <slug> <service-tag> --profile <profile>
                    [--location TEXT] [--timezone Europe/Sofia] [--expires-days 30]
                    [--no-vaultwarden]
      Allow-list one box by its Dell service tag. In order: checks the profile
      file in ha-fleet/fleet, adds the site to secret/ha-fleet/_sites
      (check-and-set) with its tunnel in the current connection, runs
      homelab tf apply ha-fleet, mints a single-use tag:fleet Headscale key
      that expires with the entry, puts the sealed bundle on the boot server,
      and stores the site's admin login in your Vaultwarden (not with
      --no-vaultwarden: the fleet manager shows it from
      secret/ha-fleet-login/<slug>). Prints the URL, service tag, expiry and
      the Installer's instructions. Safe to rerun: on an existing slug with
      the same service tag it re-arms the box (new install token, new key);
      omitted flags keep the stored location and time zone. A service tag
      already on another slug, or a slug on another service tag, is refused.

  homelab fleet list [--json]
      One row per site: slug, service tag, profile, URL, boot server state
      (allowed, claimed, ready, failed, or no entry) and Headscale node
      status. Prints no secret and no location.

  homelab fleet status [--json]
      One object per site: slug, serial, hostname, connection (its domain),
      online and last_seen from Headscale, and run: what fleet-ops status on
      the box prints (result, rc, finished_at, release, ha_version), asked
      over SSH, 8 boxes at a time, 20 s each. An offline or silent box has
      run null and an error.

  homelab fleet run <slug>|--all
      Starts fleet-pull on the box now (fleet-ops run over SSH). --all starts
      it on every online box and skips the offline ones.

  homelab fleet tunnel rotate <slug>
      Gives the site's live tunnel a new secret: bumps its generation in
      _sites, applies ha-fleet, hands the new token to the box (fleet-ops
      tunnel, which runs it beside the old one first), then drops the old
      connectors in Cloudflare. A box armed with an unclaimed bundle gets a
      new bundle instead.

  homelab fleet tunnel move <slug>|--all <domain>
      Moves sites to the next connection, named by its domain: adds a tunnel
      there and applies, switches the box and waits up to 3 minutes until
      Cloudflare lists it connected, then removes the old tunnel and applies.
      The client URL changes to the new domain. A box that fails keeps its
      old tunnel; rerun to finish.

  homelab fleet connection list [--json]
      The Cloudflare connection slots a and b: state (current, next, empty),
      domain, host prefix, account and zone id. Never the token.

  homelab fleet connection save --domain D --host-prefix P --account-id A --zone-id Z < token
      Saves the next connection; the API token (Tunnel edit, DNS edit and
      zone rulesets edit on that one zone) comes on stdin. Checks with
      Cloudflare that the zone is in the account and holds the domain, and
      that its rate-limit phase is free or ours. Refuses a slot a site still
      uses. The first save makes slot a current and slot b empty.

  homelab fleet connection promote
      Once no site uses the current connection, the next one becomes current
      and the old slot empty; applies ha-fleet.

  homelab fleet connection app show [--json]
      The private OAuth app in our Cloudflare account that the fleet
      manager's sign-in uses. stacks/cloudflared registers it and writes
      secret/ha-fleet/_cloudflare_app. Prints the client id only.

  homelab fleet connection connect --redirect-uri URL
      < {"code": ..., "code_verifier": ...}
      Run by the fleet manager after a Cloudflare sign-in. Swaps the code for
      a session, lists the domains the session sees, ends the session of a
      sign-in still waiting, and keeps the new one in
      secret/ha-fleet/_cf_signin for 10 minutes. Mints nothing. The last line
      is "domains: " and the domain names, sorted, lower case, one space
      apart.

  homelab fleet connection use <domain> [--host-prefix P]
      Finishes the waiting sign-in with one of its domains (the host prefix
      defaults to none). Checks the zone as save does, mints a permanent
      account token (Tunnel edit on the account; DNS edit, Zone WAF edit and
      Zone read on that zone), ends the session and deletes the sign-in.
      Then: the same zone and prefix as the current connection gets the new
      token; otherwise the token is saved as a connection, every site moves
      to it and it is promoted. A domain the sign-in does not see, or a
      zone the fleet cannot use, keeps the sign-in for another pick. A
      sign-in older than 10 minutes, or one Cloudflare refuses, is deleted.

  homelab fleet remove <slug> [--yes]
      Refused while the box is online on the VPN. Deletes the boot server
      entry and the site's Headscale nodes (fleet-<slug>, tag:fleet), removes
      the site from _sites and applies ha-fleet, which destroys its tunnels,
      DNS names, site repo (with the box's configuration exports) and
      secrets. Asks you to type the slug, or pass --yes. A Vaultwarden item
      stays: homelab vault has no delete verb. Safe to rerun after a failure.

Slug: ^[a-z0-9][a-z0-9-]{1,30}$, a neutral code, never the client's name.
Service tag: 5 to 20 letters and digits, upper-cased for you.
Needs your own Vault token (vault login -method=oidc). The verbs that apply
run it from the infra checkout you are in, or ~/code/infra. SSH goes to
fleet@<tailnet IP> with the key in FLEET_SSH_KEY and the ProxyCommand in
FLEET_SSH_PROXY when set; host keys are learnt into
~/.config/homelab/fleet_known_hosts.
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
		cfURL:      fleetCloudflareAPI,
		cfOAuthURL: fleetCFOAuthURL,
		homelab:    selfHomelab(infraRoot, os.Stderr),
		ssh:        realFleetSSH,
		public:     realFleetPublic,
		now:        time.Now,
		sleep:      time.Sleep,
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
	asJSON, err := fleetJSONFlag("list", args)
	if err != nil {
		return err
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

// fleetJSONFlag reads a verb's only flag, --json.
func fleetJSONFlag(verb string, args []string) (bool, error) {
	asJSON := false
	for _, a := range args {
		switch name, _, _ := flagToken(a); name {
		case "json":
			asJSON = true
		default:
			return false, fmt.Errorf("unexpected argument %q; fleet %s takes only --json", a, verb)
		}
	}
	return asJSON, nil
}

// fleetApplyEnv is the real env of a verb that applies, in a checked infra checkout.
func fleetApplyEnv() (fleetEnv, error) {
	root, err := fleetInfraRoot()
	if err != nil {
		return fleetEnv{}, err
	}
	return fleetRealEnv(root), nil
}

func fleetStatusCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	asJSON, err := fleetJSONFlag("status", args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetStatus(fleetRealEnv(""), asJSON)
}

func fleetRunCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	slug, all, _, err := parseFleetTargetArgs("run <slug>|--all", args, 0)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetRun(fleetRealEnv(""), slug, all)
}

func fleetTunnelRotateCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	if len(args) != 1 || strings.HasPrefix(args[0], "-") {
		return fmt.Errorf("usage: homelab fleet tunnel rotate <slug>")
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetTunnelRotate(e, args[0])
}

func fleetTunnelMoveCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	slug, all, domain, err := parseFleetMoveArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetTunnelMove(e, slug, all, domain)
}

func fleetConnectionListCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	asJSON, err := fleetJSONFlag("connection list", args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetConnectionList(fleetRealEnv(""), asJSON)
}

func fleetConnectionSaveCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetConnSaveArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	if fi, err := os.Stdin.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		fmt.Fprint(os.Stderr, "Cloudflare API token (one line): ")
	}
	raw, err := io.ReadAll(io.LimitReader(os.Stdin, 4096))
	if err != nil {
		return fmt.Errorf("reading the token from stdin: %w", err)
	}
	if o.Token, err = checkFleetToken(string(raw)); err != nil {
		return err
	}
	return fleetConnectionSave(fleetRealEnv(""), o)
}

func fleetConnectionAppShowCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	asJSON, err := fleetJSONFlag("connection app show", args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetConnectionAppShow(fleetRealEnv(""), asJSON)
}

func fleetConnectionConnectCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetConnectArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	raw, err := io.ReadAll(io.LimitReader(os.Stdin, 8192))
	if err != nil {
		return fmt.Errorf("reading the sign-in code from stdin: %w", err)
	}
	if err := readFleetConnectStdin(string(raw), &o); err != nil {
		return err
	}
	return fleetConnect(fleetRealEnv(""), o) // applies nothing
}

func fleetConnectionUseCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetUseArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetConnectionUse(e, o)
}

func fleetConnectionPromoteCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	if len(args) != 0 {
		return fmt.Errorf("usage: homelab fleet connection promote")
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetConnectionPromote(e)
}
