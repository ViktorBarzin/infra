package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"sort"
	"strings"
	"text/template"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// The Island (spec 005 island.services, design section 3): island-postgres,
// island-garage, island-redis, island-proxy and one island-connector-<tunnel>
// per tunnel, as bare Pods in namespace island on the Precision. Bare Pods, because a
// controller cannot replace a pod without the API, which leaves with the
// R730; the kubelet still restarts their containers. Text templates live in
// this .go file: the devvm rebuild hash covers *.go but not other files.

// mtiCaddyImage is digest-pinned so a moved tag cannot change the proxy.
const mtiCaddyImage = "docker.io/library/caddy:2@sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7"

// mtiJobImage runs the file copies and checks (tar, sha256sum, sqlite3).
const mtiJobImage = "ghcr.io/viktorbarzin/job-runtime:latest"

// mtiRcloneImage is the rclone pin of stacks/garage/main.tf.
const mtiRcloneImage = "docker.io/rclone/rclone:1.76.0@sha256:7cbeec24a44f206067597c0368be4de90ae19a64d5113c7d1938bd737a81e466"

// mtIslandRoot holds the island data on the Precision's State volume.
const mtIslandRoot = "/var/lib/state/island"

const (
	mtIslandPostgresName = "island-postgres"
	mtIslandGarageName   = "island-garage"
	mtIslandProxyName    = "island-proxy"
	mtIslandRedisName    = "island-redis"
	mtIslandPGSocket     = "/tmp"
	mtTraefikName        = "traefik.traefik.svc.cluster.local"
	mtWindowPath         = "/.well-known/maintenance-window"
)

func mtIslandConnectorName(tunnel string) string { return "island-connector-" + tunnel }

// mtIslandParams is what the island builders read from the list and the
// live cluster. Images are copied from Sofia, so they never drift from it.
type mtIslandParams struct {
	Node   string
	NodeIP string
	// PodCIDRs are the Calico IPv4 pod pools. pg_hba and the sibling
	// listeners admit them whole: the Precision claims another block as
	// its pods grow, and during a window the only other pods are London's.
	PodCIDRs       []string
	PostgresImage  string
	GarageImage    string
	RedisImage     string
	ConnectorImage string
	StartedAt      time.Time
	SofiaTraefik   string
}

func mtiLabels(name string) map[string]string {
	return map[string]string{
		"app.kubernetes.io/managed-by": mtManagedBy,
		"app.kubernetes.io/name":       name,
	}
}

func mtiMemory(q string) corev1.ResourceRequirements {
	m := resource.MustParse(q)
	return corev1.ResourceRequirements{
		Requests: corev1.ResourceList{corev1.ResourceMemory: m},
		Limits:   corev1.ResourceList{corev1.ResourceMemory: m},
	}
}

// mtiTolerations tolerates the Precision's taint, and unreachable and
// not-ready with no time limit, so losing the API does not evict the pod.
func mtiTolerations() []corev1.Toleration {
	return []corev1.Toleration{
		{Key: mtOpportunisticTaint, Operator: corev1.TolerationOpExists},
		{Key: "node.kubernetes.io/unreachable", Operator: corev1.TolerationOpExists, Effect: corev1.TaintEffectNoExecute},
		{Key: "node.kubernetes.io/not-ready", Operator: corev1.TolerationOpExists, Effect: corev1.TaintEffectNoExecute},
	}
}

// mtiOnNode pins a pod spec to the Precision. It sets no priority class:
// Kyverno gives the pod namespace island's restart-group class, critical
// (island.services, ADR-0066).
func mtiOnNode(spec *corev1.PodSpec, node string) {
	spec.NodeSelector = map[string]string{"kubernetes.io/hostname": node}
	spec.Tolerations = mtiTolerations()
}

func mtIslandPod(p mtIslandParams, name string, spec corev1.PodSpec) corev1.Pod {
	spec.HostNetwork = true
	spec.RestartPolicy = corev1.RestartPolicyAlways
	mtiOnNode(&spec, p.Node)
	return corev1.Pod{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Pod"},
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: mtIslandNamespace, Labels: mtiLabels(name)},
		Spec:       spec,
	}
}

func mtiConfigMap(ns, name, key, data string) corev1.ConfigMap {
	return corev1.ConfigMap{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "ConfigMap"},
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, Labels: mtiLabels(name)},
		Data:       map[string]string{key: data},
	}
}

func mtiHostPath(name, path string) corev1.Volume {
	t := corev1.HostPathDirectoryOrCreate
	return corev1.Volume{Name: name, VolumeSource: corev1.VolumeSource{HostPath: &corev1.HostPathVolumeSource{Path: path, Type: &t}}}
}

func mtiConfigVolume(name string) corev1.Volume {
	return corev1.Volume{Name: "config", VolumeSource: corev1.VolumeSource{ConfigMap: &corev1.ConfigMapVolumeSource{
		LocalObjectReference: corev1.LocalObjectReference{Name: name},
	}}}
}

func mtiInt64(v int64) *int64 { return &v }
func mtiBool(v bool) *bool    { return &v }

func mtiRunAs(uid int64) *corev1.SecurityContext {
	return &corev1.SecurityContext{RunAsUser: mtiInt64(uid), RunAsGroup: mtiInt64(uid), RunAsNonRoot: mtiBool(uid != 0)}
}

