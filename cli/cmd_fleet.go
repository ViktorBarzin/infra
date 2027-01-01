package main

import (
	"bufio"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"time"
)

func fleetCommands() []Command {
	return []Command{
		{Path: []string{"fleet"}, Tier: TierRead,
			Summary: "ha-fleet Home Assistant boxes: add, list, status, run, reset, golden, tunnel, domain, exempt, mirror, rename, remove (run `homelab fleet` for help)",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "add"}, Tier: TierWrite,
			Summary: "allow-list a box: fleet add <slug> <service-tag> --profile <p> [--domain D [--host-prefix P]] [--no-vaultwarden] (site list, apply, Headscale key, boot entry, Vaultwarden)",
			Run:     fleetAddCmd},
		{Path: []string{"fleet", "list"}, Tier: TierRead,
			Summary: "one row per site: service tag, profile, URL, boot state, Headscale node [--json]",
			Run:     fleetListCmd},
		{Path: []string{"fleet", "status"}, Tier: TierRead,
			Summary: "per site: VPN online and last seen, fleet-ops status over SSH (last Run, Release, HA version, blocked devices) and the Box history [--json] [--history-cursor <slug>=<cursor>]...",
			Run:     fleetStatusCmd},
		{Path: []string{"fleet", "run"}, Tier: TierWrite,
			Summary: "start fleet-pull now on one box or every online box: fleet run <slug>|--all",
			Run:     fleetRunCmd},
		{Path: []string{"fleet", "reset"}, Tier: TierWrite,
			Summary: "start a Reset on one box: backup to the store, wipe Home Assistant, provision it again: fleet reset <slug>",
			Run:     fleetResetCmd},
		{Path: []string{"fleet", "golden"}, Tier: TierRead,
			Summary: "the golden backup new boxes start from: fleet golden save",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "golden", "save"}, Tier: TierWrite,
			Summary: "make a Home Assistant backup the golden backup: fleet golden save <file> (key and owner login on the terminal or as JSON on stdin)",
			Run:     fleetGoldenSaveCmd},
		{Path: []string{"fleet", "tunnel"}, Tier: TierRead,
			Summary: "the Cloudflare tunnel of a site: fleet tunnel rotate",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "tunnel", "rotate"}, Tier: TierWrite,
			Summary: "new secret for a site's live tunnel, pushed to the box without downtime: fleet tunnel rotate <slug>",
			Run:     fleetTunnelRotateCmd},
		{Path: []string{"fleet", "domain"}, Tier: TierRead,
			Summary: "the domains of the boxes: fleet domain list|default|set",
			Run:     func([]string) error { fmt.Print(fleetHelp()); return nil }},
		{Path: []string{"fleet", "domain", "list"}, Tier: TierRead,
			Summary: "the fleet default and every domain the fleet's Cloudflare token sees, with its zone status [--json]",
			Run:     fleetDomainListCmd},
		{Path: []string{"fleet", "domain", "default"}, Tier: TierWrite,
			Summary: "set the fleet default: fleet domain default <domain> [--host-prefix P]; moves every box that follows it",
			Run:     fleetDomainDefaultCmd},
		{Path: []string{"fleet", "domain", "set"}, Tier: TierWrite,
			Summary: "one box's own domain: fleet domain set <slug> <domain> [--host-prefix P] | <slug> --default; moves that box",
			Run:     fleetDomainSetCmd},
		{Path: []string{"fleet", "exempt"}, Tier: TierWrite,
			Summary: "a device the Box's guard never blocks: fleet exempt <slug> <IPv4 address | IPv6 /64> [--remove] (site list, apply)",
			Run:     fleetExemptCmd},
		{Path: []string{"fleet", "mirror"}, Tier: TierWrite,
			Summary: "the fleet repos' private GitHub copies: fleet mirror <slug>|--all makes or fixes them; --check [--json] only reads their state",
			Run:     fleetMirrorCmd},
		{Path: []string{"fleet", "rename"}, Tier: TierWrite,
			Summary: "give a Site a new slug end to end: fleet rename <old> <new> (Box names, tailnet node, state, site list, apply, boot entry, Recovery key); rerun to finish one that stopped",
			Run:     fleetRenameCmd},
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
                    [--domain D [--host-prefix P]] [--no-vaultwarden]
      Allow-list one box by its Dell service tag. In order: checks the profile
      file in ha-fleet/fleet, adds the site to secret/ha-fleet/_sites
      (check-and-set) with its first tunnel at the fleet default (or at
      --domain, the box's own domain, which must be active), runs
      homelab tf apply ha-fleet, mints a single-use tag:fleet Headscale key
      that expires with the entry, makes the box's Recovery key in
      secret/ha-fleet/_recovery/<slug> unless its service tag has one, puts
      the sealed bundle and the Recovery key on the boot server, and stores the site's admin login, with the box's console password
      as a field, in your Vaultwarden (not with
      --no-vaultwarden: the fleet manager shows them from
      secret/ha-fleet-login/<slug>). After the apply it makes the site
      repo's private GitHub copy, as fleet mirror <slug> does; when that
      fails it prints "warning: mirror missing (<reason>); run homelab
      fleet mirror <slug>" and the add goes on. Prints the URL, service tag,
      expiry and the Installer's instructions. Refused with no fleet default and no
      --domain. Safe to rerun: on an existing slug with the same service tag
      it re-arms the box (new install token, new Headscale key, same
      Recovery key); omitted flags keep the
      stored location and time zone, and the box keeps its domain. A service
      tag already on another slug, or a slug on another service tag, is
      refused.

  homelab fleet list [--json]
      One row per site: slug, service tag, profile, URL, boot server state
      (allowed, claimed, ready, failed, or no entry) and Headscale node
      status. Prints no secret and no location.

  homelab fleet status [--json] [--history-cursor <slug>=<cursor>]...
      One object per site: slug, serial, hostname, domain and host_prefix
      (of its live tunnel), follows_default, online and last_seen from
      Headscale, and run: what fleet-ops status on the box prints (result,
      rc, finished_at, release, ha_version, and secure_boot, encrypted and
      sealed: true, false or null), asked over SSH, 8 boxes at a
      time, 20 s each. An offline or silent box has run null and an error.
      blocked: the sources the Box's guard blocks now ({ip, mac, tier,
      port for strict only, until}); null when the Box was not asked.
      Then fleet-ops history, with the cursor on stdin, in the same 20 s:
      events are the Box history after the cursor given for that slug
      (the newest 500 without one), oldest first, each {at, kind,
      message, clock_set, fields}; history_cursor is the cursor to pass
      next time, and history_gap is true when the Box no longer had the
      cursor and older events were lost. A Box that gives no history (a Release before the
      verb, or no answer in time) keeps its row: no events, and the
      cursor given, or null.
      It also deletes the Headscale nodes a reinstall left behind: a site's
      offline nodes made before one of its online nodes. A box that is only
      switched off keeps its node.

  homelab fleet run <slug>|--all
      Starts fleet-pull on the box now (fleet-ops run over SSH). --all starts
      it on every online box and skips the offline ones.

  homelab fleet reset <slug>
      Starts a Reset on the box: it backs Home Assistant up to the backup
      store ("Pre-Reset <time>"), wipes it, and provisions it again from the
      current golden backup with the site's own logins. Reads
      secret/ha-fleet/<slug> (reset_token, store_username, store_password,
      backup_key) and secret/ha-fleet-backups#url, and sends them as one
      JSON line {"reset_token", "backup": {url, username, password, key}}
      on stdin to fleet-ops reset over SSH. Prints
      {"slug":"<slug>","started":true} once the box has started; the steps
      reach the Box history. Exits 1 and names the cause when the site is
      not listed, a Vault key is missing, the box is offline on the VPN, a
      reset is already running, or the box's Release has no reset verb.

  homelab fleet golden save <file>
      Makes a Home Assistant backup tar the golden backup that new and reset
      boxes start from. Asks on the terminal for the backup's key and the
      golden owner's username and password, the key and the password twice
      (a mismatch saves nothing), or reads them on stdin as
      {"key","owner_username","owner_password"}; never in argv. Refuses a
      file without backup.json. Make the golden on a Home Assistant with no
      backup location for the fleet store, or remove it first: a golden
      that holds a site's store login gives every box that site's backups.
      Save cannot check this and prints a warning. Uploads
      golden/<sha256>.tar, then golden/current.json ({sha256, key,
      owner_username, owner_password, made_at, saved_at, saved_by}), to the
      store with its admin login from secret/ha-fleet-backups, then writes
      secret/ha-fleet/_golden, in that order. Older tars stay in the store. Prints {"sha256","size_bytes",
      "saved_at"}. Boxes already provisioned do not change.

  homelab fleet tunnel rotate <slug>
      Gives the site's live tunnel a new secret: bumps its rotation in
      _sites, applies ha-fleet, hands the new token to the box (fleet-ops
      tunnel, which runs it beside the old one first), then drops the old
      connectors in Cloudflare. A box armed with an unclaimed bundle gets a
      new bundle instead.

  homelab fleet domain list [--json]
      The fleet default (domain, host prefix, account and zone id) and every
      domain the fleet's Cloudflare token sees, with Cloudflare's zone status
      (active, pending, ...), sorted. The token is a user token of Viktor's
      Cloudflare login (secret/ha-fleet/_cf_seed), so a client's domain shows
      here once the client invites that login to their account as an
      Administrator. --json prints {"default": {...} or null, "available":
      [{domain, status, account_id, zone_id}]}.

  homelab fleet domain default <domain> [--host-prefix P]
      Sets the fleet default (secret/ha-fleet/_domain, check-and-set): the
      domain and prefix of every box without its own. The prefix defaults to
      none. Refuses a domain the token does not see, one that is not active,
      and a zone whose rate-limit rules are not the fleet's. Then moves every
      box that follows the default to <prefix><slug>.<domain>. The same
      domain and prefix again writes nothing, and still moves a box an
      earlier run left behind.

  homelab fleet domain set <slug> <domain> [--host-prefix P]
  homelab fleet domain set <slug> --default
      Gives one box its own domain and prefix, checked as above, or makes it
      follow the fleet default again, and moves that box when its hostname
      changes. A box that is neither online nor armed is refused before any
      write.

      A move keeps the box reachable: it adds a tunnel at the new hostname
      and applies, waits until Cloudflare routes that name, switches the box
      (fleet-ops tunnel), waits up to 3 minutes until Cloudflare lists it
      connected and the name serves, then removes the old tunnel and
      applies. A box that fails keeps its old tunnel and hostname; rerun the
      same command to finish.

  homelab fleet exempt <slug> <IPv4 address | IPv6 /64> [--remove]
      Adds the source to the site's exempt list in _sites (check-and-set),
      or removes it, and applies ha-fleet, which writes the list to the
      site repo's site.yml as fleet_guard_exempt. The Box's guard never
      blocks an exempt source; the Box reads the list at its next Run. An
      IPv6 address inside the /64 names that /64. Refuses loopback,
      link-local, multicast and unspecified addresses. The same command
      again writes nothing and applies again.

  homelab fleet mirror <slug>|--all
      Makes or fixes the private GitHub copy of ha-fleet/site-<slug>, or with
      --all of ha-fleet/fleet, viktor/fleet-boot and every site repo. For
      each repo: reads its Forgejo push mirrors; makes the GitHub repo
      ViktorBarzin/<name> private, creates it when missing, or renames the
      copy a push mirror still names after a site rename; refuses an
      archived copy, which keeps a removed site's config; replaces a push
      mirror whose last push failed or that names another copy, then adds
      https://github.com/ViktorBarzin/<name>.git (every commit and every
      8h0m0s) and starts its first push. A push mirror in place with no
      error is left alone. Prints one line per step and "<repo>: mirror:
      ok", "mirror: ok, nothing changed" or "mirror: missing (<reason>)";
      --all goes on past a repo it cannot fix and exits 1 if any copy is
      missing. The GitHub token is the fleet's own,
      secret/ha-fleet/_github#token.

  homelab fleet mirror <slug>|--all --check [--json]
      Only reads Forgejo, with no GitHub token: per repo, the push mirror
      to its GitHub copy and, for site repos, the newest commit of the
      nightly last-export stamp. --json prints [{repo, slug, github,
      last_update, last_error, export_at}], null when unknown; a repo it
      cannot read has github null and the reason in last_error. Exits 0
      whenever it prints rows. The fleet manager's worker runs
      --all --check --json with each status poll.

  homelab fleet rename <old> <new>
      Gives a Site a new slug end to end, in 11 steps, each skipped when it
      is already done: (1) checks the Box answers fleet-ops status over the
      tailnet as fleet-<old> or fleet-<new>; (2) marks the site with
      renaming_to in _sites, which stops every other apply until step 6,
      and copies secret/ha-fleet/_recovery/<old> to .../<new>; (3) fleet-ops
      rename gives the Box the new slug, hostname and repo URL and keeps
      the old repo URL to fetch from; (4) renames the Headscale node to
      fleet-<new> and deletes offline fleet-<old> leftovers; (5) under the
      stack:ha-fleet presence claim, moves every state address keyed by
      <old> to <new> (site.yml's file is removed and recreated); (6)
      writes the site under <new> with renamed_from; (7) applies ha-fleet,
      which renames the repo, tunnel, DNS name and ingress in place and
      writes the secrets under <new>; (8) sets the boot server entry's
      slug, keeping its state; (9) waits up to 3 minutes for
      https://<prefix><new>.<domain> to answer 200 three times in a row,
      or 502 from the Box while its Home Assistant is down;
      (10) once the repo answers as site-<new>, fleet-ops rename again
      drops the old repo URL; (11) destroys the old Recovery key path once
      the new one reads back and drops renamed_from. The address is down
      for a minute or two; Home Assistant is not touched. Refused before
      any change: a new slug that breaks the slug rules or equals the old
      one, a new slug another Site has, a Site with an unfinished domain
      move, another unfinished rename, a Box that does not answer and a
      Box on a Release without fleet-ops rename. A
      failure prints "<old>: failed at step <n> (<name>): <reason>"; the
      same command again finishes the rename. On a rename that is already
      finished it prints "already renamed" and exits 0. Until step 11, a
      change that brings <old> back into the site list is refused.
      The fleet manager moves a Site's history for a rename it queued, and
      for one its 10-minute poll sees unfinished (renamed_from set); a
      rename run by hand that finishes between two polls looks like a
      removed Site there. Start renames from the Site page's Rename card.
      After step 11 the GitHub copy follows: ViktorBarzin/site-<old> is
      renamed to site-<new> and the push mirror replaced. A failure there
      prints "warning: mirror missing (<reason>); run homelab fleet mirror
      <new>", which finishes it; the rename still succeeds.

  homelab fleet remove <slug> [--yes]
      Refused while the box is online on the VPN. Deletes the boot server
      entry and the site's Headscale nodes (fleet-<slug>, tag:fleet), removes
      the site from _sites and applies ha-fleet, which destroys its tunnels,
      DNS names, site repo (with the box's configuration exports) and
      secrets, then archives the site repo's GitHub copy, which keeps the
      site's config history (a failure there is a warning), and destroys
      the Recovery keys. Asks you to type the slug, or pass --yes. A
      Vaultwarden item stays: homelab vault has no delete verb. Safe to
      rerun after a failure.

Slug: ^[a-z0-9][a-z0-9-]{1,30}$. A neutral code is advised: CI logs and
resource names show it. fleet rename changes it later.
Service tag: 5 to 20 letters and digits, upper-cased for you.
Needs your own Vault token (vault login -method=oidc). The verbs that apply
run it from the infra checkout you are in, or ~/code/infra. SSH goes to
fleet@<tailnet IP> with the key in FLEET_SSH_KEY and the ProxyCommand in
FLEET_SSH_PROXY when set; host keys are learnt into
~/.config/homelab/fleet_known_hosts.
`
}

// fleetRealEnv wires the verbs to Vault, the two APIs and this binary.
//
// In a pod (the fleet manager worker polls `fleet status` every 10 minutes)
// Forgejo and Headscale are reached through their in-cluster Services, not
// through Traefik's public hosts. The Vault headscale_url is still what
// Boxes are given; only this process's API calls move.
func fleetRealEnv(infraRoot string) fleetEnv {
	ensureVaultAddr() // the caller's own token, as `vault kv` uses
	forgejo, headscaleAPI := "https://forgejo.viktorbarzin.me", ""
	if os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
		forgejo = "http://forgejo.forgejo.svc.cluster.local"
		headscaleAPI = "http://headscale.headscale.svc.cluster.local:8080/api/v1"
	}
	return fleetEnv{
		kv:           vaultCLIKV{run: realRunner, runStdin: realRunnerStdin},
		client:       &http.Client{Timeout: 60 * time.Second},
		bootURL:      "https://fleet-boot.viktorbarzin.me",
		profileURL:   forgejo + "/ha-fleet/fleet/raw/branch/main/profiles/",
		cfURL:        fleetCloudflareAPI,
		forgejoURL:   forgejo,
		headscaleAPI: headscaleAPI,
		githubURL:    "https://api.github.com",
		homelab:      selfHomelab(infraRoot, os.Stderr),
		ssh:          realFleetSSH,
		public:       realFleetPublic,
		now:          time.Now,
		sleep:        time.Sleep,
		stdout:       os.Stdout,
		stderr:       os.Stderr,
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
	o, err := parseFleetStatusArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetStatus(fleetRealEnv(""), o)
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

func fleetExemptCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetExemptArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetExempt(e, o)
}

func fleetMirrorCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetMirrorArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetMirror(fleetRealEnv(""), o)
}

func fleetRenameCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	old, next, err := parseFleetRenameArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetRename(e, old, next)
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

func fleetDomainListCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	asJSON, err := fleetJSONFlag("domain list", args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetDomainList(fleetRealEnv(""), asJSON)
}

func fleetDomainDefaultCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	p, err := parseFleetDomainDefaultArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetDomainDefault(e, p)
}

func fleetDomainSetCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	o, err := parseFleetDomainSetArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	e, err := fleetApplyEnv()
	if err != nil {
		return err
	}
	return fleetDomainSet(e, o)
}

func fleetResetCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	slug, err := parseFleetResetArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	return fleetReset(fleetRealEnv(""), slug)
}

func fleetGoldenSaveCmd(args []string) error {
	if fleetWantsHelp(args) {
		fmt.Print(fleetHelp())
		return nil
	}
	file, err := parseFleetGoldenSaveArgs(args)
	if err != nil {
		return err
	}
	hardenProcess()
	// Check the file before asking for secrets.
	f, err := os.Open(file)
	if err != nil {
		return err
	}
	_, err = readFleetGoldenMeta(f)
	f.Close()
	if err != nil {
		return err
	}
	var sec fleetGoldenSecrets
	if fi, err := os.Stdin.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		sec, err = askFleetGoldenSecrets(func(prompt string, secret bool) (string, error) {
			if secret {
				return promptNoEcho(prompt)
			}
			return promptLine(prompt)
		})
		if err != nil {
			return err
		}
	} else if sec, err = parseFleetGoldenSecrets(os.Stdin); err != nil {
		return err
	}
	who, err := user.Current()
	if err != nil {
		return fmt.Errorf("reading your OS user name for saved_by: %w", err)
	}
	e := fleetRealEnv("")
	// A large tar takes longer than the default 60 s; Traefik ends an
	// upload after an hour.
	e.client = &http.Client{Timeout: time.Hour}
	return fleetGoldenSave(e, file, sec, who.Username)
}
