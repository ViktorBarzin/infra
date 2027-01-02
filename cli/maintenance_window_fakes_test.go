package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"regexp"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	sigsyaml "sigs.k8s.io/yaml"
)

// A simulated world for the window verbs: a cluster that keeps the objects
// the verbs write, the two Postgres servers, island-garage, the Precision
// over ssh, HA, the marker and the public edge. Every write lands in one
// ordered log, so tests assert order and the absence of writes. No test
// makes a live call.

const wfListYAML = `marker:
  vault_path: secret/maintenance
  kv_namespace_title: maintenance-marker
  kv_key: active
  cloudflare_account_id: acct
precision:
  node: dell-worker
  node_ip: 192.168.8.20
  ssh: wizard@192.168.8.20
  ha_url: https://ha-london.example
  ha_instance: london
  plug_entity: switch.precision
  agent_user: wizard-agent
  t3_url: https://t3-precision.example
  resolvers: [1.1.1.1]
  sofia_traefik: 10.0.20.203:443
  unlisted_probe: https://pages.viktorbarzin.me/assets/page.css
tunnels:
  sof: {namespace: cloudflared, deployment: cloudflared, secret: cloudflared-tunnel, key: TUNNEL_TOKEN, metrics_port: 14401, domains: [viktorbarzin.me]}
  com: {namespace: tatkovagradina, deployment: cloudflared, secret: tatkovagradina-tunnel, key: TUNNEL_TOKEN, metrics_port: 14402, domains: [tatkovagradina.com]}
exclude:
  - {namespace: kube-system, reason: platform}
`

// wfACL is the fake Sofia Redis ACL file: a default user and one app user
// with a made-up hash.
const wfACL = "user default on nopass ~* &* +@all\nuser netbox on #0000000000000000000000000000000000000000000000000000000000000001 ~netbox:* +@all\n"

const (
	wfPrimary = "pg-cluster-v18-1"
	wfRedis   = "redis-v2-0"
	wfKeyID   = "GK0123456789abcdef01234567"
	wfKeySec  = "0000000000000000000000000000000000000000000000000000000000000002"
)

type wfWorld struct {
	t   *testing.T
	mu  sync.Mutex
	log []string // every call that changes something, in order
	all []string // every call, in order

	objects map[string][]byte // "ns/resource/name" -> JSON
	applied []wfApplied       // every manifest applied, in order

	comments  map[string]string // "<server>/<db>" -> COMMENT ON DATABASE
	databases map[string]bool   // "<server>/<db>"
	counts    map[string]string // "<server>/<db>" -> counts output; default wfCounts
	keys      map[string]bool   // island-garage keys
	buckets   map[string]bool   // island-garage buckets
	prewindow []string          // Sofia _prewindow_ databases

	// node
	joined      bool // dell-worker is in the cluster
	nodeUp      bool
	tetherOn    bool
	stamp       string
	metrics     map[string]float64
	nodeWakes   bool // HA turn_on brings dell-worker into the cluster
	plug        string
	markerState mtMarkerState
	// closing is the Vault note of a window whose marker is clear but whose
	// tail has not finished. Save drops it, as the real Save writes only its
	// own keys; Clear keeps it.
	closing *mtWindow
	// dbProblems is what the Sofia database preflight query prints.
	dbProblems string
	// dbFrame is what the frame query prints, by "<server>/<db>".
	dbFrame map[string]string
	now     time.Time

	// codes are the HTTP answers by host, for the public edge and for curl
	// on the Precision; a host not in it answers 200.
	codes map[string]int

	// redirects are the Location of a host's answer, for curl's
	// %{redirect_url}; forged is the code a host answers when the request
	// carries X-Authentik-Username, when set.
	redirects map[string]string
	forged    map[string]int

	// pending are the Twins ("<ns>/<name>-twin") the scheduler leaves
	// Pending; quota are the Twins whose pod a quota refuses, with the
	// message.
	pending map[string]bool
	quota   map[string]string
	// planBlockers are added to the plan's blockers.
	planBlockers []mtBlocker

	// moved and twins are what the plan and the Twin builder answer:
	// wfMoved and wfTwins unless a test adds apps.
	moved []mtApp
	twins map[string]mtTwin
	// plugLag is how many HA state reads still answer "on" after the plug
	// was switched off, as HA London lags the switch (wake.plug).
	plugLag int
	// failedJobs are the job pods ("<ns>/<name>") that end in Failed.
	failedJobs map[string]bool

	// fault injection: a non-nil error from fail makes that call fail.
	fail func(call string) error

	// quiet is what the quiet gate answers (start.quiet-gate); nil lets
	// start go ahead.
	quiet error
	// drills are the Drill records in secret/maintenance-drills.
	drills map[string]mtDrillRecord
	// protected are the plan's Protected hosts (drill.pass).
	protected []string
	// cutArmed is when the fake Precision armed the outage cut's apply
	// timer; the cut holds from cutArmed+mtCutDelay for mtCutTTL.
	cutArmed *time.Time
	// t3Turns are the T3 threads t3-active-threads lists on the Precision;
	// t3Err, when set, is what that call fails with instead.
	t3Turns []string
	t3Err   error
}

// cutHolds says the outage cut drops the Precision's traffic to Sofia now.
func (w *wfWorld) cutHolds() bool {
	if w.cutArmed == nil {
		return false
	}
	from := w.cutArmed.Add(mtCutDelay)
	return !w.now.Before(from) && w.now.Before(from.Add(mtCutTTL))
}

// cutTable says the island-cut table exists on the Precision.
func (w *wfWorld) cutTable() bool {
	return w.cutArmed != nil && !w.now.Before(w.cutArmed.Add(mtCutDelay)) && w.now.Before(w.cutArmed.Add(mtCutDelay+mtCutTTL))
}

// putNS adds a namespace with its restart group label.
func (w *wfWorld) putNS(ns, group string) {
	w.put("", "namespaces", ns, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns, Labels: map[string]string{rsGroupLabel: group}}})
}

// wfDrills is the fake secret/maintenance-drills.
type wfDrills struct{ w *wfWorld }

func (d wfDrills) Read(context.Context) (map[string]mtDrillRecord, error) {
	if err := d.w.note("drills read", false); err != nil {
		return nil, err
	}
	out := map[string]mtDrillRecord{}
	for k, v := range d.w.drills {
		out[k] = v
	}
	return out, nil
}