func mtiRender[T any](name, text string, data T) (string, error) {
	t, err := template.New(name).Option("missingkey=error").Parse(text)
	if err != nil {
		return "", err
	}
	var b bytes.Buffer
	if err := t.Execute(&b, data); err != nil {
		return "", err
	}
	return b.String(), nil
}

// ---- island-postgres -------------------------------------------------------

const mtPGHBATemplate = `# island-postgres (homelab maintenance). Socket logins are for the CLI's
# kubectl exec; TCP logins need a password and come only from the
# cluster's IPv4 pod pool and loopback.
local all all trust
{{- range .Blocks}}
host all all {{.}} scram-sha-256
{{- end}}
host all all 127.0.0.1/32 scram-sha-256
`

// mtPGStartScript runs initdb on the first start, since the CNPG image has
// no docker entrypoint, then postgres on the node IP and loopback.
const mtPGStartScript = `set -e
export PGDATA=/var/lib/postgresql/data/pgdata
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  initdb -D "$PGDATA" -U postgres --auth-local=trust --auth-host=scram-sha-256 --encoding=UTF8
fi
exec postgres -D "$PGDATA" -c listen_addresses={{.NodeIP}},127.0.0.1 -c port=5432 -c max_connections=300 -c unix_socket_directories={{.Socket}} -c hba_file=/etc/island/pg_hba.conf -c password_encryption=scram-sha-256
`

// mtForwarderPort is Authentik's pgbouncer port. island-postgres answers it
// on the node IP through the forwarder container, so pgbouncer.authentik:6432
// works with no value rewritten (island.services, twin.names).
const mtForwarderPort = 6432

// mtForwarderScript is a TCP proxy from argv[1]:argv[2] to
// 127.0.0.1:argv[3]. The job image has python3 but no socat. Postgres sees
// the logins from 127.0.0.1, which pg_hba admits with a password.
const mtForwarderScript = `import asyncio, sys
LISTEN, PORT, DIAL = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
async def pipe(r, w):
    try:
        while True:
            b = await r.read(65536)
            if not b:
                break
            w.write(b)
            await w.drain()
    except Exception:
        pass
    finally:
        w.close()
async def handle(cr, cw):
    try:
        ur, uw = await asyncio.open_connection("127.0.0.1", DIAL)
    except Exception:
        cw.close()
        return
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw))
async def main():
    srv = await asyncio.start_server(handle, LISTEN, PORT)
    async with srv:
        await srv.serve_forever()
asyncio.run(main())
`

func mtIslandPostgres(p mtIslandParams) (corev1.ConfigMap, corev1.Pod) {
	hba, err := mtiRender("pg_hba", mtPGHBATemplate, struct{ Blocks []string }{p.PodCIDRs})
	if err != nil {
		panic(err) // the template is a constant; tests render it
	}
	script, err := mtiRender("pgstart", mtPGStartScript, struct{ NodeIP, Socket string }{p.NodeIP, mtIslandPGSocket})
	if err != nil {
		panic(err)
	}
	cm := mtiConfigMap(mtIslandNamespace, mtIslandPostgresName, "pg_hba.conf", hba)
	data := corev1.VolumeMount{Name: "data", MountPath: "/var/lib/postgresql/data"}
	spec := corev1.PodSpec{
		Volumes: []corev1.Volume{mtiHostPath("data", mtIslandRoot+"/postgres"), mtiConfigVolume(mtIslandPostgresName)},
		InitContainers: []corev1.Container{{
			Name:            "chown",
			Image:           p.PostgresImage,
			Command:         []string{"sh", "-c", "chown -R 26:26 /var/lib/postgresql/data && chmod 700 /var/lib/postgresql/data"},
			SecurityContext: mtiRunAs(0),
			VolumeMounts:    []corev1.VolumeMount{data},
			Resources:       mtiMemory("64Mi"),
		}},
		Containers: []corev1.Container{{
			Name:            "postgres",
			Image:           p.PostgresImage,
			Command:         []string{"bash", "-c", script},
			SecurityContext: mtiRunAs(26),
			VolumeMounts:    []corev1.VolumeMount{data, {Name: "config", MountPath: "/etc/island", ReadOnly: true}},
			Resources:       mtiMemory("2Gi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{Exec: &corev1.ExecAction{Command: []string{"pg_isready", "-h", mtIslandPGSocket, "-U", "postgres"}}},
				PeriodSeconds: 5,
			},
		}, {
			Name:            "forwarder",
			Image:           mtiJobImage,
			Command:         []string{"python3", "-c", mtForwarderScript, p.NodeIP, fmt.Sprint(mtForwarderPort), "5432"},
			SecurityContext: mtiRunAs(26),
			Resources:       mtiMemory("64Mi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{TCPSocket: &corev1.TCPSocketAction{Host: p.NodeIP, Port: intstr.FromInt32(mtForwarderPort)}},
				PeriodSeconds: 5,
			},
		}},
	}
	return cm, mtIslandPod(p, mtIslandPostgresName, spec)
}

// ---- island-garage ---------------------------------------------------------

