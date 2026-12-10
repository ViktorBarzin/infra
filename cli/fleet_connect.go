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
// a short session, finds the account and zone the session may use, mints a
// permanent account token for that zone, drops the session, and saves the
// token as a Connection: the next one (then every site moves and it is
// promoted), the first one, or a new token for the current one.
//
// The OAuth app is registered in the client's own account and stays private
// there, so nothing about it is one-way. Its id and secret live in
// secret/ha-fleet/_cloudflare_app.

const (
	fleetCFAppPath    = fleetVaultPrefix + "_cloudflare_app"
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
	fleetAppIDRe     = regexp.MustCompile(`^[A-Za-z0-9._:-]{8,200}$`)
	fleetAppSecretRe = regexp.MustCompile(`^[\x21-\x7e]{16,512}$`)
	fleetOAuthCodeRe = regexp.MustCompile(`^[A-Za-z0-9._~+/=-]{8,1000}$`)
	fleetVerifierRe  = regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`) // RFC 7636
	fleetRedirectRe  = regexp.MustCompile(`^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~/-]*$`)
)

// ---- connection app save | show ------------------------------------------------

func parseFleetAppSaveArgs(args []string) (string, error) {
	var id string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			return "", fmt.Errorf("unexpected argument %q; the client secret goes on stdin", a)
		}
		name, value, hasValue := flagToken(a)
		if !hasValue {
			if i+1 >= len(args) {
				return "", fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		if name != "client-id" {
			return "", fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		id = strings.TrimSpace(value)
	}
	if !fleetAppIDRe.MatchString(id) {
		return "", fmt.Errorf("--client-id is required: the OAuth client id Cloudflare showed when the app was registered")
	}
	return id, nil
}

func checkFleetAppSecret(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if !fleetAppSecretRe.MatchString(s) {
		return "", fmt.Errorf("stdin holds no OAuth client secret (one line, at least 16 printable characters)")
	}
	return s, nil
}

// fleetConnectionAppSave stores our OAuth app, as registered in the account
// to connect next.
func fleetConnectionAppSave(e fleetEnv, clientID, secret string) error {
	_, ver, err := e.kv.Get(fleetCFAppPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s: %w", fleetCFAppPath, err)
	}
	if err := e.kv.PutCAS(fleetCFAppPath, map[string]string{"client_id": clientID, "client_secret": secret}, ver); err != nil {
		return fmt.Errorf("writing %s: %w", fleetCFAppPath, err)
	}
	fmt.Fprintf(e.stdout, "Cloudflare app %s saved; sign in with it from the fleet manager's Connections page\n", clientID)
	return nil
}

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
		fmt.Fprintln(e.stdout, "no Cloudflare app saved (homelab fleet connection app save)")
		return nil
	}
	fmt.Fprintf(e.stdout, "Cloudflare app %s\n", *id)
	return nil
}

// ---- connection connect -------------------------------------------------------

type fleetConnectOpts struct {
	RedirectURI string
	HostPrefix  string
	Domain      string // "" lets the session's only zone decide
	Code        string // from stdin
	Verifier    string // from stdin
}

func parseFleetConnectArgs(args []string) (fleetConnectOpts, error) {
	var o fleetConnectOpts
	seen := map[string]bool{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			return o, fmt.Errorf("unexpected argument %q; the code goes on stdin", a)
		}
		name, value, hasValue := flagToken(a)
		if !hasValue {
			if i+1 >= len(args) {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		switch name {
		case "redirect-uri":
			o.RedirectURI = strings.TrimSpace(value)
		case "host-prefix":
			o.HostPrefix = strings.ToLower(strings.TrimSpace(value))
		case "domain":
			o.Domain = strings.ToLower(strings.TrimSpace(value))
		default:
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		seen[name] = true
	}
	if !seen["redirect-uri"] || !seen["host-prefix"] {
		return o, fmt.Errorf("--redirect-uri and --host-prefix are required (an empty host prefix is --host-prefix '')")
	}
	if !fleetRedirectRe.MatchString(o.RedirectURI) {
		return o, fmt.Errorf("--redirect-uri %q is not an https address", o.RedirectURI)
	}
	if !fleetPrefixRe.MatchString(o.HostPrefix) {
		return o, fmt.Errorf("--host-prefix %q must be letters, digits and dashes, with no dot", o.HostPrefix)
	}
	if o.Domain != "" && !fleetDomainRe.MatchString(o.Domain) {
		return o, fmt.Errorf("--domain %q is not a domain name", o.Domain)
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

func fleetConnect(e fleetEnv, o fleetConnectOpts) error {
	app, _, err := e.kv.Get(fleetCFAppPath)
	if errors.Is(err, errFleetNotFound) || (err == nil && (app["client_id"] == "" || app["client_secret"] == "")) {
		return fmt.Errorf("no Cloudflare app saved in %s; save its id and secret first", fleetCFAppPath)
	}
	if err != nil {
		return fmt.Errorf("reading %s: %w", fleetCFAppPath, err)
	}
	session, err := e.cfOAuthSwap(app["client_id"], app["client_secret"], o)
	if err != nil {
		return err
	}
	minted, zone, err := e.mintFromSession(session, o)
	if rerr := e.cfOAuthRevoke(app["client_id"], app["client_secret"], session); rerr != nil {
		e.logf("could not end the Cloudflare sign-in (it expires by itself): %v", rerr)
	}
	if err != nil {
		return err
	}
	domain := o.Domain
	if domain == "" {
		domain = zone.Name
	}
	return e.useMintedToken(fleetConnOpts{Domain: domain, HostPrefix: o.HostPrefix,
		AccountID: zone.AccountID, ZoneID: zone.ID, Token: minted})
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

type fleetCFZone struct {
	ID, Name, AccountID string
}

// mintFromSession picks the zone and mints the permanent token with the
// session. The token is checked before it is returned.
func (e fleetEnv) mintFromSession(session string, o fleetConnectOpts) (string, fleetCFZone, error) {
	zones, err := e.cfZones(session)
	if err != nil {
		return "", fleetCFZone{}, err
	}
	zone, err := pickFleetZone(zones, o.Domain)
	if err != nil {
		return "", fleetCFZone{}, err
	}
	// Refuse a zone the fleet cannot use before a token exists in it.
	check := fleetConnOpts{Domain: o.Domain, AccountID: zone.AccountID, ZoneID: zone.ID, Token: session}
	if check.Domain == "" {
		check.Domain = zone.Name
	}
	if err := e.checkFleetZone(check); err != nil {
		return "", fleetCFZone{}, err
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
		return "", fleetCFZone{}, fmt.Errorf("making the fleet's token in account %s: %w", zone.AccountID, err)
	}
	if !fleetCFTokenRe.MatchString(out.Result.Value) {
		return "", fleetCFZone{}, fmt.Errorf("Cloudflare made token %s but returned no usable value; delete it in the dashboard and sign in again", out.Result.ID)
	}
	fmt.Fprintf(e.stdout, "made token %s (%q) in account %s\n", out.Result.ID, name, zone.AccountID)
	// A new token can take a few seconds to work everywhere.
	for i := 1; ; i++ {
		_, err := fleetHTTP(e.client, http.MethodGet, e.cfURL+"/accounts/"+zone.AccountID+"/tokens/verify", out.Result.Value, nil, nil)
		if err == nil {
			break
		}
		if i == fleetMintAttempts {
			return "", fleetCFZone{}, fmt.Errorf("the new token %s does not work yet: %w", out.Result.ID, err)
		}
		e.sleep(fleetMintWait)
	}
	return out.Result.Value, zone, nil
}

// cfZones lists the zones a token may read.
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
		if fleetCFIDRe.MatchString(z.ID) && fleetCFIDRe.MatchString(z.Account.ID) {
			zones = append(zones, fleetCFZone{ID: z.ID, Name: strings.ToLower(z.Name), AccountID: z.Account.ID})
		}
	}
	return zones, nil
}

// pickFleetZone is the zone that carries domain, or the only zone.
func pickFleetZone(zones []fleetCFZone, domain string) (fleetCFZone, error) {
	if len(zones) == 0 {
		return fleetCFZone{}, fmt.Errorf("the Cloudflare sign-in sees no domain; add the domain to that account, or pick its account when Cloudflare asks")
	}
	names := make([]string, 0, len(zones))
	for _, z := range zones {
		names = append(names, z.Name)
		if domain != "" && (domain == z.Name || strings.HasSuffix(domain, "."+z.Name)) {
			return z, nil
		}
	}
	sort.Strings(names)
	if domain != "" {
		return fleetCFZone{}, fmt.Errorf("%s is not in the account; it has %s", domain, strings.Join(names, ", "))
	}
	if len(zones) > 1 {
		return fleetCFZone{}, fmt.Errorf("the account has %d domains (%s); connect again and name the domain", len(zones), strings.Join(names, ", "))
	}
	return zones[0], nil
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
