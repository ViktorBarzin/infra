package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Adapters from the maintenance verbs to outside systems: kubectl, the Vault
// and Workers KV marker, Home Assistant, public DNS and public HTTP, and the
// Garage CLI. Writes exist for start and end (the ADR-0053 exception to the
// Terraform-only rule); check uses only the reads.

// ---- kubectl ------------------------------------------------------------------------

func mtNSArgs(ns string) []string {
	if ns == "" {
		return nil
	}
	return []string{"-n", ns}
}

func mtKubectlGetArgv(ns, resource, name string) []string {
	return append(mtNSArgs(ns), "get", resource, name, "-o", "json")
}

func mtKubectlExecArgv(ns, pod, container string, cmd []string) []string {
	argv := append(mtNSArgs(ns), "exec", "-i", pod)
	if container != "" {
		argv = append(argv, "-c", container)
	}
	return append(append(argv, "--"), cmd...)
}

func mtKubectlApplyArgv() []string {
	return []string{"apply", "--server-side", "--field-manager=" + mtManagedBy, "-f", "-"}
}

func mtKubectlDeleteArgv(ns, resource, name string) []string {
	return append(mtNSArgs(ns), "delete", resource, name, "--ignore-not-found")
}

func mtKubectlScaleArgv(ns, resource, name string, replicas int32) []string {
	return append(mtNSArgs(ns), "scale", resource+"/"+name, "--replicas="+strconv.Itoa(int(replicas)))
}

func mtKubectlPatchArgv(ns, resource, name string, patch []byte) []string {
	return append(mtNSArgs(ns), "patch", resource, name, "--type=merge", "-p", string(patch))
}

// mtKubectlError turns a failed kubectl run into an error; NotFound becomes
// errMtNotFound.
func mtKubectlError(argv []string, err error, stderr string) error {
	msg := strings.TrimSpace(stderr)
	if strings.Contains(msg, "(NotFound)") {
		return fmt.Errorf("%s: %w", msg, errMtNotFound)
	}
	if msg == "" {
		msg = err.Error()
	}
	verb := strings.Join(argv, " ")
	if len(verb) > 120 {
		verb = verb[:120] + "..."
	}
	return fmt.Errorf("kubectl %s: %s", verb, msg)
}

// mtKubectl is mtKube over the kubectl binary and the ambient kubeconfig.
// api lists through the same run.
type mtKubectl struct {
	run func(ctx context.Context, argv []string, stdin io.Reader, stdout io.Writer) error
	api *kubeAPI
}

func newMtKubectl() mtKube { return mtKubectl{run: mtRunKubectl, api: kubeLive} }

func mtRunKubectl(ctx context.Context, argv []string, stdin io.Reader, stdout io.Writer) error {
	cmd := exec.CommandContext(ctx, "kubectl", argv...)
	cmd.Stdin = stdin
	cmd.Stdout = stdout
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return mtKubectlError(argv, err, stderr.String())
	}
	return nil
}

func (k mtKubectl) capture(ctx context.Context, argv []string, stdin io.Reader) ([]byte, error) {
	var out bytes.Buffer
	err := k.run(ctx, argv, stdin, &out)
	return out.Bytes(), err
}

func (k mtKubectl) Get(ctx context.Context, ns, resource, name string) ([]byte, error) {
	return k.capture(ctx, mtKubectlGetArgv(ns, resource, name), nil)
}

// List lists in one namespace, or everywhere when ns is "", through the
// raw API path (kube_list.go).
func (k mtKubectl) List(ctx context.Context, ns, resource, selector string) ([]byte, error) {
	return k.api.list(ctx, ns, resource, selector, "")
}

func (k mtKubectl) Exec(ctx context.Context, ns, pod, container string, argv []string, stdin io.Reader, stdout io.Writer) error {
	return k.run(ctx, mtKubectlExecArgv(ns, pod, container, argv), stdin, stdout)
}

func (k mtKubectl) Apply(ctx context.Context, manifest []byte) error {
	_, err := k.capture(ctx, mtKubectlApplyArgv(), bytes.NewReader(manifest))
	return err
}

func (k mtKubectl) Delete(ctx context.Context, ns, resource, name string) error {
	_, err := k.capture(ctx, mtKubectlDeleteArgv(ns, resource, name), nil)
	return err
}