// mtGarageTOML follows stacks/garage/files/garage.toml. S3 listens on the
// node IP for the twins; RPC and admin stay on loopback. The secrets come
// from env (GARAGE_RPC_SECRET, GARAGE_ADMIN_TOKEN), as in Sofia.
const mtGarageTOML = `# island-garage (homelab maintenance)
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "lmdb"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"

[s3_api]
s3_region = "garage"
api_bind_addr = "{{.NodeIP}}:3900"

[admin]
api_bind_addr = "127.0.0.1:3903"
`

func mtIslandGarage(p mtIslandParams) (corev1.ConfigMap, corev1.Pod) {
	toml, err := mtiRender("garage", mtGarageTOML, struct{ NodeIP string }{p.NodeIP})
	if err != nil {
		panic(err)
	}
	cm := mtiConfigMap(mtIslandNamespace, mtIslandGarageName, "garage.toml", toml)
	secretEnv := func(name, key string) corev1.EnvVar {
		return corev1.EnvVar{Name: name, ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
			LocalObjectReference: corev1.LocalObjectReference{Name: mtIslandGarageName}, Key: key,
		}}}
	}
	spec := corev1.PodSpec{
		Volumes: []corev1.Volume{mtiHostPath("data", mtIslandRoot+"/garage"), mtiConfigVolume(mtIslandGarageName)},
		// The Garage image is FROM scratch with no shell, so the init that
		// makes the directories for uid 1000 runs in the job image.
		InitContainers: []corev1.Container{{
			Name:            "chown",
			Image:           mtiJobImage,
			Command:         []string{"/bin/sh", "-c", "mkdir -p /var/lib/garage/meta /var/lib/garage/data && chown -R 1000:1000 /var/lib/garage"},
			SecurityContext: mtiRunAs(0),
			VolumeMounts:    []corev1.VolumeMount{{Name: "data", MountPath: "/var/lib/garage"}},
			Resources:       mtiMemory("64Mi"),
		}},
		Containers: []corev1.Container{{
			Name:            "garage",
			Image:           p.GarageImage,
			Args:            []string{"/garage", "server", "--single-node"},
			Env:             []corev1.EnvVar{secretEnv("GARAGE_RPC_SECRET", "rpc_secret"), secretEnv("GARAGE_ADMIN_TOKEN", "admin_token"), {Name: "NO_COLOR", Value: "1"}},
			SecurityContext: mtiRunAs(1000),
			VolumeMounts: []corev1.VolumeMount{
				{Name: "data", MountPath: "/var/lib/garage"},
				{Name: "config", MountPath: "/etc/garage.toml", SubPath: "garage.toml", ReadOnly: true},
			},
			Resources: mtiMemory("512Mi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Host: "127.0.0.1", Path: "/health", Port: intstr.FromInt32(3903)}},
				PeriodSeconds: 5,
			},
		}},
	}
	return cm, mtIslandPod(p, mtIslandGarageName, spec)
}

// mtIslandGarageSecret holds the island's own RPC secret and admin token,
// made at start.
func mtIslandGarageSecret(rpcSecret, adminToken string) corev1.Secret {
	return corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: mtIslandGarageName, Namespace: mtIslandNamespace, Labels: mtiLabels(mtIslandGarageName)},
		Data:       map[string][]byte{"rpc_secret": []byte(rpcSecret), "admin_token": []byte(adminToken)},
	}
}

// ---- island-redis ----------------------------------------------------------

// mtRedisACLPath is where Sofia's Redis keeps its ACL users. The file holds
// only #sha256 password hashes.
const mtRedisACLPath = "/data/acl/users.acl"

// mtIslandRedis is an empty Redis on the node IP (island.redis-empty): no
// data volume, no snapshot, no append-only file. It loads Sofia's ACL users
// from Secret island-redis, so apps that log in as their own user still
// can.
func mtIslandRedis(p mtIslandParams) corev1.Pod {
	spec := corev1.PodSpec{
		Volumes: []corev1.Volume{{Name: "acl", VolumeSource: corev1.VolumeSource{Secret: &corev1.SecretVolumeSource{SecretName: mtIslandRedisName}}}},
		Containers: []corev1.Container{{
			Name:  "redis",
			Image: p.RedisImage,
			Command: []string{"redis-server", "--bind", p.NodeIP, "--port", "6379", "--protected-mode", "no",
				"--save", "", "--appendonly", "no", "--dir", "/tmp", "--aclfile", "/etc/island-redis/users.acl",
				"--maxmemory", "640mb", "--maxmemory-policy", "volatile-lru"},
			SecurityContext: mtiRunAs(999),
			VolumeMounts:    []corev1.VolumeMount{{Name: "acl", MountPath: "/etc/island-redis", ReadOnly: true}},
			Resources:       mtiMemory("768Mi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{Exec: &corev1.ExecAction{Command: []string{"redis-cli", "-h", p.NodeIP, "ping"}}},
				PeriodSeconds: 5,
			},
		}},
	}
	return mtIslandPod(p, mtIslandRedisName, spec)
}

// mtIslandRedisSecret holds Sofia's ACL file. It refuses a file with no
// default user, which would lock every app out.
func mtIslandRedisSecret(acl []byte) (corev1.Secret, error) {
	if len(bytes.TrimSpace(acl)) == 0 || !bytes.Contains(acl, []byte("user default")) {
		return corev1.Secret{}, fmt.Errorf("the Sofia Redis ACL file %s is empty or has no default user", mtRedisACLPath)
	}
	return corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: mtIslandRedisName, Namespace: mtIslandNamespace, Labels: mtiLabels(mtIslandRedisName)},
		Data:       map[string][]byte{"users.acl": acl},
	}, nil
}