func (d wfDrills) Write(_ context.Context, batch string, r mtDrillRecord) error {
	if err := d.w.note("drills write "+batch+" "+r.Result, true); err != nil {
		return err
	}
	d.w.drills[batch] = r
	return nil
}

type wfApplied struct{ name, yaml string }

// wfBasicAuthSecret holds a fake htpasswd line; wfBcrypt is not a real hash.
const (
	wfBasicAuthSecret = "admin-users"
	wfBcrypt          = "$2a$10$fakefakefakefakefakefuOq0Wq7Jm3iX8tZ8iN0vQ1eYyq3n5Y2"
)

const wfCounts = "public.items|5\ndrizzle.migrations|3\n"

func newWfWorld(t *testing.T) *wfWorld {
	w := &wfWorld{
		t: t, objects: map[string][]byte{}, comments: map[string]string{}, databases: map[string]bool{},
		counts: map[string]string{}, keys: map[string]bool{}, buckets: map[string]bool{}, metrics: map[string]float64{}, codes: map[string]int{},
		redirects: map[string]string{}, forged: map[string]int{}, pending: map[string]bool{}, quota: map[string]string{},
		tetherOn: true, nodeWakes: true, plug: "off",
		now:   time.Date(2026, 12, 21, 9, 30, 0, 0, time.UTC),
		moved: wfMoved(), twins: wfTwins(), failedJobs: map[string]bool{},
		drills: map[string]mtDrillRecord{},
	}
	w.putNS("authentik", "1-critical")
	w.putNS("tatkovagradina", "2-user-facing")
	w.putNS("vaultwarden", "2-user-facing")
	w.putNS("learn", "3-nice-to-have")
	w.databases["sofia/tatkovagradina"] = true
	w.databases["sofia/authentik"] = true
	// learn signs in through Authentik forward auth: "/" sends a visitor to
	// the outpost.
	w.codes["learn.viktorbarzin.me"] = 302
	w.redirects["learn.viktorbarzin.me"] = "https://learn.viktorbarzin.me/outpost.goauthentik.io/start?rd=https%3A%2F%2Flearn.viktorbarzin.me%2F"
	one, two, three, zero := int32(1), int32(2), int32(3), int32(0)
	w.putDeploy("authentik", "goauthentik-server", two, "server", "ghcr.io/goauthentik/server:2026.11.1")
	w.putDeploy("authentik", "goauthentik-worker", one, "worker", "ghcr.io/goauthentik/server:2026.11.1")
	w.putDeploy("learn", "learn", zero, "learn", "ghcr.io/viktorbarzin/learn:1")
	learn, _ := wfGet[appsv1.Deployment](w, "learn", "deployments", "learn")
	learn.Labels = map[string]string{"app": "learn", "sablier.enable": "true", "sablier.group": "learn"}
	w.put("learn", "deployments", "learn", &learn)
	w.putSecret("authentik", "goauthentik", map[string]string{"AUTHENTIK_POSTGRESQL__PASSWORD": "pw-ak", "AUTHENTIK_POSTGRESQL__HOST": "pgbouncer.authentik"})
	w.put("redis", "services", "redis-master", &corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "redis-master", Namespace: "redis"},
		Spec: corev1.ServiceSpec{Selector: map[string]string{"app": "redis-v2"}}})
	w.putDeploy("vaultwarden", "vaultwarden", one, "vaultwarden", "vaultwarden/server:1.38.0")
	// vaultwarden's volume attaches to one node, where its running pod
	// mounts it: a trial pins the sender there.
	w.put("vaultwarden", "persistentvolumeclaims", "vaultwarden-data-encrypted", &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Name: "vaultwarden-data-encrypted", Namespace: "vaultwarden"},
		Spec:       corev1.PersistentVolumeClaimSpec{AccessModes: []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce}}})
	w.put("vaultwarden", "pods", "vaultwarden-abc", &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "vaultwarden-abc", Namespace: "vaultwarden"},
		Spec: corev1.PodSpec{NodeName: "k8s-node2", Volumes: []corev1.Volume{{Name: "data", VolumeSource: corev1.VolumeSource{
			PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "vaultwarden-data-encrypted"}}}}},
		Status: corev1.PodStatus{Phase: corev1.PodRunning}})
	w.putDeploy("tatkovagradina", "tatkovagradina", two, "tatkovagradina", "ghcr.io/viktorbarzin/tatkovagradina:1")
	w.putDeploy("cloudflared", "cloudflared", three, "cloudflared", "cloudflare/cloudflared:2026.12.0")
	w.putDeploy("tatkovagradina", "cloudflared", two, "cloudflared", "cloudflare/cloudflared:2026.12.0")
	w.putDeploy("garage", "garage", one, "garage", "docker.io/dxflrs/garage:v2.6.0@sha256:bb")
	f := false
	// A stand-in CronJob that mounts vaultwarden's moved PVC, so the window
	// suspends and resumes it (twin.cronjobs). The live app's periodic work
	// is a Loop, which the Twin leaves out (twin.no-loop).
	for _, cj := range []string{"vaultwarden-export"} {
		w.put("vaultwarden", "cronjobs", cj, &batchv1.CronJob{ObjectMeta: metav1.ObjectMeta{Name: cj, Namespace: "vaultwarden"}, Spec: batchv1.CronJobSpec{Suspend: &f}})
	}
	w.putSecret("tatkovagradina", "tatkovagradina-db-creds", map[string]string{"DATABASE_URL": "postgresql://tatkovagradina:pw-live@postgresql.dbaas:5432/tatkovagradina"})
	w.putSecret("tatkovagradina", "tatkovagradina-bucket", map[string]string{"S3_ACCESS_KEY_ID": wfKeyID, "S3_SECRET_ACCESS_KEY": wfKeySec})
	w.putSecret("vaultwarden", "vaultwarden-secrets", map[string]string{"smtp_password": "x"})
	w.putSecret("vaultwarden", wfBasicAuthSecret, map[string]string{"users": "alice:" + wfBcrypt + "\n"})
	w.putSecret("cloudflared", "cloudflared-tunnel", map[string]string{"TUNNEL_TOKEN": "tok-sof"})
	w.putSecret("tatkovagradina", "tatkovagradina-tunnel", map[string]string{"TUNNEL_TOKEN": "tok-com"})
	w.put("dbaas", "services", "postgresql", &corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "postgresql", Namespace: "dbaas"},
		Spec: corev1.ServiceSpec{Selector: map[string]string{"cnpg.io/instanceName": wfPrimary}}})
	return w
}