func (k mtKubectl) Scale(ctx context.Context, ns, resource, name string, replicas int32) error {
	_, err := k.capture(ctx, mtKubectlScaleArgv(ns, resource, name, replicas), nil)
	return err
}

func (k mtKubectl) Patch(ctx context.Context, ns, resource, name string, mergePatch []byte) error {
	_, err := k.capture(ctx, mtKubectlPatchArgv(ns, resource, name, mergePatch), nil)
	return err
}

// ---- the window marker: Vault and Workers KV ------------------------------------------

const (
	mtCloudflareAPI      = "https://api.cloudflare.com/client/v4"
	mtCloudflareKeyPath  = "secret/platform"
	mtCloudflareKeyField = "cloudflare_api_key"
)

// mtMarkerStore keeps the marker in Vault (active, started_at, state) and in
// Workers KV (key present while a window is open). Cloudflare gets one
// attempt per call; a 401, 403 or 429 stops the run.
type mtMarkerStore struct {
	cfg           mtMarkerConfig
	kv            fleetKV
	run           cmdRunner
	http          *http.Client
	cfAPI         string
	emailFallback func() string

	mu     sync.Mutex
	apiKey string
	nsID   string
}

func newMtMarker(cfg mtMarkerConfig) mtMarker {
	ensureVaultAddr()
	return &mtMarkerStore{
		cfg:           cfg,
		kv:            vaultCLIKV{run: realRunner, runStdin: realRunnerStdin},
		run:           realRunner,
		http:          &http.Client{Timeout: 20 * time.Second},
		cfAPI:         mtCloudflareAPI,
		emailFallback: mtCloudflareEmailFromCheckouts,
	}
}

// mtCloudflareEmailFromCheckouts reads cloudflare_email from the
// config.tfvars of the infra checkout, for a list parsed from a window
// record rather than from the file.
func mtCloudflareEmailFromCheckouts() string {
	cwd, _ := os.Getwd()
	home, _ := os.UserHomeDir()
	for _, root := range mtInfraRoots(cwd, home) {
		if e := mtTfvarsString(root+"/config.tfvars", "cloudflare_email"); e != "" {
			return e
		}
	}
	return ""
}

func (m *mtMarkerStore) Read(ctx context.Context) (mtMarkerState, error) {
	var st mtMarkerState
	data, _, err := m.kv.Get(m.cfg.VaultPath)
	switch {
	case errors.Is(err, errFleetNotFound):
	case err != nil:
		return st, fmt.Errorf("marker unreadable: vault %s: %w", m.cfg.VaultPath, err)
	default:
		st.VaultActive = data["active"] == "true"
		if st.VaultActive && data["state"] != "" {
			var w mtWindow
			if err := json.Unmarshal([]byte(data["state"]), &w); err != nil {
				return st, fmt.Errorf("marker unreadable: vault %s state: %w", m.cfg.VaultPath, err)
			}
			st.Window = &w
		}
	}
	active, err := m.kvActive(ctx)
	if err != nil {
		return st, err
	}
	st.KVActive = active
	return st, nil
}

func (m *mtMarkerStore) Set(ctx context.Context, w mtWindow) error {
	if err := m.Save(ctx, w); err != nil {
		return err
	}
	path, err := m.kvValuePath(ctx)
	if err != nil {
		return err
	}
	status, body, err := m.cf(ctx, http.MethodPut, path, strings.NewReader("true"))
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return fmt.Errorf("marker: Workers KV PUT answered %d: %s", status, body)
	}
	return nil
}

// Save writes the window record to Vault with active=true.
func (m *mtMarkerStore) Save(_ context.Context, w mtWindow) error {
	state, err := json.Marshal(w)
	if err != nil {
		return err
	}
	return m.putVault(map[string]string{
		"active":     "true",
		"started_at": w.StartedAt.UTC().Format(time.RFC3339),
		"state":      string(state),
	})
}

