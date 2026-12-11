package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strings"
	"time"
)

// Connect: a Fleet admin signs in to a client's Cloudflare account once, in
// the fleet manager. Cloudflare sends the browser back with a one-time code;
// the worker runs `fleet connection connect` with it. That swaps the code for
// a short session and keeps it in secret/ha-fleet/_cf_signin, with the
// domains it sees, for 10 minutes. The admin picks a domain and the worker
// runs `fleet connection use <domain>`, which mints a permanent account
// token for that zone, drops the session, and saves the token as a
// Connection: the next one (then every site moves and it is promoted), the
// first one, or a new token for the current one.
//
// The OAuth app is registered in the client's own account and stays private
// there, so nothing about it is one-way. Its id and secret live in
// secret/ha-fleet/_cloudflare_app.

const (
	fleetCFAppPath    = fleetVaultPrefix + "_cloudflare_app"
	fleetCFSigninPath = fleetVaultPrefix + "_cf_signin"
	fleetSigninTTL    = 10 * time.Minute // how long a sign-in waits for a domain
	fleetCFOAuthURL   = "https://dash.cloudflare.com/oauth2"
	fleetMintAttempts = 10
	fleetMintWait     = 3 * time.Second
)

// The permission groups of a minted token, the same as the seed token in
// stacks/cloudflared/ha-fleet-token.tf. Cloudflare's ids are the same in
// every account.
const (
	fleetPermTunnelWrite  = "c07321b023e944ff818fec44d8203567" // Cloudflare Tunnel Write, account
	fleetPermDNSWrite     = "4755a26eedb94da69e1066d98aa820be" // DNS Write, zone
	fleetPermZoneWAFWrite = "fb6778dc191143babbfaa57993f1d275" // Zone WAF Write, zone
	fleetPermZoneRead     = "c8fed203ed3043cba015a93ad1616f1f" // Zone Read, zone
)