// ---- island-proxy ----------------------------------------------------------

// The Caddyfile (island.forward-auth, island.path-routing,
// move.sibling-names). cloudflared sends SNI traefik.traefik.svc.cluster.local
// (the tunnels' origin) and the visitor's Host; the catch-all second
// address keeps Caddy from adding a host matcher, so routing is by Host
// below. A moved host goes to its Twins' hostPorts by path; every other
// host goes to Sofia Traefik and fails fast once the R730 is off. One plain
// HTTP site per moved Service port listens on the node IP, so a Twin
// reaches a moved sibling by its Service name.

const mtCaddyGlobal = `{
	admin off
	auto_https disable_redirects
	skip_install_trust
	default_sni %[1]s
}

https://%[1]s, https:// {
	bind 127.0.0.1
	tls internal
`

const mtCaddySofia = `
	handle {
		reverse_proxy https://%s {
			header_up Host {http.request.host}
			transport http {
				tls_insecure_skip_verify
				tls_server_name {http.request.host}
				dial_timeout 3s
			}
		}
	}
}
`

// mtAuthentikHeaders are the headers Authentik's Caddy recipe copies from
// the outpost's answer to the request.
var mtAuthentikHeaders = []string{
	"X-Authentik-Username", "X-Authentik-Groups", "X-Authentik-Entitlements", "X-Authentik-Email",
	"X-Authentik-Name", "X-Authentik-Uid", "X-Authentik-Jwt", "X-Authentik-Meta-Jwks",
	"X-Authentik-Meta-Outpost", "X-Authentik-Meta-Provider", "X-Authentik-Meta-App", "X-Authentik-Meta-Version",
}

// mtOutpostPrefix is the path the embedded outpost serves on every host.
const mtOutpostPrefix = "/outpost.goauthentik.io"

// mtReservedPorts are node-IP ports a sibling listener must not take: the
// hostNetwork DaemonSets and the Island pods on the Precision. The
// hostPort range is checked apart.
var mtReservedPorts = []struct{ from, to int32 }{
	{22, 22}, {53, 53}, {179, 179}, {3900, 3901}, {3903, 3903}, {5432, 5432}, {6379, 6379}, {6432, 6432},
	{7946, 7946}, {9099, 9100}, {9120, 9120}, {9253, 9253}, {10248, 10256}, {14401, 14402}, {19809, 19809},
}

var (
	mtiHostRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$`)
	mtiPathRe = regexp.MustCompile(`^/[A-Za-z0-9._~/-]*$`)
	// mtiSecretRe is a Secret reference "<ns>/<name>"; its key in Secret
	// island-proxy-auth is "<ns>.<name>", which a namespace cannot make
	// ambiguous because it holds no dot.
	mtiSecretRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?/[a-z0-9]([a-z0-9.-]*[a-z0-9])?$`)
)

// mtiPathRoute is one path of a moved host: a prefix, or an exact path
// when the IngressRoute says Path(...).
type mtiPathRoute struct {
	Path  string
	Exact bool
	// Closed is a path of a Deployment that stays: island-proxy answers 503
	// (move.partial-host).
	Closed      bool
	ForwardAuth bool
	BasicAuth   string // the Sofia Secret "<ns>/<name>" of a basic-auth route
	Upstreams   []string
}

type mtiHost struct {
	Host   string
	Routes []mtiPathRoute // longest path first
}

// mtiTarget is one moved Service on one port and the names it answers.
type mtiTarget struct {
	Names     []string
	Upstreams []string
}

// mtiPlan is what island-proxy serves.
type mtiPlan struct {
	Hosts     []mtiHost
	Listeners map[int32][]mtiTarget // by Service port
	Authentik string                // the Authentik Twin's upstream, "" when it does not move
}

func mtIsAuthentikApp(a mtApp) bool {
	return a.Namespace == mtAuthentikNamespace && a.Deployment == mtAuthentikServer
}

// mtAuthentikWorker runs Authentik's background tasks against its
// database. The Island runs none (island.authentik-no-worker).
const mtAuthentikWorker = "goauthentik-worker"

// mtHeldWith are the Sofia Deployments of the app's namespace that stop
// with it and do not move. The Authentik worker would otherwise write to
// the Sofia database after the copy, and end's swap would lose those
// writes and run the queued tasks again.
func mtHeldWith(a mtApp) []string {
	if mtIsAuthentikApp(a) {
		return []string{mtAuthentikWorker}
	}
	return nil
}

// mtHostPortFor is the hostPort of the app's Service port, 0 when none.
func mtHostPortFor(a mtApp, svc string, port int32) int32 {
	for _, p := range a.Ports {
		if p.Service == svc && p.Port == port {
			return p.HostPort
		}
	}
	return 0
}

// mtRoutePath is a route's path, "/" when it has none.
func mtRoutePath(r mtRoute) string {
	if r.Path == "" {
		return "/"
	}
	return r.Path
}

// mtRouteExact says an IngressRoute matched the path exactly (Path, not
// PathPrefix). Ingress paths are prefixes: no moved app uses pathType Exact.
func mtRouteExact(r mtRoute) bool {
	return r.Match != "" && strings.Contains(r.Match, "Path(`"+r.Path+"`)")
}