func (w *wfWorld) key(ns, resource, name string) string { return ns + "/" + resource + "/" + name }

func (w *wfWorld) put(ns, resource, name string, obj interface{ GetName() string }) {
	b, err := json.Marshal(obj)
	if err != nil {
		w.t.Fatal(err)
	}
	w.objects[w.key(ns, resource, name)] = b
}

func (w *wfWorld) putDeploy(ns, name string, replicas int32, container, image string) {
	d := appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns},
		Spec: appsv1.DeploymentSpec{Replicas: &replicas, Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{
			Containers: []corev1.Container{{Name: container, Image: image}},
		}}},
	}
	wfSettle(&d)
	w.put(ns, "deployments", name, &d)
}

func (w *wfWorld) putSecret(ns, name string, data map[string]string) {
	s := corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns}, Data: map[string][]byte{}}
	for k, v := range data {
		s.Data[k] = []byte(v)
	}
	w.put(ns, "secrets", name, &s)
}

func wfSettle(d *appsv1.Deployment) {
	r := int32(1)
	if d.Spec.Replicas != nil {
		r = *d.Spec.Replicas
	}
	d.Status = appsv1.DeploymentStatus{Replicas: r, AvailableReplicas: r, UpdatedReplicas: r}
}

func (w *wfWorld) note(call string, write bool) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.all = append(w.all, call)
	if write {
		w.log = append(w.log, call)
	}
	if w.fail != nil {
		return w.fail(call)
	}
	return nil
}

func wfGet[T any](w *wfWorld, ns, resource, name string) (T, bool) {
	var obj T
	b, ok := w.objects[w.key(ns, resource, name)]
	if !ok {
		return obj, false
	}
	if err := json.Unmarshal(b, &obj); err != nil {
		w.t.Fatal(err)
	}
	return obj, true
}

// ---- mtKube ----------------------------------------------------------------

type wfKube struct{ w *wfWorld }

func (k wfKube) Get(_ context.Context, ns, resource, name string) ([]byte, error) {
	if err := k.w.note(fmt.Sprintf("get %s %s/%s", resource, ns, name), false); err != nil {
		return nil, err
	}
	if resource == "nodes" && name == "dell-worker" {
		return k.w.nodeJSON()
	}
	if b, ok := k.w.objects[k.w.key(ns, resource, name)]; ok {
		return b, nil
	}
	return nil, fmt.Errorf("%s %s/%s: %w", resource, ns, name, errMtNotFound)
}

func (w *wfWorld) nodeJSON() ([]byte, error) {
	if !w.joined {
		return nil, fmt.Errorf("node dell-worker: %w", errMtNotFound)
	}
	ready := corev1.ConditionFalse
	if w.nodeUp && w.plug == "on" && !w.cutHolds() {
		ready = corev1.ConditionTrue
	}
	n := corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "dell-worker"}, Status: corev1.NodeStatus{
		Conditions: []corev1.NodeCondition{{Type: corev1.NodeReady, Status: ready}},
	}}
	return json.Marshal(n)
}

func (k wfKube) List(_ context.Context, ns, resource, selector string) ([]byte, error) {
	if err := k.w.note(fmt.Sprintf("list %s %s %s", resource, ns, selector), false); err != nil {
		return nil, err
	}
	switch {
	case resource == "pods" && ns == "dbaas":
		p := corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: wfPrimary, Namespace: "dbaas"}, Spec: corev1.PodSpec{
			Containers: []corev1.Container{{Name: "postgres", Image: "ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18@sha256:aa"}},
		}}
		return json.Marshal(mtObjList[corev1.Pod]{Items: []corev1.Pod{p}})
	case resource == "pods" && ns == mtRedisNamespace:
		if selector != "app=redis-v2" {
			return nil, fmt.Errorf("fake: redis pods asked with selector %q", selector)
		}
		p := corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: wfRedis, Namespace: "redis"}, Spec: corev1.PodSpec{
			Containers: []corev1.Container{{Name: "redis", Image: "docker.io/library/redis:8.12.1-alpine"}},
		}, Status: corev1.PodStatus{Phase: corev1.PodRunning}}
		return json.Marshal(mtObjList[corev1.Pod]{Items: []corev1.Pod{p}})
	case resource == "pods" && strings.Contains(selector, mtAppLabel+"="):
		// A Twin's pods: one Pending pod when the scheduler left it Pending.
		_, app, _ := strings.Cut(selector, mtAppLabel+"=")
		var items []corev1.Pod
		for twin := range k.w.pending {
			tns, name, _ := strings.Cut(twin, "/")
			if tns+"."+strings.TrimSuffix(name, mtTwinSuffix) == app {
				items = append(items, corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: name + "-abc", Namespace: tns}, Status: corev1.PodStatus{
					Phase:      corev1.PodPending,
					Conditions: []corev1.PodCondition{{Type: corev1.PodScheduled, Status: corev1.ConditionFalse, Reason: corev1.PodReasonUnschedulable}},
				}})
			}
		}
		return json.Marshal(mtObjList[corev1.Pod]{Items: items})
	case resource == "pods" && selector == "":
		// The stored pods of the namespace.
		var items []corev1.Pod
		for _, key := range sortedKeys(k.w.objects) {
			if !strings.HasPrefix(key, k.w.key(ns, "pods", "")) {
				continue
			}
			var p corev1.Pod
			if err := json.Unmarshal(k.w.objects[key], &p); err != nil {
				return nil, err
			}
			items = append(items, p)
		}
		return json.Marshal(mtObjList[corev1.Pod]{Items: items})
	case resource == "blockaffinities.crd.projectcalico.org":
		return []byte(`{"items":[{"spec":{"cidr":"10.10.5.0/26","node":"dell-worker","state":"confirmed","deleted":"false"}},{"spec":{"cidr":"10.10.7.0/26","node":"k8s-node1","state":"confirmed"}}]}`), nil
	case resource == "ippools.crd.projectcalico.org":
		return []byte(`{"items":[{"spec":{"cidr":"10.10.0.0/16","allowedUses":["Workload","Tunnel"]}},{"spec":{"cidr":"fd62::/56"}}]}`), nil
	}
	return []byte(`{"items":[]}`), nil
}

