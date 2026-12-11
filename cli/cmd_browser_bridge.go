package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"

	bbcli "github.com/ViktorBarzin/browser-bridge/cli"
)

// `homelab browser bridge` drives the Chrome a human is sitting at, with that
// human's logins, over a server in the cluster and an extension in their
// browser. Its sibling `homelab browser run` drives a shared headless Chrome
// in the cluster with nobody watching, and is the right call whenever the
// human's session is not what you need.
//
// The verbs, flags, output and exit codes live in the browser-bridge module's
// cli package, which is also the standalone `browser-bridge` binary. This file
// registers them under `homelab browser bridge`, points them at our server,
// records usage, and adds invite and uninvite for guests on our server.

// bridgeServer is our deployment. The standalone CLI has no default server;
// here it is the fallback after --server, $BROWSER_BRIDGE_SERVER,
// $BROWSER_BRIDGE_URL and a saved `login`.
const bridgeServer = "https://browser-bridge.viktorbarzin.me"

// bridgeProgram is how help text and hints name this CLI.
const bridgeProgram = "homelab browser bridge"

// bridgeHomelabFooter follows the upstream help, which names no headless
// browser of ours.
const bridgeHomelabFooter = `
ON THIS BOX
  the headless Chrome with nobody watching is  homelab browser run <script.js>
  enrol a homelab Mac through Authentik        curl -fsSL ` + bridgeServer + `/install | sh
  invite a guest onto our server               homelab browser bridge invite <name>
  remove a guest and every browser they paired homelab browser bridge uninvite <name>
`

func browserBridgeCommands() []Command {
	cmds := []Command{
		{Path: []string{"browser", "bridge"}, Tier: TierRead,
			Summary: "drive YOUR OWN Chrome with your logins, any open tab (run `browser bridge --help`)",
			Run:     func(args []string) error { return bridgeExit(bridgeGroup(args, os.Stdout)) }},
	}
	for _, v := range bbcli.Commands() {
		tier := TierRead
		if v.Write {
			tier = TierWrite
		}
		name := v.Name
		cmds = append(cmds, Command{
			Path: []string{"browser", "bridge", name}, Tier: tier, Summary: v.Summary,
			Run: func(args []string) error {
				return bridgeExit(bbcli.Run(context.Background(), append([]string{name}, args...), bridgeOptions()))
			},
		})
	}
	return append(cmds,
		Command{Path: []string{"browser", "bridge", "invite"}, Tier: TierWrite,
			Summary: "give someone outside the homelab a guest token on our server: invite <name>",
			Run:     bridgeGuestVerb("invite", bridgeInvite)},
		Command{Path: []string{"browser", "bridge", "uninvite"}, Tier: TierWrite,
			Summary: "remove a guest, their token and every browser they paired: uninvite <name>",
			Run:     bridgeGuestVerb("uninvite", bridgeUninvite)},
	)
}

// bridgeOptions is how this CLI embeds the upstream one.
func bridgeOptions() bbcli.Options {
	return bbcli.Options{
		Server:      bridgeServer,
		UserAgent:   "homelab/" + version + " browser-bridge",
		AgentLabel:  bridgeAgentLabel(),
		User:        currentUser(),
		ProgramName: bridgeProgram,
		OnError: func(verb string, err error) {
			emitUsage(strings.TrimSpace("browser bridge "+verb), err)
		},
	}
}

// bridgeGroup answers the bare group: the upstream help, or its error for a
// mistyped verb, then what is specific to this box.
func bridgeGroup(args []string, out io.Writer) int {
	opts := bridgeOptions()
	opts.Stdout = out
	code := bbcli.Run(context.Background(), args, opts)
	if code == 0 {
		fmt.Fprint(out, bridgeHomelabFooter)
	}
	return code
}

// bridgeExit hands the upstream exit code to the process. main.go exits 1 for
// every error it prints, and agents branch on the code, so a failure exits
// here. The upstream OnError has already recorded the usage.
func bridgeExit(code int) error {
	if code != 0 {
		os.Exit(code)
	}
	return nil
}

// bridgeAgentLabel is what the popup feed and the tab overlay name, so a
// human watching can tell who is driving.
func bridgeAgentLabel() string {
	host, err := os.Hostname()
	if err != nil || host == "" {
		return currentUser()
	}
	return currentUser() + "@" + host
}

// --- guests ------------------------------------------------------------------

// bridgeGuestPrefix marks an owner with no Authentik account. The server
// refuses Authentik sign-ins under it, so a guest name never collides with a
// real user.
const bridgeGuestPrefix = "guest-"

// bridgeGuestVault holds each guest's token, because the server answers it
// once and a guest who loses it needs it again.
const bridgeGuestVault = "secret/browser-bridge/guests/"