// mtAuthentikUpstream is the Authentik Twin's HTTP upstream: the hostPort
// of its outpost route, or of its "/" route.
func mtAuthentikUpstream(nodeIP string, a mtApp) string {
	var pick *mtRoute
	for i, r := range a.Routes {
		if strings.HasPrefix(mtRoutePath(r), mtOutpostPrefix) {
			pick = &a.Routes[i]
			break
		}
		if mtRoutePath(r) == "/" && pick == nil {
			pick = &a.Routes[i]
		}
	}
	if pick == nil {
		return ""
	}
	if hp := mtHostPortFor(a, pick.Service, pick.ServicePort); hp > 0 {
		return fmt.Sprintf("%s:%d", nodeIP, hp)
	}
	return ""
}

func mtAddUpstream(list []string, u string) []string {
	for _, x := range list {
		if x == u {
			return list
		}
	}
	list = append(list, u)
	sort.Strings(list)
	return list
}

// mtIslandPlan works out what island-proxy serves and lists what it cannot.
func mtIslandPlan(nodeIP string, apps []mtApp) (mtiPlan, []mtBlocker) {
	plan := mtiPlan{Listeners: map[int32][]mtiTarget{}}
	var problems []mtBlocker
	bad := func(a mtApp, format string, args ...any) {
		problems = append(problems, mtBlocker{App: a.key(), Reason: fmt.Sprintf(format, args...)})
	}
	for _, a := range apps {
		if mtIsAuthentikApp(a) {
			plan.Authentik = mtAuthentikUpstream(nodeIP, a)
		}
	}

	// Hosts and paths.
	type pathKey struct {
		path  string
		exact bool
	}
	hosts := map[string]map[pathKey]*mtiPathRoute{}
	for _, a := range apps {
		for _, r := range a.Routes {
			if r.Tunnel == "" {
				continue
			}
			path := mtRoutePath(r)
			switch {
			case !mtiHostRe.MatchString(r.Host):
				bad(a, "host %q is not a plain DNS name", r.Host)
				continue
			case !mtiPathRe.MatchString(path):
				bad(a, "host %s: path %q has characters island-proxy does not route", r.Host, path)
				continue
			}
			hp := mtHostPortFor(a, r.Service, r.ServicePort)
			if hp == 0 {
				bad(a, "host %s path %s: Service %s port %d has no hostPort", r.Host, path, r.Service, r.ServicePort)
				continue
			}
			fwd, basic := false, ""
			switch r.Auth {
			case mtAuthAnonymous:
			case mtAuthForward:
				if plan.Authentik == "" {
					bad(a, "host %s path %s uses Authentik forward auth, and the Authentik server Twin does not move", r.Host, path)
					continue
				}
				fwd = true
			case mtAuthBasic:
				if !mtiSecretRe.MatchString(r.BasicAuthSecret) {
					bad(a, "host %s path %s uses basic auth, and its Secret %q is not a plain <namespace>/<name>", r.Host, path, r.BasicAuthSecret)
					continue
				}
				basic = r.BasicAuthSecret
			default:
				bad(a, "host %s path %s uses %s, which island-proxy does not reproduce", r.Host, path, r.Auth)
				continue
			}
			if hosts[r.Host] == nil {
				hosts[r.Host] = map[pathKey]*mtiPathRoute{}
			}
			k := pathKey{path, mtRouteExact(r)}
			pr := hosts[r.Host][k]
			if pr == nil {
				pr = &mtiPathRoute{Path: path, Exact: k.exact}
				hosts[r.Host][k] = pr
			}
			pr.ForwardAuth = pr.ForwardAuth || fwd
			if basic != "" {
				if pr.BasicAuth != "" && pr.BasicAuth != basic {
					bad(a, "host %s path %s uses two basic-auth Secrets, %s and %s", r.Host, path, pr.BasicAuth, basic)
					continue
				}
				pr.BasicAuth = basic
			}
			pr.Upstreams = mtAddUpstream(pr.Upstreams, fmt.Sprintf("%s:%d", nodeIP, hp))
		}
	}
	// Paths of Deployments that stay, on hosts the Island serves, answer
	// 503 (move.partial-host). Moved apps on one host carry the same ones,
	// and a path a moved app serves stays open.
	for _, a := range apps {
		for _, r := range a.Closed {
			if r.Tunnel == "" || hosts[r.Host] == nil {
				continue
			}
			path := mtRoutePath(r)
			if !mtiPathRe.MatchString(path) {
				bad(a, "host %s: staying path %q has characters island-proxy does not route", r.Host, path)
				continue
			}
			k := pathKey{path, mtRouteExact(r)}
			if hosts[r.Host][k] == nil {
				hosts[r.Host][k] = &mtiPathRoute{Path: path, Exact: k.exact, Closed: true}
			}
		}
	}
	for _, h := range sortedKeys(hosts) {
		var rs []mtiPathRoute
		for _, pr := range hosts[h] {
			rs = append(rs, *pr)
		}
		sort.Slice(rs, func(i, j int) bool {
			if len(rs[i].Path) != len(rs[j].Path) {
				return len(rs[i].Path) > len(rs[j].Path)
			}
			if rs[i].Exact != rs[j].Exact {
				return rs[i].Exact
			}
			return rs[i].Path < rs[j].Path
		})
		plan.Hosts = append(plan.Hosts, mtiHost{Host: h, Routes: rs})
	}

	// Sibling listeners: one per Service port.
	hostPorts := map[int32]bool{}
	for _, a := range apps {
		for _, p := range a.Ports {
			hostPorts[p.HostPort] = true
		}
	}
	type svcKey struct {
		ns, svc string
		port    int32
	}
	targets := map[svcKey]*mtiTarget{}
	bareNS := map[string]map[string]bool{} // "<svc>/<port>" -> namespaces
	var keys []svcKey
	for _, a := range apps {
		for _, p := range a.Ports {
			if p.HostPort == 0 {
				continue
			}
			if p.Port == 443 {
				// Caddy refuses plain HTTP on 443, and a caller of 443
				// speaks TLS: no listener, as for any other protocol.
				continue
			}
			if mtReservedPort(p.Port) || hostPorts[p.Port] {
				// A port that is not HTTP gets no listener: a sibling that
				// calls it over another protocol stays (move.sibling-names).
				if p.HTTP {
					bad(a, "Service %s port %d: island-proxy cannot listen on that port of the node IP, which the Precision already uses", p.Service, p.Port)
				}
				continue
			}
			k := svcKey{a.Namespace, p.Service, p.Port}
			t := targets[k]
			if t == nil {
				t = &mtiTarget{}
				targets[k] = t
				keys = append(keys, k)
				bk := fmt.Sprintf("%s/%d", p.Service, p.Port)
				if bareNS[bk] == nil {
					bareNS[bk] = map[string]bool{}
				}
				bareNS[bk][a.Namespace] = true
			}
			t.Upstreams = mtAddUpstream(t.Upstreams, fmt.Sprintf("%s:%d", nodeIP, p.HostPort))
		}
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := keys[i], keys[j]
		if a.port != b.port {
			return a.port < b.port
		}
		if a.ns != b.ns {
			return a.ns < b.ns
		}
		return a.svc < b.svc
	})
	for _, k := range keys {
		t := targets[k]
		names := mtClusterNames(k.svc, k.ns)
		// A bare name two namespaces share on one port is ambiguous; it
		// gets only the qualified forms.
		if len(bareNS[fmt.Sprintf("%s/%d", k.svc, k.port)]) == 1 {
			names = append([]string{k.svc}, names...)
		}
		t.Names = names
		plan.Listeners[k.port] = append(plan.Listeners[k.port], *t)
	}
	return plan, problems
}