var wfSQLComment = regexp.MustCompile(`COMMENT ON DATABASE "([^"]+)" IS '([^']*)'`)
var wfSQLLit = regexp.MustCompile(`datname = '([^']+)'`)
var wfSQLCreate = regexp.MustCompile(`CREATE DATABASE "([^"]+)"`)
var wfSQLRename = regexp.MustCompile(`ALTER DATABASE "([^"]+)" RENAME TO "([^"]+)"`)
var wfSQLDrop = regexp.MustCompile(`DROP DATABASE (?:IF EXISTS )?"([^"]+)"`)
var wfSQLPrefix = regexp.MustCompile(`starts_with\(datname, '([^']+)'\)`)
var wfSQLUncomment = regexp.MustCompile(`datname = '([^']+)' AND shobj_description\(oid, 'pg_database'\) = '([^']*)'`)

func (k wfKube) Exec(_ context.Context, ns, pod, container string, argv []string, stdin io.Reader, stdout io.Writer) error {
	w := k.w
	in := ""
	if stdin != nil {
		b, err := io.ReadAll(stdin)
		if err != nil {
			return err
		}
		in = string(b)
	}
	joined := strings.Join(argv, " ")
	write := regexp.MustCompile(`CREATE|DROP|ALTER|COMMENT ON`).MatchString(in) ||
		strings.Contains(joined, "-xpf") || strings.Contains(joined, "-delete") ||
		regexp.MustCompile(`/garage (key import|bucket create|bucket allow)`).MatchString(joined)
	call := fmt.Sprintf("exec %s/%s: %s", ns, pod, joined)
	if in != "" {
		call += " <<< " + in
	}
	if err := w.note(call, write); err != nil {
		return err
	}
	server := ""
	switch {
	case ns == mtIslandNamespace && pod == mtIslandPostgresName:
		server = "island"
	case ns == "dbaas" && pod == wfPrimary:
		server = "sofia"
	}
	if server != "" {
		db := argv[mtArgAfter(argv, "-d")]
		switch {
		case strings.Contains(in, mtDBPreflightTag):
			fmt.Fprint(stdout, w.dbProblems)
		case strings.Contains(in, mtDBFrameTag):
			fmt.Fprint(stdout, w.dbFrame[server+"/"+db])
		case strings.Contains(in, "IS NULL', datname)"):
			m := wfSQLUncomment.FindStringSubmatch(in)
			if w.comments[server+"/"+m[1]] == m[2] {
				delete(w.comments, server+"/"+m[1])
			}
		case strings.Contains(in, "shobj_description"):
			m := wfSQLLit.FindStringSubmatch(in)
			fmt.Fprintln(stdout, w.comments[server+"/"+m[1]])
		case strings.Contains(in, "query_to_xml"):
			out, ok := w.counts[server+"/"+db]
			if !ok {
				out = wfCounts
			}
			fmt.Fprint(stdout, out)
		case strings.Contains(in, "datname ~ "):
			re := regexp.MustCompile(`_prewindow_[0-9]{8}t[0-9]{6}(_[0-9]+)?$`)
			var names []string
			for _, n := range w.prewindow {
				if re.MatchString(n) {
					names = append(names, n)
				}
			}
			for k := range w.databases {
				if n, ok := strings.CutPrefix(k, server+"/"); ok && re.MatchString(n) {
					names = append(names, n)
				}
			}
			sort.Strings(names)
			fmt.Fprint(stdout, strings.Join(names, "\n"))
		case strings.Contains(in, "starts_with(datname"):
			prefix := wfSQLPrefix.FindStringSubmatch(in)[1]
			var names []string
			for _, n := range w.prewindow {
				if strings.HasPrefix(n, prefix) {
					names = append(names, n)
				}
			}
			for k := range w.databases {
				if n, ok := strings.CutPrefix(k, server+"/"); ok && strings.HasPrefix(n, prefix) {
					names = append(names, n)
				}
			}
			sort.Strings(names)
			fmt.Fprint(stdout, strings.Join(names, "\n"))
		default:
			// One statement per line, applied in order.
			for _, line := range strings.Split(in, "\n") {
				if m := wfSQLDrop.FindStringSubmatch(line); m != nil {
					delete(w.databases, server+"/"+m[1])
					delete(w.comments, server+"/"+m[1])
				}
				if m := wfSQLCreate.FindStringSubmatch(line); m != nil {
					w.databases[server+"/"+m[1]] = true
				}
				if m := wfSQLRename.FindStringSubmatch(line); m != nil {
					if w.databases[server+"/"+m[2]] {
						return fmt.Errorf("ERROR:  database %q already exists", m[2])
					}
					delete(w.databases, server+"/"+m[1])
					w.databases[server+"/"+m[2]] = true
					w.comments[server+"/"+m[2]] = w.comments[server+"/"+m[1]]
				}
				if m := wfSQLComment.FindStringSubmatch(line); m != nil {
					w.comments[server+"/"+m[1]] = m[2]
				}
			}
		}
		return nil
	}
	switch {
	case ns == mtRedisNamespace && pod == wfRedis && joined == "cat "+mtRedisACLPath:
		fmt.Fprint(stdout, wfACL)
	case len(argv) > 2 && argv[0] == "/garage" && argv[1] == "key" && argv[2] == "info":
		if !w.keys[argv[3]] {
			return errors.New("key not found")
		}
	case len(argv) > 2 && argv[0] == "/garage" && argv[1] == "key" && argv[2] == "import":
		w.keys[argv[len(argv)-2]] = true
	case len(argv) > 2 && argv[0] == "/garage" && argv[1] == "bucket" && argv[2] == "info":
		if !w.buckets[argv[3]] {
			return errors.New("bucket not found")
		}
	case len(argv) > 2 && argv[0] == "/garage" && argv[1] == "bucket" && argv[2] == "create":
		w.buckets[argv[3]] = true
	case argv[0] == "tar" && argv[3] == "-cf":
		fmt.Fprint(stdout, "TAR")
	case argv[0] == "tar":
		if _, err := io.Copy(io.Discard, stdin); err != nil {
			return err
		}
	case joined == "sh -c "+mtSumScript:
		fmt.Fprintln(stdout, "abc  ./db.sqlite3")
	case joined == "sh -c "+mtIntegrityScript, joined == "sh -c "+mtIntegrityScriptRO:
		fmt.Fprintln(stdout, "./db.sqlite3: ok")
	}
	return nil
}