var bridgeGuestRe = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,31}$`)

// bridgeGuestName checks a name before it becomes a Vault path and an owner.
func bridgeGuestName(name string) error {
	if strings.HasPrefix(name, bridgeGuestPrefix) {
		return fmt.Errorf("give the name without %q; it is added for you", bridgeGuestPrefix)
	}
	if !bridgeGuestRe.MatchString(name) {
		return fmt.Errorf("%q is not a guest name: 1 to 32 of a-z 0-9 . _ -, starting with a letter or digit", name)
	}
	return nil
}

// bridgeGuestDeps is what invite and uninvite reach outside the process.
type bridgeGuestDeps struct {
	server         string
	http           *http.Client
	provisionToken func() (string, error)
	storeToken     func(name, token string) error
}

func bridgeLiveGuestDeps() bridgeGuestDeps {
	return bridgeGuestDeps{
		server: bridgeServer,
		http:   &http.Client{Timeout: 20 * time.Second},
		provisionToken: func() (string, error) {
			return kvGetField(realRunner, "secret/browser-bridge", "provision_token")
		},
		storeToken: func(name, token string) error {
			_, err := realRunnerStdin("vault", vaultKVPutArgs(false, bridgeGuestVault+name, "token"), nil, token)
			return err
		},
	}
}

// bridgeGuestVerb parses `<verb> <name>` and runs fn against the live server.
func bridgeGuestVerb(verb string, fn func(bridgeGuestDeps, string, io.Writer) error) func([]string) error {
	return func(args []string) error {
		if len(args) == 1 && (args[0] == "-h" || args[0] == "--help") {
			fmt.Printf("usage: %s %s <name>\n%s", bridgeProgram, verb, bridgeHomelabFooter)
			return nil
		}
		if len(args) != 1 {
			fmt.Fprintf(os.Stderr, "homelab: usage: %s %s <name>\n", bridgeProgram, verb)
			emitUsage("browser bridge "+verb, fmt.Errorf("usage"))
			os.Exit(2)
		}
		if err := bridgeGuestName(args[0]); err != nil {
			fmt.Fprintln(os.Stderr, "homelab: "+err.Error())
			emitUsage("browser bridge "+verb, err)
			os.Exit(2)
		}
		return fn(bridgeLiveGuestDeps(), args[0], os.Stdout)
	}
}

// bridgeProvision sends one provisioner request and decodes a 2xx answer.
func bridgeProvision(d bridgeGuestDeps, method, path string, body, into any) error {
	tok, err := d.provisionToken()
	if err != nil {
		return fmt.Errorf("read the provision token from Vault secret/browser-bridge: %w", err)
	}
	var rd io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, d.server+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := d.http.Do(req)
	if err != nil {
		return fmt.Errorf("%s %s: %w", method, path, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("%s %s: %d %s", method, path, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	if err := json.Unmarshal(raw, into); err != nil {
		return fmt.Errorf("%s %s: unreadable answer: %w", method, path, err)
	}
	return nil
}

// bridgeInvite mints a token for guest-<name>, keeps a copy in Vault, and
// prints what to send the guest.
func bridgeInvite(d bridgeGuestDeps, name string, out io.Writer) error {
	owner := bridgeGuestPrefix + name
	var minted struct {
		Token string `json:"token"`
	}
	if err := bridgeProvision(d, http.MethodPost, "/v1/provision/tokens",
		map[string]string{"osUser": owner, "authentikUser": owner}, &minted); err != nil {
		return err
	}
	if minted.Token == "" {
		return fmt.Errorf("the server minted no token for %s", owner)
	}
	storeErr := d.storeToken(name, minted.Token)

	fmt.Fprintf(out, `Invited %s. Send them this privately; the token works like a password.

  1. Install the CLI where their agents run:
       curl -fsSL https://github.com/ViktorBarzin/browser-bridge/releases/latest/download/install-cli.sh | sh
  2. Log in:
       browser-bridge login --server %s --token %s
  3. Install the extension in their Chrome:
       https://chromewebstore.google.com/detail/ieemnanbkklejolafdipiagoldakinkb
  4. Run browser-bridge pair and paste the link it prints into the extension.

What they should know: our server sees what their agents read from their tabs,
such as page text, screenshots and network details, and keeps actions and
results in Redis for up to 24 hours.

Remove them and every browser they paired:
  homelab browser bridge uninvite %s
`, owner, d.server, minted.Token, name)

	if storeErr != nil {
		return fmt.Errorf("the token above is the only copy: storing it at %s%s failed: %w", bridgeGuestVault, name, storeErr)
	}
	fmt.Fprintf(out, "\nA copy of the token is in Vault at %s%s.\n", bridgeGuestVault, name)
	return nil
}

// bridgeUninvite removes guest-<name>: every browser, every pair code, the
// token. The Vault copy stays as a record and no longer opens anything.
func bridgeUninvite(d bridgeGuestDeps, name string, out io.Writer) error {
	var removed struct {
		BrowsersRevoked int `json:"browsersRevoked"`
	}
	if err := bridgeProvision(d, http.MethodDelete, "/v1/provision/guests/"+url.PathEscape(bridgeGuestPrefix+name),
		nil, &removed); err != nil {
		return err
	}
	noun := "browsers"
	if removed.BrowsersRevoked == 1 {
		noun = "browser"
	}
	fmt.Fprintf(out, "Removed %s%s: token revoked, %d %s unpaired.\n", bridgeGuestPrefix, name, removed.BrowsersRevoked, noun)
	return nil
}
