package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"text/template"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// The Island (spec 005 island.parts, design section 3): island-postgres,
// island-garage, island-proxy and one island-connector-<tunnel> per tunnel,
// as bare Pods in namespace island on the Precision. Bare Pods, because a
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
	mtIslandPGSocket     = "/tmp"
	mtTraefikName        = "traefik.traefik.svc.cluster.local"
	mtWindowPath         = "/.well-known/maintenance-window"
)

func mtIslandConnectorName(tunnel string) string { return "island-connector-" + tunnel }

// mtIslandParams is what the island builders read from the list and the
// live cluster. Images are copied from Sofia, so they never drift from it.
type mtIslandParams struct {
	Node           string
	NodeIP         string
	CalicoBlocks   []string
	PostgresImage  string
	GarageImage    string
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

// mtiOnNode pins a pod spec to the Precision with the island priority.
func mtiOnNode(spec *corev1.PodSpec, node string) {
	spec.NodeSelector = map[string]string{"kubernetes.io/hostname": node}
	spec.Tolerations = mtiTolerations()
	spec.PriorityClassName = mtPriorityClass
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
# Precision's own pod blocks and loopback.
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
exec postgres -D "$PGDATA" -c listen_addresses={{.NodeIP}},127.0.0.1 -c port=5432 -c unix_socket_directories={{.Socket}} -c hba_file=/etc/island/pg_hba.conf -c password_encryption=scram-sha-256
`

func mtIslandPostgres(p mtIslandParams) (corev1.ConfigMap, corev1.Pod) {
	hba, err := mtiRender("pg_hba", mtPGHBATemplate, struct{ Blocks []string }{p.CalicoBlocks})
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
			Resources:       mtiMemory("1Gi"),
			ReadinessProbe: &corev1.Probe{
				ProbeHandler:  corev1.ProbeHandler{Exec: &corev1.ExecAction{Command: []string{"pg_isready", "-h", mtIslandPGSocket, "-U", "postgres"}}},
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

// ---- island-proxy ----------------------------------------------------------

// mtCaddyfileTemplate: cloudflared sends SNI traefik.traefik.svc.cluster.local
// (the tunnels' origin) and the visitor's Host. The catch-all second address
// keeps Caddy from adding a host matcher, so routing is by Host below.
// Listed hosts go to their twin's hostPort; every other host goes to Sofia
// Traefik and fails fast once the R730 is off.
const mtCaddyfileTemplate = `{
	admin off
	auto_https disable_redirects
	skip_install_trust
	default_sni {{.Traefik}}
}

https://{{.Traefik}}, https:// {
	bind 127.0.0.1
	tls internal

	@window {
		host {{.AllHosts}}
		path {{.WindowPath}}
	}
	handle @window {
		respond "maintenance window open since {{.StartedAt}}" 200
	}
{{range .Apps}}
	@app{{.Index}} host {{.Hosts}}
	handle @app{{.Index}} {
		reverse_proxy {{.Upstream}}
	}
{{end}}
	handle {
		reverse_proxy https://{{.Sofia}} {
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

var mtiHostRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$`)

type mtiCaddyApp struct {
	Index    int
	Hosts    string
	Upstream string
}

func mtCaddyfile(p mtIslandParams, apps []mtApp) (string, error) {
	var all []string
	var routes []mtiCaddyApp
	for i, a := range apps {
		for _, h := range a.Hosts {
			if !mtiHostRe.MatchString(h) {
				return "", fmt.Errorf("%s: host %q is not a plain DNS name", a.key(), h)
			}
		}
		if a.HostPort <= 0 {
			return "", fmt.Errorf("%s: no host_port", a.key())
		}
		all = append(all, a.Hosts...)
		routes = append(routes, mtiCaddyApp{Index: i, Hosts: strings.Join(a.Hosts, " "), Upstream: fmt.Sprintf("%s:%d", p.NodeIP, a.HostPort)})
	}
	return mtiRender("Caddyfile", mtCaddyfileTemplate, struct {
		Traefik, AllHosts, WindowPath, StartedAt, Sofia string
		Apps                                            []mtiCaddyApp
	}{mtTraefikName, strings.Join(all, " "), mtWindowPath, p.StartedAt.UTC().Format(time.RFC3339), p.SofiaTraefik, routes})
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
		},
		Containers: []corev1.Container{{
			Name:    "caddy",
			Image:   mtiCaddyImage,
			Command: []string{"caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"},
			Env:     []corev1.EnvVar{{Name: "XDG_DATA_HOME", Value: "/state/data"}, {Name: "XDG_CONFIG_HOME", Value: "/state/config"}},
			VolumeMounts: []corev1.VolumeMount{
				{Name: "config", MountPath: "/etc/caddy", ReadOnly: true},
				{Name: "state", MountPath: "/state"},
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

// mtParseCalicoBlocks returns the node's IPv4 Calico blocks, sorted, from a
// `kubectl get blockaffinities -o json` body. None is an error, because
// pg_hba would then admit no pod.
func mtParseCalicoBlocks(raw []byte, node string) ([]string, error) {
	var list struct {
		Items []struct {
			Spec struct {
				Node string `json:"node"`
				CIDR string `json:"cidr"`
			} `json:"spec"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, fmt.Errorf("blockaffinities: %w", err)
	}
	var out []string
	for _, it := range list.Items {
		if it.Spec.Node == node && !strings.Contains(it.Spec.CIDR, ":") {
			out = append(out, it.Spec.CIDR)
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("node %s owns no IPv4 Calico block", node)
	}
	sort.Strings(out)
	return out, nil
}