func mtArgAfter(argv []string, flag string) int {
	for i, a := range argv {
		if a == flag {
			return i + 1
		}
	}
	return 0
}

func (k wfKube) Apply(_ context.Context, manifest []byte) error {
	var tm struct {
		metav1.TypeMeta   `json:",inline"`
		metav1.ObjectMeta `json:"metadata"`
	}
	if err := sigsyaml.Unmarshal(manifest, &tm); err != nil {
		return err
	}
	if err := k.w.note(fmt.Sprintf("apply %s %s/%s", tm.Kind, tm.Namespace, tm.Name), true); err != nil {
		return err
	}
	k.w.applied = append(k.w.applied, wfApplied{tm.Namespace + "/" + tm.Name, string(manifest)})
	switch tm.Kind {
	case "Pod":
		var p corev1.Pod
		if err := sigsyaml.Unmarshal(manifest, &p); err != nil {
			return err
		}
		switch {
		case p.Spec.RestartPolicy == corev1.RestartPolicyNever && k.w.failedJobs[p.Namespace+"/"+p.Name]:
			p.Status.Phase = corev1.PodFailed
		case p.Spec.RestartPolicy == corev1.RestartPolicyNever && strings.HasPrefix(p.Name, "mt-job-"):
			p.Status.Phase = corev1.PodSucceeded
		default:
			p.Status.Phase = corev1.PodRunning
			p.Status.Conditions = []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue}}
		}
		k.w.put(p.Namespace, "pods", p.Name, &p)
	case "Deployment":
		var d appsv1.Deployment
		if err := sigsyaml.Unmarshal(manifest, &d); err != nil {
			return err
		}
		wfSettle(&d)
		key := d.Namespace + "/" + d.Name
		switch {
		case k.w.quota[key] != "":
			d.Status = appsv1.DeploymentStatus{Conditions: []appsv1.DeploymentCondition{{
				Type: appsv1.DeploymentReplicaFailure, Status: corev1.ConditionTrue, Reason: "FailedCreate", Message: k.w.quota[key],
			}}}
		case k.w.pending[key]:
			d.Status = appsv1.DeploymentStatus{Replicas: 1, UnavailableReplicas: 1}
		}
		k.w.put(d.Namespace, "deployments", d.Name, &d)
	default:
		js, err := sigsyaml.YAMLToJSON(manifest)
		if err != nil {
			return err
		}
		res := map[string]string{"Secret": "secrets", "ConfigMap": "configmaps", "PersistentVolumeClaim": "persistentvolumeclaims", "NetworkPolicy": "networkpolicies"}[tm.Kind]
		if res == "" {
			return fmt.Errorf("fake: cannot apply kind %s", tm.Kind)
		}
		if tm.Kind == "Secret" {
			var s corev1.Secret
			if err := json.Unmarshal(js, &s); err != nil {
				return err
			}
			if s.Data == nil {
				s.Data = map[string][]byte{}
			}
			for k2, v := range s.StringData {
				s.Data[k2] = []byte(v)
			}
			s.StringData = nil
			k.w.put(s.Namespace, res, s.Name, &s)
			return nil
		}
		k.w.objects[k.w.key(tm.Namespace, res, tm.Name)] = js
	}
	return nil
}

func (k wfKube) Delete(_ context.Context, ns, resource, name string) error {
	if err := k.w.note(fmt.Sprintf("delete %s %s/%s", resource, ns, name), true); err != nil {
		return err
	}
	delete(k.w.objects, k.w.key(ns, resource, name))
	return nil
}

func (k wfKube) Scale(_ context.Context, ns, resource, name string, replicas int32) error {
	if err := k.w.note(fmt.Sprintf("scale %s/%s %d", ns, name, replicas), true); err != nil {
		return err
	}
	d, ok := wfGet[appsv1.Deployment](k.w, ns, resource, name)
	if !ok {
		return fmt.Errorf("deployment %s/%s: %w", ns, name, errMtNotFound)
	}
	d.Spec.Replicas = &replicas
	wfSettle(&d)
	k.w.put(ns, resource, name, &d)
	return nil
}

func (k wfKube) Patch(_ context.Context, ns, resource, name string, patch []byte) error {
	if err := k.w.note(fmt.Sprintf("patch %s %s/%s %s", resource, ns, name, patch), true); err != nil {
		return err
	}
	switch resource {
	case "deployments":
		d, ok := wfGet[appsv1.Deployment](k.w, ns, resource, name)
		if !ok {
			return errMtNotFound
		}
		var p struct {
			Metadata struct {
				Labels map[string]string `json:"labels"`
			} `json:"metadata"`
		}
		if err := json.Unmarshal(patch, &p); err != nil {
			return err
		}
		if d.Labels == nil {
			d.Labels = map[string]string{}
		}
		for l, v := range p.Metadata.Labels {
			d.Labels[l] = v
		}
		k.w.put(ns, resource, name, &d)
	case "cronjobs":
		cj, ok := wfGet[batchv1.CronJob](k.w, ns, resource, name)
		if !ok {
			return errMtNotFound
		}
		var p struct {
			Spec struct {
				Suspend bool `json:"suspend"`
			} `json:"spec"`
		}
		if err := json.Unmarshal(patch, &p); err != nil {
			return err
		}
		cj.Spec.Suspend = &p.Spec.Suspend
		k.w.put(ns, resource, name, &cj)
	case "secrets", "persistentvolumeclaims":
		var p struct {
			Metadata struct {
				Annotations map[string]string `json:"annotations"`
			} `json:"metadata"`
		}
		if err := json.Unmarshal(patch, &p); err != nil {
			return err
		}
		var meta struct {
			metav1.TypeMeta `json:",inline"`
			Metadata        metav1.ObjectMeta `json:"metadata"`
			Spec            json.RawMessage   `json:"spec,omitempty"`
			Data            json.RawMessage   `json:"data,omitempty"`
		}
		b, ok := k.w.objects[k.w.key(ns, resource, name)]
		if !ok {
			return errMtNotFound
		}
		if err := json.Unmarshal(b, &meta); err != nil {
			return err
		}
		if meta.Metadata.Annotations == nil {
			meta.Metadata.Annotations = map[string]string{}
		}
		for a, v := range p.Metadata.Annotations {
			meta.Metadata.Annotations[a] = v
		}
		out, err := json.Marshal(meta)
		if err != nil {
			return err
		}
		k.w.objects[k.w.key(ns, resource, name)] = out
	default:
		return fmt.Errorf("fake: cannot patch %s", resource)
	}
	return nil
}