// Clear deletes the KV key first and then writes active=false; the record
// stays. Vault is the record of the window, so it says active until both
// markers are clear. A failed DELETE leaves Vault active, and a rerun of end
// loads the window and resumes at the marker step.
func (m *mtMarkerStore) Clear(ctx context.Context) error {
	path, err := m.kvValuePath(ctx)
	if err != nil {
		return err
	}
	status, body, err := m.cf(ctx, http.MethodDelete, path, nil)
	if err != nil {
		return err
	}
	if status != http.StatusOK && status != http.StatusNotFound {
		return fmt.Errorf("marker: Workers KV DELETE answered %d: %s", status, body)
	}
	return m.ClearVault(ctx)
}

// ClearVault writes active=false and keeps the record and the keys it does
// not own. It sends nothing to Cloudflare.
func (m *mtMarkerStore) ClearVault(context.Context) error {
	data, _, err := m.kv.Get(m.cfg.VaultPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("marker: vault %s: %w", m.cfg.VaultPath, err)
	}
	next := map[string]string{}
	for k, v := range data {
		next[k] = v
	}
	next["active"] = "false"
	return m.putVault(next)
}

func (m *mtMarkerStore) putVault(data map[string]string) error {
	_, ver, err := m.kv.Get(m.cfg.VaultPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("marker: vault %s: %w", m.cfg.VaultPath, err)
	}
	if err := m.kv.PutCAS(m.cfg.VaultPath, data, ver); err != nil {
		return fmt.Errorf("marker: vault put %s: %w", m.cfg.VaultPath, err)
	}
	return nil
}

func (m *mtMarkerStore) kvActive(ctx context.Context) (bool, error) {
	path, err := m.kvValuePath(ctx)
	if err != nil {
		return false, err
	}
	status, body, err := m.cf(ctx, http.MethodGet, path, nil)
	if err != nil {
		return false, err
	}
	switch status {
	case http.StatusOK:
		return true, nil
	case http.StatusNotFound:
		return false, nil
	}
	return false, fmt.Errorf("marker unreadable: Workers KV GET answered %d: %s", status, body)
}

func (m *mtMarkerStore) kvValuePath(ctx context.Context) (string, error) {
	id, err := m.namespaceID(ctx)
	if err != nil {
		return "", err
	}
	return "/accounts/" + url.PathEscape(m.cfg.CloudflareAccountID) + "/storage/kv/namespaces/" + url.PathEscape(id) + "/values/" + url.PathEscape(m.cfg.KVKey), nil
}