func mtReservedPort(p int32) bool {
	for _, r := range mtReservedPorts {
		if p >= r.from && p <= r.to {
			return true
		}
	}
	return false
}

// mtIslandBlockers is what island-proxy cannot serve, and an unlisted probe
// whose host moves, which could then not prove the Sofia fallback. check
// reports them; start refuses them. They block the whole window, so they
// are window-scope (mtCheckReport) and name the app in the reason.
func mtIslandBlockers(p mtPrecision, apps []mtApp) []mtBlocker {
	_, plan := mtIslandPlan(p.NodeIP, apps)
	var problems []mtBlocker
	for _, b := range plan {
		problems = append(problems, mtBlocker{App: mtWindowScope, Reason: "island-proxy: " + b.App + ": " + b.Reason})
	}
	if u, err := url.Parse(p.UnlistedProbe); err == nil && u.Hostname() != "" {
		host := strings.ToLower(u.Hostname())
		for _, a := range apps {
			if slices.Contains(a.hosts(), host) {
				problems = append(problems, mtBlocker{App: mtWindowScope, Reason: fmt.Sprintf("precision.unlisted_probe %s is on host %s, which %s moves; pick a host that stays in Sofia", p.UnlistedProbe, host, a.key())})
				break
			}
		}
	}
	return problems
}