// ---- the Precision, HA, the marker, the public edge -------------------------

type wfNode struct{ w *wfWorld }

func (n wfNode) Run(_ context.Context, argv ...string) (string, error) {
	w := n.w
	joined := strings.Join(argv, " ")
	t3 := strings.Contains(joined, "t3-active-threads")
	write := !(argv[0] == "curl" || argv[0] == "true" || t3 || strings.Contains(joined, "is-active") || strings.HasPrefix(joined, "sh -c cat "))
	if err := w.note("node "+joined, write); err != nil {
		return "", err
	}
	if !w.nodeUp || w.plug != "on" || w.cutHolds() {
		return "", &mtNodeUnreachable{errors.New("ssh: connect to host 192.168.8.20 port 22: No route to host")}
	}
	switch {
	case t3:
		if w.t3Err != nil {
			return "", w.t3Err
		}
		if len(w.t3Turns) == 0 {
			return "", nil
		}
		return strings.Join(w.t3Turns, "\n") + "\n", nil
	case argv[0] == "nft" && argv[1] == "-c":
	case argv[0] == "systemd-run" && argv[1] == "--unit="+mtCutApplyUnit:
		at := w.now
		w.cutArmed = &at
	case argv[0] == "systemd-run":
	case joined == strings.Join(mtCutPresentArgv(), " "):
		if w.cutTable() {
			return "table inet island-cut {}", nil
		}
		return "", errors.New("Error: No such file or directory; did you mean table 'filter' in family ip?")
	case strings.Contains(joined, "is-active"):
		if w.tetherOn {
			return "active\n", nil
		}
		return "inactive\n", nil
	case joined == "systemctl stop "+mtTetherTimer:
		w.tetherOn = false
	case joined == "systemctl start "+mtTetherTimer:
		w.tetherOn = true
	case strings.HasPrefix(joined, "sh -c cat "):
		return w.stamp + "\n", nil
	case argv[0] == "sh" && strings.Contains(argv[2], "printf"):
		w.stamp = argv[len(argv)-1]
	case joined == "systemctl poweroff":
		w.nodeUp = false
	case argv[0] == "curl" && strings.Contains(joined, "/metrics"):
		port := argv[len(argv)-1]
		w.metrics[port]++
		return fmt.Sprintf("# HELP x\ncloudflared_tunnel_total_requests %.0f\n", w.metrics[port]), nil
	case argv[0] == "curl":
		host, forged := "", false
		for _, a := range argv {
			if h, ok := strings.CutPrefix(a, "Host: "); ok {
				host = h
			}
			forged = forged || strings.HasPrefix(a, "X-Authentik-Username:")
		}
		code := w.code(host)
		if c, ok := w.forged[host]; ok && forged {
			code = c
		}
		if strings.Contains(joined, "%{redirect_url}") {
			return fmt.Sprintf("%d %s", code, w.redirects[host]), nil
		}
		return fmt.Sprint(code), nil
	}
	return "", nil
}

func (w *wfWorld) code(host string) int {
	if c, ok := w.codes[host]; ok {
		return c
	}
	return 200
}

type wfHA struct{ w *wfWorld }

func (h wfHA) State(_ context.Context, entity string) (string, error) {
	if err := h.w.note("ha state "+entity, false); err != nil {
		return "", err
	}
	if h.w.plug == "off" && h.w.plugLag > 0 {
		h.w.plugLag--
		return "on", nil
	}
	return h.w.plug, nil
}

func (h wfHA) Call(_ context.Context, service, entity string) error {
	if err := h.w.note("ha "+service+" "+entity, true); err != nil {
		return err
	}
	switch service {
	case "switch.turn_on":
		h.w.plug = "on"
		h.w.nodeUp = true
		h.w.joined = h.w.joined || h.w.nodeWakes
	case "switch.turn_off":
		h.w.plug = "off"
	}
	return nil
}

type wfMarker struct{ w *wfWorld }

func (m wfMarker) Read(context.Context) (mtMarkerState, error) {
	if err := m.w.note("marker read", false); err != nil {
		return mtMarkerState{}, err
	}
	st := m.w.markerState
	if st.Window != nil {
		cp := wfCopyWindow(*st.Window)
		st.Window = &cp
	}
	return st, nil
}

func wfCopyWindow(w mtWindow) mtWindow {
	b, _ := json.Marshal(w)
	var out mtWindow
	_ = json.Unmarshal(b, &out)
	return out
}

func (m wfMarker) Set(_ context.Context, win mtWindow) error {
	if err := m.w.note("marker set", true); err != nil {
		return err
	}
	cp := wfCopyWindow(win)
	m.w.markerState = mtMarkerState{VaultActive: true, KVActive: true, Window: &cp}
	m.w.closing = nil
	return nil
}

// Save follows the real store: it writes the record with active=true.
func (m wfMarker) Save(_ context.Context, win mtWindow) error {
	if err := m.w.note("marker save", true); err != nil {
		return err
	}
	cp := wfCopyWindow(win)
	m.w.markerState.VaultActive = true
	m.w.markerState.Window = &cp
	m.w.closing = nil
	return nil
}

func (m wfMarker) Clear(context.Context) error {
	if err := m.w.note("marker clear kv", true); err != nil {
		return err
	}
	m.w.markerState.VaultActive, m.w.markerState.KVActive = false, false
	m.w.markerState.Window = nil // the real Read returns no record once active=false
	return nil
}

