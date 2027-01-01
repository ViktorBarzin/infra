package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The services the fleet verbs talk to: the boot server, Headscale,
// Cloudflare and Vault. Each answer is decoded into only the fields a verb
// reads.

const fleetCloudflareAPI = "https://api.cloudflare.com/client/v4"

// A Cloudflare tunnel id goes into a URL path, so it must be a plain UUID.
var fleetTunnelIDRe = lazyRegexp(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// fleetHTTP sends one request with a bearer token and decodes a JSON answer
// into out. It returns the status; a status outside 2xx is an error unless
// the caller lists it in ok.
func fleetHTTP(c *http.Client, method, url, token string, body, out any, ok ...int) (int, error) {
	var rd io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, url, rd)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("User-Agent", homelabUserAgent())
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.Do(req)
	if err != nil {
		return 0, fmt.Errorf("%s %s: %w", method, url, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	for _, s := range ok {
		if resp.StatusCode == s {
			return resp.StatusCode, nil
		}
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		msg := strings.TrimSpace(string(raw))
		if len(msg) > 200 {
			msg = msg[:200] + "..."
		}
		return resp.StatusCode, fmt.Errorf("%s %s: HTTP %d %s", method, url, resp.StatusCode, msg)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			return resp.StatusCode, fmt.Errorf("%s %s: unreadable answer: %w", method, url, err)
		}
	}
	return resp.StatusCode, nil
}

func (e fleetEnv) checkProfile(profile string) error {
	url := e.profileURL + profile + ".yml"
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", homelabUserAgent())
	resp, err := e.client.Do(req)
	if err != nil {
		return fmt.Errorf("checking profile %q: %w", profile, err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("profile %q: %s answered HTTP %d (profiles live in ha-fleet/fleet under profiles/)", profile, url, resp.StatusCode)
	}
	return nil
}

// fleetCreds are the two API tokens, read from Vault before anything is written.
type fleetCreds struct {
	bootToken    string
	headscaleAPI string // base URL ending in /api/v1
	headscaleKey string
}

// readFleetCreds reads both paths at once: each read is a `vault` process
// of about a third of a second.
func readFleetCreds(kv fleetKV) (fleetCreds, error) {
	var boot, prov map[string]string
	var bootErr, provErr error
	var wg sync.WaitGroup
	wg.Go(func() { boot, _, bootErr = kv.Get(fleetVaultPrefix + "_boot") })
	prov, _, provErr = kv.Get(fleetVaultPrefix + "_provisioner")
	wg.Wait()
	if bootErr != nil {
		return fleetCreds{}, fmt.Errorf("reading %s_boot: %w", fleetVaultPrefix, bootErr)
	}
	if provErr != nil {
		return fleetCreds{}, fmt.Errorf("reading %s_provisioner: %w", fleetVaultPrefix, provErr)
	}
	c := fleetCreds{
		bootToken:    boot["FLEET_ADMIN_TOKEN"],
		headscaleAPI: strings.TrimRight(prov["headscale_url"], "/") + "/api/v1",
		headscaleKey: prov["headscale_api_key"],
	}
	if c.bootToken == "" || c.headscaleKey == "" || prov["headscale_url"] == "" {
		return fleetCreds{}, fmt.Errorf("%s_boot#FLEET_ADMIN_TOKEN, _provisioner#headscale_url or _provisioner#headscale_api_key is empty", fleetVaultPrefix)
	}
	return c, nil
}

// creds reads the fleet credentials, with the API base URL of e.headscaleAPI
// when it is set.
func (e fleetEnv) creds() (fleetCreds, error) {
	c, err := readFleetCreds(e.kv)
	if err == nil && e.headscaleAPI != "" {
		c.headscaleAPI = e.headscaleAPI
	}
	return c, err
}

// ---- the boot server ----------------------------------------------------------

// fleetEntry is one boot server entry as the admin list returns it. The
// location is in the answer too and is deliberately not decoded.
type fleetEntry struct {
	Serial    string `json:"serial"`
	Slug      string `json:"slug"`
	Profile   string `json:"profile"`
	State     string `json:"state"`
	ExpiresAt string `json:"expires_at"`
}

// The entry state of a box that is armed and has not claimed its bundle.
const fleetEntryArmed = "allowed"

func (e fleetEnv) bootEntries(c fleetCreds) ([]fleetEntry, error) {
	var out struct {
		Entries []fleetEntry `json:"entries"`
	}
	_, err := fleetHTTP(e.client, http.MethodGet, e.bootURL+"/api/admin/entries", c.bootToken, nil, &out)
	return out.Entries, err
}

// renameBootEntry sets the slug of the boot server entry of serial, and of
// its events, without touching its state, install token or bundle. The
// same slug again changes nothing.
func (e fleetEnv) renameBootEntry(c fleetCreds, serial, slug string) (fleetEntry, error) {
	var out struct {
		Entry fleetEntry `json:"entry"`
	}
	_, err := fleetHTTP(e.client, http.MethodPatch, e.bootURL+"/api/admin/entries/"+url.PathEscape(serial), c.bootToken,
		map[string]string{"slug": slug}, &out)
	return out.Entry, err
}

// fleetBootEvent is one event of a boot server entry, as the events list
// returns it, newest first.
type fleetBootEvent struct {
	Kind   string  `json:"kind"`
	Detail *string `json:"detail"`
}

// bootEvents lists the events of serial, newest first. The boot server keeps
// them after the entry is deleted, and answers an empty list for a serial
// it never saw.
func (e fleetEnv) bootEvents(c fleetCreds, serial string) ([]fleetBootEvent, error) {
	var out struct {
		Events []fleetBootEvent `json:"events"`
	}
	_, err := fleetHTTP(e.client, http.MethodGet, e.bootURL+"/api/admin/entries/"+url.PathEscape(serial)+"/events", c.bootToken, nil, &out)
	return out.Events, err
}

func entryFor(entries []fleetEntry, serial string) (fleetEntry, bool) {
	for _, en := range entries {
		if en.Serial == serial {
			return en, true
		}
	}
	return fleetEntry{}, false
}

// ---- Headscale ------------------------------------------------------------------

// headscaleID reads a node id written as a string or a number.
type headscaleID string

func (h *headscaleID) UnmarshalJSON(b []byte) error {
	*h = headscaleID(strings.Trim(string(b), `"`))
	return nil
}

type headscaleNode struct {
	ID          headscaleID `json:"id"`
	Name        string      `json:"name"`
	GivenName   string      `json:"givenName"`
	Online      bool        `json:"online"`
	Tags        []string    `json:"tags"`
	IPAddresses []string    `json:"ipAddresses"`
	LastSeen    string      `json:"lastSeen"`
	CreatedAt   string      `json:"createdAt"`
}

// ipv4 is the node's tailnet IPv4 address, or "".
func (n headscaleNode) ipv4() string {
	for _, ip := range n.IPAddresses {
		if strings.Count(ip, ".") == 3 && !strings.Contains(ip, ":") {
			return ip
		}
	}
	return ""
}

// lastSeen is the node's last contact; ok is false when Headscale has none.
func (n headscaleNode) lastSeen() (t time.Time, ok bool) {
	t, err := time.Parse(time.RFC3339Nano, n.LastSeen)
	if err != nil || t.Year() < 2000 {
		return time.Time{}, false
	}
	return t, true
}

func (n headscaleNode) createdAt() (t time.Time, ok bool) {
	t, err := time.Parse(time.RFC3339Nano, n.CreatedAt)
	if err != nil || t.Year() < 2000 {
		return time.Time{}, false
	}
	return t, true
}

// staleSiteNodes are the nodes of one site that a reinstall left behind:
// offline, and made before a node of the same site that is online. A box
// that is only switched off has no newer online node, so its node stays; a
// deleted node cannot come back, since its single-use key is spent.
func staleSiteNodes(nodes []headscaleNode, slug, renamingTo string) []headscaleNode {
	site := siteNodes(nodes, slug, renamingTo)
	var newestOnline time.Time
	for _, n := range site {
		if t, ok := n.createdAt(); ok && n.Online && t.After(newestOnline) {
			newestOnline = t
		}
	}
	var out []headscaleNode
	for _, n := range site {
		if t, ok := n.createdAt(); ok && !n.Online && t.Before(newestOnline) {
			out = append(out, n)
		}
	}
	return out
}

// pruneStaleNodes deletes every site's stale nodes and returns the nodes
// left. A failed delete is logged and the node stays: status goes on.
func (e fleetEnv) pruneStaleNodes(c fleetCreds, nodes []headscaleNode, sites map[string]fleetSite) []headscaleNode {
	gone := map[headscaleID]bool{}
	for _, slug := range sortedKeys(sites) {
		for _, n := range staleSiteNodes(nodes, slug, sites[slug].RenamingTo) {
			if _, err := fleetHTTP(e.client, http.MethodDelete, c.headscaleAPI+"/node/"+string(n.ID), c.headscaleKey, nil, nil, http.StatusNotFound); err != nil {
				e.logf("site %s: could not delete stale Headscale node %s (id %s): %v", slug, n.GivenName, n.ID, err)
				continue
			}
			gone[n.ID] = true
			e.logf("site %s: deleted Headscale node %s (id %s), left behind by a reinstall", slug, n.GivenName, n.ID)
		}
	}
	var left []headscaleNode
	for _, n := range nodes {
		if !gone[n.ID] {
			left = append(left, n)
		}
	}
	return left
}

func (e fleetEnv) headscaleNodes(c fleetCreds) ([]headscaleNode, error) {
	var out struct {
		Nodes []headscaleNode `json:"nodes"`
	}
	_, err := fleetHTTP(e.client, http.MethodGet, c.headscaleAPI+"/node", c.headscaleKey, nil, &out)
	return out.Nodes, err
}

// siteNodes are the nodes of one site: the box joins as fleet-<slug> with
// tag:fleet (fleet repo, roles/tailscale). A reinstall can get a suffixed
// given name, so the raw host name counts too. While the site is being
// renamed (renamingTo, from its renaming_to) the Box may already be
// fleet-<renamingTo>, so that name counts as well.
func siteNodes(nodes []headscaleNode, slug, renamingTo string) []headscaleNode {
	hosts := []string{"fleet-" + slug}
	if renamingTo != "" {
		hosts = append(hosts, "fleet-"+renamingTo)
	}
	var out []headscaleNode
	for _, n := range nodes {
		if (contains(hosts, n.Name) || contains(hosts, n.GivenName)) && contains(n.Tags, fleetTag) {
			out = append(out, n)
		}
	}
	return out
}

// siteNode is the node that stands for the site: an online one with an
// address before an offline one, then the one seen last.
func siteNode(nodes []headscaleNode, slug, renamingTo string) (headscaleNode, bool) {
	var best headscaleNode
	found := false
	rank := func(n headscaleNode) int {
		if n.Online && n.ipv4() != "" {
			return 1
		}
		return 0
	}
	for _, n := range siteNodes(nodes, slug, renamingTo) {
		if !found || rank(n) > rank(best) {
			best, found = n, true
			continue
		}
		bt, _ := best.lastSeen()
		nt, _ := n.lastSeen()
		if rank(n) == rank(best) && nt.After(bt) {
			best = n
		}
	}
	return best, found
}

// renameHeadscaleNode sets the given name of a node.
func (e fleetEnv) renameHeadscaleNode(c fleetCreds, id headscaleID, name string) (headscaleNode, error) {
	var out struct {
		Node headscaleNode `json:"node"`
	}
	u := c.headscaleAPI + "/node/" + url.PathEscape(string(id)) + "/rename/" + url.PathEscape(name)
	if _, err := fleetHTTP(e.client, http.MethodPost, u, c.headscaleKey, nil, &out); err != nil {
		return headscaleNode{}, fmt.Errorf("renaming Headscale node %s to %s: %w", id, name, err)
	}
	return out.Node, nil
}

// deleteHeadscaleNode deletes a node; one already gone is fine.
func (e fleetEnv) deleteHeadscaleNode(c fleetCreds, id headscaleID) error {
	if _, err := fleetHTTP(e.client, http.MethodDelete, c.headscaleAPI+"/node/"+url.PathEscape(string(id)), c.headscaleKey, nil, nil, http.StatusNotFound); err != nil {
		return fmt.Errorf("deleting Headscale node %s: %w", id, err)
	}
	return nil
}

func (e fleetEnv) mintAuthkey(c fleetCreds, expires time.Time) (string, error) {
	var out struct {
		PreAuthKey struct {
			Key string `json:"key"`
		} `json:"preAuthKey"`
	}
	body := map[string]any{
		"reusable":   false,
		"ephemeral":  false,
		"expiration": expires.UTC().Format(time.RFC3339),
		"aclTags":    []string{fleetTag},
	}
	if _, err := fleetHTTP(e.client, http.MethodPost, c.headscaleAPI+"/preauthkey", c.headscaleKey, body, &out); err != nil {
		return "", fmt.Errorf("minting the Headscale key: %w", err)
	}
	if out.PreAuthKey.Key == "" {
		return "", fmt.Errorf("Headscale answered without a key")
	}
	return out.PreAuthKey.Key, nil
}

// ---- Forgejo -----------------------------------------------------------------------

// fleetForgejoPath holds the token of ha-fleet-bot, the Owner of the ha-fleet
// org (stacks/forgejo-acl); stacks/ha-fleet uses it too.
const fleetForgejoPath = fleetVaultPrefix + "_forgejo"

// forgejoRepoExists reports whether the repo owner/name exists under that
// name. Forgejo answers a renamed repo's old name with a redirect, which
// counts as absent.
func (e fleetEnv) forgejoRepoExists(owner, name string) (bool, error) {
	d, _, err := e.kv.Get(fleetForgejoPath)
	if err != nil {
		return false, fmt.Errorf("reading %s: %w", fleetForgejoPath, err)
	}
	if d["forgejo_token"] == "" {
		return false, fmt.Errorf("%s#forgejo_token is empty", fleetForgejoPath)
	}
	c := *e.client
	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	u := e.forgejoURL + "/api/v1/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(name)
	var out struct {
		Name string `json:"name"`
	}
	status, err := fleetHTTP(&c, http.MethodGet, u, d["forgejo_token"], nil, &out,
		http.StatusNotFound, http.StatusMovedPermanently, http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect)
	if err != nil {
		return false, fmt.Errorf("checking the Forgejo repo %s/%s: %w", owner, name, err)
	}
	return status == http.StatusOK && out.Name == name, nil
}

// ---- Cloudflare -------------------------------------------------------------------

// cfRateLimitRuleset names the zone's http_ratelimit entrypoint ruleset;
// found is false when the zone has none.
func (e fleetEnv) cfRateLimitRuleset(token, zoneID string) (name string, found bool, err error) {
	var out struct {
		Result struct {
			Name string `json:"name"`
		} `json:"result"`
	}
	status, err := fleetHTTP(e.client, http.MethodGet, e.cfURL+"/zones/"+zoneID+"/rulesets/phases/http_ratelimit/entrypoint",
		token, nil, &out, http.StatusNotFound)
	if err != nil {
		return "", false, fmt.Errorf("reading the zone's rate-limit rules: %w", err)
	}
	if status == http.StatusNotFound {
		return "", false, nil
	}
	return out.Result.Name, true, nil
}

// cfConnector is one cloudflared process on a tunnel, with its open
// connections to the edge.
type cfConnector struct {
	ID    string `json:"id"`
	Conns []struct {
		ID string `json:"id"`
	} `json:"conns"`
}

func (e fleetEnv) cfConnectionsURL(accountID, tunnelID string) (string, error) {
	if !fleetTunnelIDRe().MatchString(tunnelID) {
		return "", fmt.Errorf("tunnel id %q is not a UUID", tunnelID)
	}
	if !fleetCFIDRe().MatchString(accountID) {
		return "", fmt.Errorf("account id %q is not 32 hex characters", accountID)
	}
	return e.cfURL + "/accounts/" + accountID + "/cfd_tunnel/" + tunnelID + "/connections", nil
}

func (e fleetEnv) cfConnectors(token, accountID, tunnelID string) ([]cfConnector, error) {
	u, err := e.cfConnectionsURL(accountID, tunnelID)
	if err != nil {
		return nil, err
	}
	var out struct {
		Result []cfConnector `json:"result"`
	}
	if _, err := fleetHTTP(e.client, http.MethodGet, u, token, nil, &out); err != nil {
		return nil, fmt.Errorf("listing the connections of tunnel %s: %w", tunnelID, err)
	}
	return out.Result, nil
}

// cfDeleteConnections drops the edge connections of one connector, or of
// every connector when clientID is "". A connector already gone is fine.
func (e fleetEnv) cfDeleteConnections(token, accountID, tunnelID, clientID string) error {
	u, err := e.cfConnectionsURL(accountID, tunnelID)
	if err != nil {
		return err
	}
	if clientID != "" {
		u += "?client_id=" + url.QueryEscape(clientID)
	}
	if _, err := fleetHTTP(e.client, http.MethodDelete, u, token, nil, nil, http.StatusNotFound); err != nil {
		return fmt.Errorf("deleting the stale connections of tunnel %s: %w", tunnelID, err)
	}
	return nil
}

// ---- the real Vault adapter -------------------------------------------------------------

// parseFleetKV reads a `vault kv get -format=json` envelope into string
// values (a non-string value keeps its JSON text) and the version. A deleted
// latest version reads as absent.
func parseFleetKV(out string) (map[string]string, int, error) {
	var env struct {
		Data struct {
			Data     map[string]json.RawMessage `json:"data"`
			Metadata struct {
				Version int `json:"version"`
			} `json:"metadata"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(out), &env); err != nil {
		return nil, 0, fmt.Errorf("parse vault kv json: %w", err)
	}
	ver := env.Data.Metadata.Version
	if env.Data.Data == nil {
		return nil, ver, errFleetNotFound
	}
	data := map[string]string{}
	for k, raw := range env.Data.Data {
		var s string
		if err := json.Unmarshal(raw, &s); err == nil {
			data[k] = s
		} else {
			data[k] = string(raw)
		}
	}
	return data, ver, nil
}

// vaultCLIKV is fleetKV over the `vault` CLI on the caller's own token.
// Values travel on stdin, never in argv.
type vaultCLIKV struct {
	run      cmdRunner
	runStdin cmdRunnerStdin
}

func (v vaultCLIKV) Get(path string) (map[string]string, int, error) {
	out, err := v.run("vault", []string{"kv", "get", "-format=json", path}, nil)
	if err != nil {
		if strings.Contains(err.Error(), "No value found") {
			return nil, 0, errFleetNotFound
		}
		return nil, 0, err
	}
	return parseFleetKV(out)
}

// PutCAS replaces the secret at path with data, as one JSON object on
// stdin (`vault kv put path -`).
func (v vaultCLIKV) PutCAS(path string, data map[string]string, cas int) error {
	raw, err := json.Marshal(data)
	if err != nil {
		return err
	}
	_, err = v.runStdin("vault", []string{"kv", "put", "-cas=" + strconv.Itoa(cas), path, "-"}, nil, string(raw))
	return err
}

// Destroy deletes every version of the secret at path and its metadata
// (`vault kv metadata delete`). An absent path is not an error.
func (v vaultCLIKV) Destroy(path string) error {
	_, err := v.run("vault", []string{"kv", "metadata", "delete", path}, nil)
	return err
}