func mtCaddyfile(p mtIslandParams, apps []mtApp) (string, error) {
	plan, problems := mtIslandPlan(p.NodeIP, apps)
	if len(problems) > 0 {
		var msgs []string
		for _, b := range problems {
			msgs = append(msgs, b.App+": "+b.Reason)
		}
		return "", fmt.Errorf("island-proxy: %s", strings.Join(msgs, "; "))
	}
	var b strings.Builder
	fmt.Fprintf(&b, mtCaddyGlobal, mtTraefikName)
	var all []string
	for _, h := range plan.Hosts {
		all = append(all, h.Host)
	}
	if len(all) > 0 {
		fmt.Fprintf(&b, "\n\t@window {\n\t\thost %s\n\t\tpath %s\n\t}\n\thandle @window {\n\t\trespond \"maintenance window open since %s\" 200\n\t}\n",
			strings.Join(all, " "), mtWindowPath, p.StartedAt.UTC().Format(time.RFC3339))
	}
	for i, h := range plan.Hosts {
		// The strip sits in the outer handle and forward_auth in the inner
		// ones: Caddy orders forward_auth before request_header, so only the
		// nesting makes the strip run first.
		fmt.Fprintf(&b, "\n\t@h%d host %s\n\thandle @h%d {\n\t\trequest_header -X-Authentik-*\n", i, h.Host, i)
		fwd := false
		for _, r := range h.Routes {
			fwd = fwd || r.ForwardAuth
		}
		if fwd {
			fmt.Fprintf(&b, "\t\thandle %s/* {\n\t\t\treverse_proxy %s\n\t\t}\n", mtOutpostPrefix, plan.Authentik)
		}
		root := false
		for _, r := range h.Routes {
			switch {
			case r.Path == "/" && !r.Exact:
				root = true
				b.WriteString("\t\thandle {\n")
			case r.Exact:
				fmt.Fprintf(&b, "\t\thandle %s {\n", r.Path)
			default:
				fmt.Fprintf(&b, "\t\thandle %s* {\n", r.Path)
			}
			if r.Closed {
				b.WriteString("\t\t\trespond 503\n\t\t}\n")
				continue
			}
			if r.ForwardAuth {
				fmt.Fprintf(&b, "\t\t\tforward_auth %s {\n\t\t\t\turi %s/auth/caddy\n\t\t\t\tcopy_headers %s\n\t\t\t}\n",
					plan.Authentik, mtOutpostPrefix, strings.Join(mtAuthentikHeaders, " "))
			}
			if r.BasicAuth != "" {
				fmt.Fprintf(&b, "\t\t\tbasic_auth {\n\t\t\t\timport %s/%s\n\t\t\t}\n", mtIslandAuthDir, mtiAuthKey(r.BasicAuth))
			}
			fmt.Fprintf(&b, "\t\t\treverse_proxy %s\n\t\t}\n", strings.Join(r.Upstreams, " "))
		}
		if !root {
			b.WriteString("\t\thandle {\n\t\t\trespond 404\n\t\t}\n")
		}
		b.WriteString("\t}\n")
	}
	fmt.Fprintf(&b, mtCaddySofia, p.SofiaTraefik)
	ports := make([]int32, 0, len(plan.Listeners))
	for port := range plan.Listeners {
		ports = append(ports, port)
	}
	sort.Slice(ports, func(i, j int) bool { return ports[i] < ports[j] })
	if len(ports) > 0 && len(p.PodCIDRs) == 0 {
		return "", fmt.Errorf("island-proxy: no Calico IPv4 pool, so no Twin could call a sibling listener")
	}
	// A listener binds the node IP, which the LAN reaches, and dials the
	// Twin from the node IP, which the Twin's NetworkPolicy admits. So it
	// answers only pods and the node itself, and strips X-Authentik-* as
	// the host sites do (move.sibling-names).
	callers := strings.Join(append(slices.Clone(p.PodCIDRs), p.NodeIP+"/32"), " ")
	for _, port := range ports {
		fmt.Fprintf(&b, "\nhttp://:%d {\n\tbind %s\n\trequest_header -X-Authentik-*\n", port, p.NodeIP)
		fmt.Fprintf(&b, "\n\t@outside not remote_ip %s\n\thandle @outside {\n\t\trespond 403\n\t}\n", callers)
		for i, t := range plan.Listeners[port] {
			fmt.Fprintf(&b, "\n\t@s%d host %s\n\thandle @s%d {\n\t\treverse_proxy %s\n\t}\n", i, strings.Join(t.Names, " "), i, strings.Join(t.Upstreams, " "))
		}
		b.WriteString("\n\thandle {\n\t\trespond 502\n\t}\n}\n")
	}
	return b.String(), nil
}