// ClearVault follows the real store: it writes active=false and leaves
// Workers KV alone.
func (m wfMarker) ClearVault(context.Context) error {
	if err := m.w.note("marker clear vault", true); err != nil {
		return err
	}
	m.w.markerState.VaultActive = false
	m.w.markerState.Window = nil
	return nil
}

type wfClosing struct{ w *wfWorld }

func (c wfClosing) Read(context.Context) (*mtWindow, error) {
	if err := c.w.note("closing read", false); err != nil {
		return nil, err
	}
	if c.w.closing == nil {
		return nil, nil
	}
	cp := wfCopyWindow(*c.w.closing)
	return &cp, nil
}

func (c wfClosing) Write(_ context.Context, win mtWindow) error {
	if err := c.w.note("closing write", true); err != nil {
		return err
	}
	cp := wfCopyWindow(win)
	c.w.closing = &cp
	return nil
}

func (c wfClosing) Clear(context.Context) error {
	if c.w.closing == nil {
		return c.w.note("closing clear (absent)", false)
	}
	if err := c.w.note("closing clear", true); err != nil {
		return err
	}
	c.w.closing = nil
	return nil
}

// ---- the env ---------------------------------------------------------------

// wfMoved is the fake moved set in start order: Authentik (island), the
// shop and vaultwarden (user-facing), learn (internal, forward auth,
// parked by Sablier at 0 replicas).
func wfMoved() []mtApp {
	route := func(host, svc string, port, target int32, auth mtAuth) mtRoute {
		tun := "sof"
		if strings.HasSuffix(host, "tatkovagradina.com") {
			tun = "com"
		}
		return mtRoute{Host: host, Path: "/", Tunnel: tun, Auth: auth, Service: svc, ServicePort: port, TargetPort: target}
	}
	outpost := route("authentik.viktorbarzin.me", "ak-outpost-authentik-embedded-outpost", 9000, 9000, mtAuthAnonymous)
	// vaultwarden stands in for a basic-auth host such as owntracks.
	vwRoute := route("vaultwarden.viktorbarzin.me", "vaultwarden", 80, 8080, mtAuthBasic)
	vwRoute.BasicAuthSecret = "vaultwarden/" + wfBasicAuthSecret
	outpost.Path = "/outpost.goauthentik.io"
	return []mtApp{
		{Namespace: "authentik", Deployment: "goauthentik-server",
			// The worker stays and writes the authentik database: a Stopped
			// writer of the server's Database group (move.stopped-writer).
			DBOwner: "authentik/goauthentik-server", Stops: []string{"authentik/goauthentik-worker"},
			Routes: []mtRoute{route("authentik.viktorbarzin.me", "goauthentik-server", 80, 9000, mtAuthAnonymous), outpost},
			Ports: []mtPort{
				{Service: "ak-outpost-authentik-embedded-outpost", Port: 9000, TargetPort: 9000, HostPort: 18100, HTTP: true},
				{Service: "goauthentik-server", Port: 80, TargetPort: 9000, HostPort: 18100, HTTP: true},
			}},
		{Namespace: "tatkovagradina", Deployment: "tatkovagradina",
			Routes: []mtRoute{
				route("tatkovagradina.com", "tatkovagradina", 80, 3000, mtAuthAnonymous),
				route("www.tatkovagradina.com", "tatkovagradina", 80, 3000, mtAuthAnonymous),
			},
			Ports: []mtPort{{Service: "tatkovagradina", Port: 80, TargetPort: 3000, HostPort: 18102, HTTP: true}}},
		{Namespace: "vaultwarden", Deployment: "vaultwarden",
			Routes: []mtRoute{vwRoute},
			Ports:  []mtPort{{Service: "vaultwarden", Port: 80, TargetPort: 8080, HostPort: 18103, HTTP: true}}},
		{Namespace: "learn", Deployment: "learn",
			Routes: []mtRoute{route("learn.viktorbarzin.me", "learn", 80, 3000, mtAuthForward)},
			Ports:  []mtPort{{Service: "learn", Port: 80, TargetPort: 3000, HostPort: 18101, HTTP: true}}},
	}
}

func wfSecretCopy(a mtApp, name string, data map[string]string) corev1.Secret {
	s := corev1.Secret{TypeMeta: metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: name + mtTwinSuffix, Namespace: a.Namespace, Labels: mtCopyLabels(a)}, Data: map[string][]byte{}}
	for k, v := range data {
		s.Data[k] = []byte(v)
	}
	return s
}

func wfTwinDeploy(a mtApp) appsv1.Deployment {
	one := int32(1)
	return appsv1.Deployment{TypeMeta: metav1.TypeMeta{APIVersion: "apps/v1", Kind: "Deployment"},
		ObjectMeta: metav1.ObjectMeta{Name: a.Deployment + mtTwinSuffix, Namespace: a.Namespace}, Spec: appsv1.DeploymentSpec{Replicas: &one}}
}

func wfNetpol(a mtApp) networkingv1.NetworkPolicy {
	return networkingv1.NetworkPolicy{TypeMeta: metav1.TypeMeta{APIVersion: "networking.k8s.io/v1", Kind: "NetworkPolicy"},
		ObjectMeta: metav1.ObjectMeta{Name: a.Deployment + "-island-twin", Namespace: a.Namespace}}
}