var (
	fleetOAuthCodeRe = regexp.MustCompile(`^[A-Za-z0-9._~+/=-]{8,1000}$`)
	fleetVerifierRe  = regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`) // RFC 7636
	fleetRedirectRe  = regexp.MustCompile(`^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~/-]*$`)
)

// ---- connection app show -----------------------------------------------------

// stacks/cloudflared/ha-fleet-oauth.tf registers the app and writes it here.

// fleetConnectionAppShow prints the saved app's client id, never its secret.
func fleetConnectionAppShow(e fleetEnv, asJSON bool) error {
	d, _, err := e.kv.Get(fleetCFAppPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s: %w", fleetCFAppPath, err)
	}
	var id *string
	if v := d["client_id"]; v != "" {
		id = &v
	}
	if asJSON {
		return json.NewEncoder(e.stdout).Encode(struct {
			ClientID *string `json:"client_id"`
		}{id})
	}
	if id == nil {
		fmt.Fprintln(e.stdout, "no Cloudflare app in Vault yet (apply stacks/cloudflared)")
		return nil
	}
	fmt.Fprintf(e.stdout, "Cloudflare app %s\n", *id)
	return nil
}

// ---- connection connect -------------------------------------------------------

type fleetConnectOpts struct {
	RedirectURI string
	Code        string // from stdin
	Verifier    string // from stdin
}

func parseFleetConnectArgs(args []string) (fleetConnectOpts, error) {
	var o fleetConnectOpts
	seen := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			return o, fmt.Errorf("unexpected argument %q; the code goes on stdin", a)
		}
		name, value, hasValue := flagToken(a)
		if name != "redirect-uri" {
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		if !hasValue {
			if i+1 >= len(args) {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		o.RedirectURI, seen = strings.TrimSpace(value), true
	}
	if !seen {
		return o, fmt.Errorf("--redirect-uri is required")
	}
	if !fleetRedirectRe.MatchString(o.RedirectURI) {
		return o, fmt.Errorf("--redirect-uri %q is not an https address", o.RedirectURI)
	}
	return o, nil
}

// readFleetConnectStdin takes {"code": ..., "code_verifier": ...}.
func readFleetConnectStdin(raw string, o *fleetConnectOpts) error {
	var in struct {
		Code     string `json:"code"`
		Verifier string `json:"code_verifier"`
	}
	if err := json.Unmarshal([]byte(raw), &in); err != nil {
		return fmt.Errorf("stdin is not the JSON {\"code\": ..., \"code_verifier\": ...}")
	}
	if !fleetOAuthCodeRe.MatchString(in.Code) || !fleetVerifierRe.MatchString(in.Verifier) {
		return fmt.Errorf("stdin needs a code and a code_verifier (RFC 7636, 43 to 128 characters)")
	}
	o.Code, o.Verifier = in.Code, in.Verifier
	return nil
}

// fleetCFApp reads our OAuth app's id and secret.
func (e fleetEnv) fleetCFApp() (id, secret string, err error) {
	app, _, err := e.kv.Get(fleetCFAppPath)
	if errors.Is(err, errFleetNotFound) || (err == nil && (app["client_id"] == "" || app["client_secret"] == "")) {
		return "", "", fmt.Errorf("no Cloudflare app in %s; apply stacks/cloudflared, which registers it", fleetCFAppPath)
	}
	if err != nil {
		return "", "", fmt.Errorf("reading %s: %w", fleetCFAppPath, err)
	}
	return app["client_id"], app["client_secret"], nil
}

// endSession revokes a sign-in's session, best effort: it expires by itself.
func (e fleetEnv) endSession(clientID, secret, session string) {
	if err := e.cfOAuthRevoke(clientID, secret, session); err != nil {
		e.logf("could not end the Cloudflare sign-in (it expires by itself): %v", err)
	}
}

// fleetConnect swaps the code for a session and keeps the session, with the
// domains it sees, in _cf_signin for `connection use`. The last stdout line
// lists the domains; the fleet manager parses it.
func fleetConnect(e fleetEnv, o fleetConnectOpts) error {
	clientID, secret, err := e.fleetCFApp()
	if err != nil {
		return err
	}
	session, err := e.cfOAuthSwap(clientID, secret, o)
	if err != nil {
		return err
	}
	zones, err := e.cfZones(session)
	if err == nil && len(zones) == 0 {
		err = fmt.Errorf("the Cloudflare sign-in sees no domain; add the domain to that account, or pick its account when Cloudflare asks")
	}
	if err != nil {
		e.endSession(clientID, secret, session)
		return err
	}
	prev, ver, err := e.kv.Get(fleetCFSigninPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		e.endSession(clientID, secret, session)
		return fmt.Errorf("reading %s: %w", fleetCFSigninPath, err)
	}
	if prev["session"] != "" {
		e.endSession(clientID, secret, prev["session"])
	}
	raw, err := json.Marshal(zones)
	if err != nil {
		return err
	}
	signin := map[string]string{"session": session, "zones": string(raw), "created_at": e.now().UTC().Format(time.RFC3339)}
	if err := e.kv.PutCAS(fleetCFSigninPath, signin, ver); err != nil {
		e.endSession(clientID, secret, session)
		return fmt.Errorf("writing %s: %w", fleetCFSigninPath, err)
	}
	names := make([]string, 0, len(zones))
	for _, z := range zones {
		names = append(names, z.Name)
	}
	sort.Strings(names)
	fmt.Fprintf(e.stdout, "signed in to Cloudflare; the sign-in waits %d minutes for a domain\n", int(fleetSigninTTL/time.Minute))
	fmt.Fprintln(e.stdout, "pick one with homelab fleet connection use <domain> [--host-prefix P]")
	fmt.Fprintln(e.stdout, "domains: "+strings.Join(names, " "))
	return nil
}

// ---- connection use -----------------------------------------------------------

type fleetUseOpts struct {
	Domain     string
	HostPrefix string
}

func parseFleetUseArgs(args []string) (fleetUseOpts, error) {
	var o fleetUseOpts
	seenDomain := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			if seenDomain {
				return o, fmt.Errorf("unexpected argument %q; usage: homelab fleet connection use <domain> [--host-prefix P]", a)
			}
			o.Domain, seenDomain = strings.ToLower(strings.TrimSpace(a)), true
			continue
		}
		name, value, hasValue := flagToken(a)
		if name != "host-prefix" {
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		if !hasValue {
			if i+1 >= len(args) {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		o.HostPrefix = strings.ToLower(strings.TrimSpace(value))
	}
	if !seenDomain {
		return o, fmt.Errorf("usage: homelab fleet connection use <domain> [--host-prefix P]")
	}
	if !fleetDomainRe.MatchString(o.Domain) {
		return o, fmt.Errorf("%q is not a domain name", o.Domain)
	}
	if !fleetPrefixRe.MatchString(o.HostPrefix) {
		return o, fmt.Errorf("--host-prefix %q must be letters, digits and dashes, with no dot", o.HostPrefix)
	}
	return o, nil
}

// fleetConnectionUse finishes the waiting sign-in with the domain the admin
// picked: mints the permanent token, ends the session, deletes the sign-in
// and saves the token. A wrong pick keeps the sign-in for another one.
func fleetConnectionUse(e fleetEnv, o fleetUseOpts) error {
	clientID, secret, err := e.fleetCFApp()
	if err != nil {
		return err
	}
	d, _, err := e.kv.Get(fleetCFSigninPath)
	if errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("no Cloudflare sign-in is waiting; sign in with Cloudflare again on the Connections page")
	}
	if err != nil {
		return fmt.Errorf("reading %s: %w", fleetCFSigninPath, err)
	}
	session := d["session"]
	var zones []fleetCFZone
	created, terr := time.Parse(time.RFC3339, d["created_at"])
	if session == "" || terr != nil || json.Unmarshal([]byte(d["zones"]), &zones) != nil {
		return e.dropSignin(clientID, secret, session, fmt.Errorf("%s is unreadable; sign in again", fleetCFSigninPath))
	}
	if e.now().Sub(created) > fleetSigninTTL {
		return e.dropSignin(clientID, secret, session,
			fmt.Errorf("the Cloudflare sign-in is older than %d minutes; sign in again", int(fleetSigninTTL/time.Minute)))
	}
	zone, ok := fleetCFZone{}, false
	names := make([]string, 0, len(zones))
	for _, z := range zones {
		names = append(names, z.Name)
		if z.Name == o.Domain {
			zone, ok = z, true
		}
	}
	if !ok {
		sort.Strings(names)
		return fmt.Errorf("%s is not a domain the Cloudflare sign-in sees; pick one of %s", o.Domain, strings.Join(names, ", "))
	}
	minted, err := e.mintFromSession(session, zone)
	if err != nil {
		if fleetSessionDead(err) {
			return e.dropSignin(clientID, secret, session, err)
		}
		return err
	}
	e.endSession(clientID, secret, session)
	if err := e.kv.Delete(fleetCFSigninPath); err != nil {
		e.logf("could not delete %s (its session is ended): %v", fleetCFSigninPath, err)
	}
	return e.useMintedToken(fleetConnOpts{Domain: zone.Name, HostPrefix: o.HostPrefix,
		AccountID: zone.AccountID, ZoneID: zone.ID, Token: minted})
}

// dropSignin ends the waiting sign-in's session, deletes it and returns why.
func (e fleetEnv) dropSignin(clientID, secret, session string, why error) error {
	if session != "" {
		e.endSession(clientID, secret, session)
	}
	if err := e.kv.Delete(fleetCFSigninPath); err != nil {
		return fmt.Errorf("%w (and deleting %s failed: %v)", why, fleetCFSigninPath, err)
	}
	return why
}

// fleetSessionDead is true when Cloudflare refused the session itself.
func fleetSessionDead(err error) bool {
	var he *fleetHTTPError
	return errors.As(err, &he) && (he.Status == http.StatusUnauthorized || he.Status == http.StatusForbidden)
}

// cfOAuthSwap trades the one-time code for a session token.
func (e fleetEnv) cfOAuthSwap(clientID, secret string, o fleetConnectOpts) (string, error) {
	form := url.Values{"grant_type": {"authorization_code"}, "code": {o.Code},
		"redirect_uri": {o.RedirectURI}, "code_verifier": {o.Verifier}, "client_id": {clientID}}
	var out struct {
		AccessToken string `json:"access_token"`
		Error       string `json:"error"`
		Description string `json:"error_description"`
	}
	status, err := e.oauthPost("/token", clientID, secret, form, &out)
	if err != nil {
		return "", fmt.Errorf("Cloudflare sign-in: %w", err)
	}
	if status != http.StatusOK || out.AccessToken == "" {
		return "", fmt.Errorf("Cloudflare refused the sign-in code (HTTP %d %s: %s); sign in again", status, out.Error, out.Description)
	}
	return out.AccessToken, nil
}

func (e fleetEnv) cfOAuthRevoke(clientID, secret, token string) error {
	status, err := e.oauthPost("/revoke", clientID, secret, url.Values{"token": {token}}, nil)
	if err == nil && status != http.StatusOK {
		err = fmt.Errorf("HTTP %d", status)
	}
	return err
}

// oauthPost sends one form to Cloudflare's OAuth server with the app's id and
// secret as Basic auth, and decodes a JSON answer into out whatever its status.
func (e fleetEnv) oauthPost(path, clientID, secret string, form url.Values, out any) (int, error) {
	req, err := http.NewRequest(http.MethodPost, e.cfOAuthURL+path, strings.NewReader(form.Encode()))
	if err != nil {
		return 0, err
	}
	req.SetBasicAuth(url.QueryEscape(clientID), url.QueryEscape(secret))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", homelabUserAgent())
	resp, err := e.client.Do(req)
	if err != nil {
		return 0, fmt.Errorf("POST %s%s: %w", e.cfOAuthURL, path, err)
	}
	defer resp.Body.Close()
	if out != nil {
		_ = json.NewDecoder(resp.Body).Decode(out)
	}
	return resp.StatusCode, nil
}

// fleetCFZone is one zone a sign-in sees, as _cf_signin stores it.
type fleetCFZone struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	AccountID string `json:"account_id"`
}

// mintFromSession checks zone as `connection save` does and mints the
// permanent token in it with the session. The token is checked before it is
// returned.
func (e fleetEnv) mintFromSession(session string, zone fleetCFZone) (string, error) {
	// Refuse a zone the fleet cannot use before a token exists in it.
	if err := e.checkFleetZone(fleetConnOpts{Domain: zone.Name, AccountID: zone.AccountID, ZoneID: zone.ID, Token: session}); err != nil {
		return "", err
	}
	name := fmt.Sprintf("ha-fleet %s (fleet manager Connect, %s)", zone.Name, e.now().UTC().Format("2006-01-02"))
	body := map[string]any{"name": name, "policies": []any{
		map[string]any{"effect": "allow", "permission_groups": []any{map[string]any{"id": fleetPermTunnelWrite}},
			"resources": map[string]any{"com.cloudflare.api.account." + zone.AccountID: "*"}},
		map[string]any{"effect": "allow", "permission_groups": []any{
			map[string]any{"id": fleetPermDNSWrite}, map[string]any{"id": fleetPermZoneWAFWrite}, map[string]any{"id": fleetPermZoneRead}},
			"resources": map[string]any{"com.cloudflare.api.account.zone." + zone.ID: "*"}},
	}}
	var out struct {
		Result struct {
			ID    string `json:"id"`
			Value string `json:"value"`
		} `json:"result"`
	}
	if _, err := fleetHTTP(e.client, http.MethodPost, e.cfURL+"/accounts/"+zone.AccountID+"/tokens", session, body, &out); err != nil {
		return "", fmt.Errorf("making the fleet's token in account %s: %w", zone.AccountID, err)
	}
	if !fleetCFTokenRe.MatchString(out.Result.Value) {
		return "", fmt.Errorf("Cloudflare made token %s but returned no usable value; delete it in the dashboard and sign in again", out.Result.ID)
	}
	fmt.Fprintf(e.stdout, "made token %s (%q) in account %s\n", out.Result.ID, name, zone.AccountID)
	// A new token can take a few seconds to work everywhere.
	for i := 1; ; i++ {
		_, err := fleetHTTP(e.client, http.MethodGet, e.cfURL+"/accounts/"+zone.AccountID+"/tokens/verify", out.Result.Value, nil, nil)
		if err == nil {
			break
		}
		if i == fleetMintAttempts {
			// %v, not %w: a 401 here is the new token's, not the session's.
			return "", fmt.Errorf("the new token %s does not work yet: %v", out.Result.ID, err)
		}
		e.sleep(fleetMintWait)
	}
	return out.Result.Value, nil
}

// cfZones lists the zones a token may read. A zone whose id or name the
// fleet cannot use is left out.
func (e fleetEnv) cfZones(token string) ([]fleetCFZone, error) {
	var out struct {
		Result []struct {
			ID      string `json:"id"`
			Name    string `json:"name"`
			Account struct {
				ID string `json:"id"`
			} `json:"account"`
		} `json:"result"`
	}
	if _, err := fleetHTTP(e.client, http.MethodGet, e.cfURL+"/zones?per_page=50", token, nil, &out); err != nil {
		return nil, fmt.Errorf("listing the account's domains: %w", err)
	}
	zones := make([]fleetCFZone, 0, len(out.Result))
	for _, z := range out.Result {
		name := strings.ToLower(z.Name)
		if fleetCFIDRe.MatchString(z.ID) && fleetCFIDRe.MatchString(z.Account.ID) && fleetDomainRe.MatchString(name) {
			zones = append(zones, fleetCFZone{ID: z.ID, Name: name, AccountID: z.Account.ID})
		}
	}
	return zones, nil
}

// useMintedToken saves the token: a new token for the current connection
// when it is the same zone and host prefix, else a new connection, to which
// every site moves before it is promoted.
func (e fleetEnv) useMintedToken(o fleetConnOpts) error {
	ss, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	if cur, ok := ss.current(); ok && cur.ZoneID == o.ZoneID && cur.Domain == o.Domain && cur.HostPrefix == o.HostPrefix {
		return e.replaceFleetToken(ss, cur, o)
	}
	if err := fleetConnectionSave(e, o); err != nil {
		return err
	}
	ss, err = readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	next, ok := ss.byState(fleetSlotNext)
	if !ok {
		return nil // the first connection is current already
	}
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	if cur, ok := ss.current(); ok && len(sitesUsing(sites, cur.Slot)) > 0 {
		if err := fleetTunnelMove(e, "", true, next.Domain); err != nil {
			return fmt.Errorf("moving the sites to %s: %w; %s is saved as the next connection, so run the move again, then promote", next.Domain, err, next.Domain)
		}
	}
	return fleetConnectionPromote(e)
}

// replaceFleetToken puts a new token on the current connection and on an
// empty slot that copies it.
func (e fleetEnv) replaceFleetToken(ss fleetSlots, cur fleetSlot, o fleetConnOpts) error {
	if err := e.checkFleetZone(o); err != nil {
		return err
	}
	cur.APIToken = o.Token
	if err := writeFleetSlot(e.kv, cur); err != nil {
		return err
	}
	if other := ss[ss.other(cur.Slot)]; other.State == fleetSlotEmpty && other.ZoneID == cur.ZoneID {
		other.APIToken = o.Token
		if err := writeFleetSlot(e.kv, other); err != nil {
			return err
		}
	}
	if err := e.applyFleet("the new token is saved; run homelab tf apply ha-fleet again"); err != nil {
		return err
	}
	fmt.Fprintf(e.stdout, "connection %s (slot %s) has a new token\n", cur.Domain, cur.Slot)
	return nil
}