// namespaceID finds the KV namespace by its title, once per run.
func (m *mtMarkerStore) namespaceID(ctx context.Context) (string, error) {
	m.mu.Lock()
	id := m.nsID
	m.mu.Unlock()
	if id != "" {
		return id, nil
	}
	status, body, err := m.cf(ctx, http.MethodGet, "/accounts/"+url.PathEscape(m.cfg.CloudflareAccountID)+"/storage/kv/namespaces?per_page=100", nil)
	if err != nil {
		return "", err
	}
	if status != http.StatusOK {
		return "", fmt.Errorf("marker unreadable: listing Workers KV namespaces answered %d: %s", status, body)
	}
	var resp struct {
		Success bool `json:"success"`
		Result  []struct {
			ID    string `json:"id"`
			Title string `json:"title"`
		} `json:"result"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return "", fmt.Errorf("marker unreadable: decode KV namespaces: %w", err)
	}
	for _, n := range resp.Result {
		if n.Title == m.cfg.KVNamespaceTitle {
			m.mu.Lock()
			m.nsID = n.ID
			m.mu.Unlock()
			return n.ID, nil
		}
	}
	return "", fmt.Errorf("marker store missing: no Workers KV namespace titled %q in account %s (the cloudflared stack creates it)", m.cfg.KVNamespaceTitle, m.cfg.CloudflareAccountID)
}

func (m *mtMarkerStore) email() string {
	if m.cfg.CloudflareEmail != "" {
		return m.cfg.CloudflareEmail
	}
	if m.emailFallback != nil {
		return m.emailFallback()
	}
	return ""
}

func (m *mtMarkerStore) key() (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.apiKey != "" {
		return m.apiKey, nil
	}
	k, err := m.run("vault", []string{"kv", "get", "-field=" + mtCloudflareKeyField, mtCloudflareKeyPath}, nil)
	if err != nil {
		return "", fmt.Errorf("marker unreadable: read %s#%s: %w", mtCloudflareKeyPath, mtCloudflareKeyField, err)
	}
	m.apiKey = strings.TrimSpace(k)
	return m.apiKey, nil
}

// cf makes one Cloudflare API call. 401, 403 and 429 are errors that stop
// the run, with no retry.
func (m *mtMarkerStore) cf(ctx context.Context, method, path string, body io.Reader) (int, []byte, error) {
	email := m.email()
	if email == "" {
		return 0, nil, errors.New("marker unreadable: the Cloudflare account email is unknown; mtReadList reads cloudflare_email from config.tfvars, which a git-crypt locked clone cannot read")
	}
	key, err := m.key()
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, method, m.cfAPI+path, body)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("X-Auth-Email", email)
	req.Header.Set("X-Auth-Key", key)
	if body != nil {
		req.Header.Set("Content-Type", "text/plain")
	}
	resp, err := m.http.Do(req)
	if err != nil {
		return 0, nil, fmt.Errorf("marker unreadable: Cloudflare %s: %w", method, err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	switch resp.StatusCode {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusTooManyRequests:
		return resp.StatusCode, b, fmt.Errorf("marker unreadable: Cloudflare answered %d to %s; stopping with no retry", resp.StatusCode, method)
	}
	return resp.StatusCode, b, nil
}

// ---- Home Assistant -------------------------------------------------------------------

type mtHAClient struct {
	base  string
	http  *http.Client
	token func() (string, error)
}

func newMtHA(p mtPrecision) mtHA {
	var once sync.Once
	var tok string
	var tokErr error
	return &mtHAClient{
		base: strings.TrimRight(p.HAURL, "/"),
		http: &http.Client{Timeout: 20 * time.Second},
		token: func() (string, error) {
			once.Do(func() {
				inst, ok := haInstances[p.HAInstance]
				if !ok {
					tokErr = fmt.Errorf("unknown HA instance %q", p.HAInstance)
					return
				}
				tok, tokErr = haTokenFor(inst)
			})
			return tok, tokErr
		},
	}
}

func (h *mtHAClient) do(ctx context.Context, method, path string, body io.Reader) (int, []byte, error) {
	tok, err := h.token()
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, method, h.base+path, body)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := h.http.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return resp.StatusCode, b, nil
}

func (h *mtHAClient) State(ctx context.Context, entity string) (string, error) {
	status, body, err := h.do(ctx, http.MethodGet, "/api/states/"+url.PathEscape(entity), nil)
	if err != nil {
		return "", fmt.Errorf("HA state %s: %w", entity, err)
	}
	if status == http.StatusNotFound {
		return "", fmt.Errorf("HA entity %s: %w", entity, errMtNotFound)
	}
	if status != http.StatusOK {
		return "", fmt.Errorf("HA state %s answered %d", entity, status)
	}
	var s struct {
		State string `json:"state"`
	}
	if err := json.Unmarshal(body, &s); err != nil {
		return "", fmt.Errorf("HA state %s: %w", entity, err)
	}
	return s.State, nil
}

// Call runs a service such as "switch.turn_on" on one entity.
func (h *mtHAClient) Call(ctx context.Context, service, entity string) error {
	domain, name, ok := strings.Cut(service, ".")
	if !ok || domain == "" || name == "" {
		return fmt.Errorf("HA service %q is not <domain>.<service>", service)
	}
	payload, err := json.Marshal(struct {
		EntityID string `json:"entity_id"`
	}{entity})
	if err != nil {
		return err
	}
	status, body, err := h.do(ctx, http.MethodPost, "/api/services/"+url.PathEscape(domain)+"/"+url.PathEscape(name), bytes.NewReader(payload))
	if err != nil {
		return fmt.Errorf("HA %s %s: %w", service, entity, err)
	}
	if status != http.StatusOK && status != http.StatusCreated {
		return fmt.Errorf("HA %s %s answered %d: %s", service, entity, status, body)
	}
	return nil
}

// ---- public DNS and HTTP --------------------------------------------------------------

func mtDNSAddrs(servers []string) []string {
	var out []string
	for _, s := range servers {
		out = append(out, net.JoinHostPort(s, "53"))
	}
	return out
}

// newMtResolver resolves through the given public servers, not the devvm's
// split-horizon resolver.
func newMtResolver(servers []string) mtResolver {
	addrs := mtDNSAddrs(servers)
	r := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			d := net.Dialer{Timeout: 5 * time.Second}
			var lastErr error
			for _, a := range addrs {
				c, err := d.DialContext(ctx, network, a)
				if err == nil {
					return c, nil
				}
				lastErr = err
			}
			return nil, lastErr
		},
	}
	return func(ctx context.Context, host string) ([]net.IP, error) {
		return r.LookupIP(ctx, "ip", host)
	}
}

// newMtPublicGet fetches a URL the way the public sees it: names resolve
// through the public servers, so viktorbarzin.me reaches Cloudflare.
func newMtPublicGet(servers []string) mtPublicGet {
	return mtPublicGetWith(newMtResolver(servers), 15*time.Second)
}

func mtPublicGetWith(resolve mtResolver, timeout time.Duration) mtPublicGet {
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	tr := &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			if net.ParseIP(host) != nil {
				return dialer.DialContext(ctx, network, addr)
			}
			ips, err := resolve(ctx, host)
			if err != nil {
				return nil, err
			}
			var lastErr error = fmt.Errorf("%s resolved to no address", host)
			for _, ip := range ips {
				c, err := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				if err == nil {
					return c, nil
				}
				lastErr = err
			}
			return nil, lastErr
		},
		TLSHandshakeTimeout: 10 * time.Second,
		TLSClientConfig:     trustTLSConfig(),
		ForceAttemptHTTP2:   true,
	}
	client := &http.Client{
		Timeout:   timeout,
		Transport: tr,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	return func(ctx context.Context, u string) (int, string, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			return 0, "", err
		}
		resp, err := client.Do(req)
		if err != nil {
			return 0, "", err
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		return resp.StatusCode, string(b), nil
	}
}

// ---- Garage -----------------------------------------------------------------------------

func mtGarageExec(ctx context.Context, kube mtKubeReader, argv ...string) (string, error) {
	var out bytes.Buffer
	if err := kube.Exec(ctx, "garage", "deploy/garage", "", argv, nil, &out); err != nil {
		return "", fmt.Errorf("garage %s: %w", strings.Join(argv[1:], " "), err)
	}
	return out.String(), nil
}

// mtGarageBuckets lists the buckets an access key may write to. `garage key
// info` hides the secret unless --show-secret is given, which this never
// passes.
func mtGarageBuckets(ctx context.Context, kube mtKubeReader, accessKeyID string) ([]string, error) {
	out, err := mtGarageExec(ctx, kube, "/garage", "key", "info", accessKeyID)
	if err != nil {
		return nil, err
	}
	return mtParseGarageKeyBuckets(out), nil
}

// mtParseGarageKeyBuckets reads the "BUCKETS FOR THIS KEY" table and keeps
// the buckets with write permission, by alias, or by id when there is none.
func mtParseGarageKeyBuckets(text string) []string {
	var out []string
	in := false
	sc := bufio.NewScanner(strings.NewReader(text))
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(strings.TrimSpace(line), "====") {
			in = strings.Contains(line, "BUCKETS FOR THIS KEY")
			continue
		}
		f := strings.Fields(line)
		if !in || len(f) < 2 || f[0] == "Permissions" {
			continue
		}
		if !strings.Contains(f[0], "W") {
			continue
		}
		name := f[1]
		if len(f) >= 3 {
			name = f[2]
		}
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

// mtGarageBucketSize returns a bucket's used size in bytes.
func mtGarageBucketSize(ctx context.Context, kube mtKubeReader, bucket string) (int64, error) {
	out, err := mtGarageExec(ctx, kube, "/garage", "bucket", "info", bucket)
	if err != nil {
		return 0, err
	}
	return mtParseGarageBucketSize(out)
}

var mtGarageSizeLine = lazyRegexp(`(?m)^Size:\s+.*?\(([0-9.]+)\s*(B|KiB|MiB|GiB|TiB)\)`)

func mtParseGarageBucketSize(text string) (int64, error) {
	m := mtGarageSizeLine().FindStringSubmatch(text)
	if m == nil {
		return 0, errors.New("garage bucket info: no Size line")
	}
	v, err := strconv.ParseFloat(m[1], 64)
	if err != nil {
		return 0, err
	}
	mult := map[string]float64{"B": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30, "TiB": 1 << 40}[m[2]]
	return int64(v * mult), nil
}