func wfTwins() map[string]mtTwin {
	moved := wfMoved()
	ak, shop, vw, learn := moved[0], moved[1], moved[2], moved[3]
	secretCopy, twinDeploy, netpol := wfSecretCopy, wfTwinDeploy, wfNetpol
	return map[string]mtTwin{
		ak.key(): {
			App: ak, Deployment: twinDeploy(ak), NetworkPolicy: netpol(ak),
			SecretCopies: []corev1.Secret{secretCopy(ak, "goauthentik", map[string]string{"AUTHENTIK_POSTGRESQL__PASSWORD": "pw-ak", "AUTHENTIK_POSTGRESQL__HOST": "pgbouncer.authentik"})},
			Databases:    []mtDatabase{{Name: "authentik", Owner: "authentik", Secret: "goauthentik", Key: "AUTHENTIK_POSTGRESQL__PASSWORD"}},
		},
		vw.key(): {
			App: vw, Deployment: twinDeploy(vw), NetworkPolicy: netpol(vw),
			SecretCopies: []corev1.Secret{secretCopy(vw, "vaultwarden-secrets", map[string]string{"smtp_password": "x"})},
			PVCCopies: []corev1.PersistentVolumeClaim{{TypeMeta: metav1.TypeMeta{APIVersion: "v1", Kind: "PersistentVolumeClaim"},
				ObjectMeta: metav1.ObjectMeta{Name: "vaultwarden-data-encrypted" + mtTwinSuffix, Namespace: "vaultwarden"}}},
			CronJobs: []string{"vaultwarden-export"},
		},
		shop.key(): {
			App: shop, Deployment: twinDeploy(shop), NetworkPolicy: netpol(shop),
			SecretCopies: []corev1.Secret{
				secretCopy(shop, "tatkovagradina-db-creds", map[string]string{"DATABASE_URL": "postgresql://tatkovagradina:pw-live@postgresql.dbaas:5432/tatkovagradina"}),
				secretCopy(shop, "tatkovagradina-bucket", map[string]string{"S3_ACCESS_KEY_ID": wfKeyID, "S3_SECRET_ACCESS_KEY": wfKeySec}),
			},
			Databases:  []mtDatabase{{Name: "tatkovagradina", Owner: "tatkovagradina", Secret: "tatkovagradina-db-creds", Key: "DATABASE_URL", KeyHoldsURL: true}},
			BucketKeys: []mtBucketKey{{Secret: "tatkovagradina-bucket", IDKey: "S3_ACCESS_KEY_ID", SecretKey: "S3_SECRET_ACCESS_KEY", AccessKeyID: wfKeyID}},
		},
		learn.key(): {App: learn, Deployment: twinDeploy(learn), NetworkPolicy: netpol(learn)},
	}
}

// wfPlan is check's report on the fake world: the moved set, its Twins,
// the island-proxy blockers from the real check and planBlockers.
func (w *wfWorld) wfPlan(list mtList) mtCheckReport {
	moved, twins := w.moved, w.twins
	rep := mtCheckReport{Set: mtMovedSet{Moved: moved}}
	for _, a := range moved {
		rep.Apps = append(rep.Apps, mtCheckApp{Twin: twins[a.key()]})
	}
	rep.Blockers = append(mtIslandBlockers(list.Precision, moved), w.planBlockers...)
	rep.ProtectedHosts = w.protected
	return rep
}

func (w *wfWorld) env(out *bytes.Buffer) mtWindowEnv {
	list, err := parseMtList([]byte(wfListYAML))
	if err != nil {
		w.t.Fatal(err)
	}
	return mtWindowEnv{
		List: list, ListYAML: []byte(wfListYAML),
		Kube: wfKube{w}, Marker: wfMarker{w}, HA: wfHA{w}, Node: wfNode{w}, Closing: wfClosing{w},
		Public: func(_ context.Context, raw string) (int, string, error) {
			u, err := url.Parse(raw)
			if err != nil {
				w.t.Fatal(err)
			}
			return w.code(u.Host), "", w.note("public GET "+raw, false)
		},
		Now:   func() time.Time { return w.now },
		Sleep: func(d time.Duration) { w.now = w.now.Add(d) },
		Out:   out,
		Plan: func(context.Context) (mtCheckReport, error) {
			return w.wfPlan(list), w.note("preflight", false)
		},
		Twins: func(_ context.Context, _ mtList, apps []mtApp) (map[string]mtTwin, []mtBlocker, error) {
			all := w.twins
			out := map[string]mtTwin{}
			for _, a := range apps {
				out[a.key()] = all[a.key()]
			}
			return out, nil, w.note("twins", false)
		},
		Buckets: func(context.Context, string) ([]string, error) { return []string{"tatkovagradina"}, nil },
		Quiet: func(context.Context) error {
			if err := w.note("quiet gate", false); err != nil {
				return err
			}
			return w.quiet
		},
		Drills: wfDrills{w},
	}
}

// ---- assertions ------------------------------------------------------------

// wfIndex is the index of the first log line at or after from that
// contains want, or -1.
func wfIndex(log []string, from int, want string) int {
	for i := from; i < len(log); i++ {
		if strings.Contains(log[i], want) {
			return i
		}
	}
	return -1
}

// wfAssertOrder checks that each want appears in log after the previous one.
func wfAssertOrder(t *testing.T, log []string, wants ...string) {
	t.Helper()
	at := 0
	for _, want := range wants {
		i := wfIndex(log, at, want)
		if i < 0 {
			if j := wfIndex(log, 0, want); j >= 0 {
				t.Fatalf("%q is at %d, before an earlier expected call (position %d)\nlog:\n%s", want, j, at, wfDump(log))
			}
			t.Fatalf("%q never happens\nlog:\n%s", want, wfDump(log))
		}
		at = i + 1
	}
}

func wfDump(log []string) string {
	var b strings.Builder
	for i, l := range log {
		if len(l) > 160 {
			l = l[:160] + "..."
		}
		fmt.Fprintf(&b, "%3d %s\n", i, l)
	}
	return b.String()
}

func wfNone(t *testing.T, log []string, unwanted string) {
	t.Helper()
	if i := wfIndex(log, 0, unwanted); i >= 0 {
		t.Fatalf("%q happened at %d\nlog:\n%s", unwanted, i, wfDump(log))
	}
}

func wfSortedKeys(m map[string]bool) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// wfStarted runs start to the end on a fresh world and resets the log.
func wfStarted(t *testing.T) (*wfWorld, mtWindowEnv, *bytes.Buffer) {
	t.Helper()
	return wfStartedWith(t, nil)
}

// wfStartedWith is wfStarted on a world edit changed first.
func wfStartedWith(t *testing.T, edit func(*wfWorld)) (*wfWorld, mtWindowEnv, *bytes.Buffer) {
	t.Helper()
	w := newWfWorld(t)
	if edit != nil {
		edit(w)
	}
	var out bytes.Buffer
	env := w.env(&out)
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("start: %v\nlog:\n%s", err, wfDump(w.log))
	}
	w.log, w.all = nil, nil
	out.Reset()
	return w, env, &out
}