func mtIslandProxy(p mtIslandParams, apps []mtApp) (corev1.ConfigMap, corev1.Pod, error) {
	cf, err := mtCaddyfile(p, apps)
	if err != nil {
		return corev1.ConfigMap{}, corev1.Pod{}, err
	}
	cm := mtiConfigMap(mtIslandNamespace, mtIslandProxyName, "Caddyfile", cf)
	spec := corev1.PodSpec{
		Volumes: []corev1.Volume{
			mtiConfigVolume(mtIslandProxyName),
			{Name: "state", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
			{Name: "auth", VolumeSource: corev1.VolumeSource{Secret: &corev1.SecretVolumeSource{SecretName: mtIslandProxyAuth}}},
		},
		Containers: []corev1.Container{{
			Name:    "caddy",
			Image:   mtiCaddyImage,
			Command: []string{"caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"},
			Env:     []corev1.EnvVar{{Name: "XDG_DATA_HOME", Value: "/state/data"}, {Name: "XDG_CONFIG_HOME", Value: "/state/config"}},
			VolumeMounts: []corev1.VolumeMount{
				{Name: "config", MountPath: "/etc/caddy", ReadOnly: true},
				{Name: "state", MountPath: "/state"},
				{Name: "auth", MountPath: mtIslandAuthDir, ReadOnly: true},
			},
			Resources: mtiMemory("128Mi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{TCPSocket: &corev1.TCPSocketAction{Host: "127.0.0.1", Port: intstr.FromInt32(443)}},
				PeriodSeconds: 5,
			},
		}},
	}
	return cm, mtIslandPod(p, mtIslandProxyName, spec), nil
}

// mtIslandProxyAuth is the Secret that holds the basic-auth users of the
// moved hosts, mounted at mtIslandAuthDir; the Caddyfile imports one key
// per Sofia Secret.
const (
	mtIslandProxyAuth = "island-proxy-auth"
	mtIslandAuthDir   = "/etc/island-auth"
)

func mtiAuthKey(secret string) string { return strings.Replace(secret, "/", ".", 1) }

// mtIslandBasicAuthSecrets are the Sofia Secrets, "<ns>/<name>", of the
// moved basic-auth routes.
func mtIslandBasicAuthSecrets(apps []mtApp) []string {
	var out []string
	for _, a := range apps {
		for _, r := range a.Routes {
			if r.Tunnel != "" && r.Auth == mtAuthBasic && r.BasicAuthSecret != "" && !slices.Contains(out, r.BasicAuthSecret) {
				out = append(out, r.BasicAuthSecret)
			}
		}
	}
	sort.Strings(out)
	return out
}

// mtIslandProxyAuthSecret turns each Sofia basic-auth Secret, keyed
// "<ns>/<name>", into Caddy's "<user> <hash>" lines. Traefik reads every
// key of an Opaque Secret as htpasswd lines; Caddy checks only bcrypt, so
// any other hash is refused.
func mtIslandProxyAuthSecret(sofia map[string]corev1.Secret) (corev1.Secret, error) {
	out := corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: mtIslandProxyAuth, Namespace: mtIslandNamespace, Labels: mtiLabels(mtIslandProxyAuth)},
		Data:       map[string][]byte{},
	}
	for _, ref := range sortedKeys(sofia) {
		sec := sofia[ref]
		if sec.Type == corev1.SecretTypeBasicAuth {
			return corev1.Secret{}, fmt.Errorf("basic-auth Secret %s holds a plain password, which island-proxy does not hash", ref)
		}
		var b strings.Builder
		for _, key := range sortedKeys(sec.Data) {
			for _, line := range strings.Split(string(sec.Data[key]), "\n") {
				line = strings.TrimSpace(line)
				if line == "" {
					continue
				}
				user, hash, ok := strings.Cut(line, ":")
				switch {
				case !ok || user == "" || strings.ContainsAny(user, " \t{}"):
					return corev1.Secret{}, fmt.Errorf("basic-auth Secret %s key %s: a line is not <user>:<hash>", ref, key)
				case !strings.HasPrefix(hash, "$2a$") && !strings.HasPrefix(hash, "$2b$") && !strings.HasPrefix(hash, "$2y$"):
					return corev1.Secret{}, fmt.Errorf("basic-auth Secret %s key %s: user %s has a hash that is not bcrypt, which Caddy cannot check", ref, key, user)
				}
				fmt.Fprintf(&b, "%s %s\n", user, hash)
			}
		}
		if b.Len() == 0 {
			return corev1.Secret{}, fmt.Errorf("basic-auth Secret %s holds no users", ref)
		}
		out.Data[mtiAuthKey(ref)] = []byte(b.String())
	}
	return out, nil
}

// ---- island-connector-<tunnel> ---------------------------------------------

// mtIslandConnector joins an existing tunnel with its existing token. The
// tunnel sends everything to https://traefik.traefik.svc.cluster.local, which
// hostAliases points at island-proxy on loopback.
func mtIslandConnector(p mtIslandParams, tunnel string, t mtTunnel) corev1.Pod {
	name := mtIslandConnectorName(tunnel)
	port := int32(t.MetricsPort)
	spec := corev1.PodSpec{
		DNSPolicy:   corev1.DNSDefault,
		HostAliases: []corev1.HostAlias{{IP: "127.0.0.1", Hostnames: []string{mtTraefikName}}},
		Containers: []corev1.Container{{
			Name:    "cloudflared",
			Image:   p.ConnectorImage,
			Command: []string{"cloudflared", "tunnel", "--no-autoupdate", "--metrics", fmt.Sprintf("127.0.0.1:%d", port), "run"},
			Env: []corev1.EnvVar{{Name: "TUNNEL_TOKEN", ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
				LocalObjectReference: corev1.LocalObjectReference{Name: name}, Key: "TUNNEL_TOKEN",
			}}}},
			Resources: mtiMemory("128Mi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Host: "127.0.0.1", Path: "/ready", Port: intstr.FromInt32(port)}},
				PeriodSeconds: 5,
			},
		}},
	}
	return mtIslandPod(p, name, spec)
}

// mtIslandConnectorSecret copies a tunnel token into namespace island.
func mtIslandConnectorSecret(tunnel string, token []byte) corev1.Secret {
	name := mtIslandConnectorName(tunnel)
	return corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: mtIslandNamespace, Labels: mtiLabels(name)},
		Data:       map[string][]byte{"TUNNEL_TOKEN": token},
	}
}

// mtParsePodPools returns the enabled Calico IPv4 pools that hand out pod
// addresses, sorted, from a `kubectl get ippools -o json` body. None is an
// error, because pg_hba would then admit no pod.
func mtParsePodPools(raw []byte) ([]string, error) {
	var list struct {
		Items []struct {
			Spec struct {
				CIDR        string   `json:"cidr"`
				Disabled    bool     `json:"disabled"`
				AllowedUses []string `json:"allowedUses"`
			} `json:"spec"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, fmt.Errorf("ippools: %w", err)
	}
	var out []string
	for _, it := range list.Items {
		sp := it.Spec
		// Calico defaults allowedUses to Workload and Tunnel.
		workload := len(sp.AllowedUses) == 0 || slices.Contains(sp.AllowedUses, "Workload")
		if !sp.Disabled && workload && !strings.Contains(sp.CIDR, ":") {
			out = append(out, sp.CIDR)
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no enabled Calico IPv4 pool for pods")
	}
	sort.Strings(out)
	return out, nil
}
