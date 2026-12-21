package main

// The shared contract of `homelab maintenance` (spec 005, ADR-0053). cli-twin
// owns this file, the list, the Twin generator, the scan, `check` and every
// adapter to outside systems. cli-window builds start, end, abort and purge on
// top of it.

import (
	"context"
	"errors"
	"io"
	"net"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
)

// mtListFile is the list of Listed apps, at the infra repo root.
const mtListFile = "maintenance-apps.yaml"

type mtList struct {
	Marker    mtMarkerConfig      `yaml:"marker"`
	Precision mtPrecision         `yaml:"precision"`
	Tunnels   map[string]mtTunnel `yaml:"tunnels"`
	Apps      []mtApp             `yaml:"apps"`
}

// mtMarkerConfig says where the window marker lives. CloudflareEmail is not
// in the list file; mtReadList fills it from config.tfvars.
type mtMarkerConfig struct {
	VaultPath           string `yaml:"vault_path"`
	KVNamespaceTitle    string `yaml:"kv_namespace_title"`
	KVKey               string `yaml:"kv_key"`
	CloudflareAccountID string `yaml:"cloudflare_account_id"`
	CloudflareEmail     string `yaml:"cloudflare_email"`
}
type mtPrecision struct {
	Node          string   `yaml:"node"`
	NodeIP        string   `yaml:"node_ip"`
	SSH           string   `yaml:"ssh"`
	HAURL         string   `yaml:"ha_url"`
	HAInstance    string   `yaml:"ha_instance"`
	PlugEntity    string   `yaml:"plug_entity"`
	Resolvers     []string `yaml:"resolvers"`
	SofiaTraefik  string   `yaml:"sofia_traefik"`
	UnlistedProbe string   `yaml:"unlisted_probe"`
}
type mtTunnel struct {
	Namespace   string `yaml:"namespace"`
	Deployment  string `yaml:"deployment"`
	Secret      string `yaml:"secret"`
	Key         string `yaml:"key"`
	MetricsPort int    `yaml:"metrics_port"`
}
type mtApp struct {
	Namespace  string   `yaml:"namespace"`
	Deployment string   `yaml:"deployment"`
	Stack      string   `yaml:"stack"`
	Tunnel     string   `yaml:"tunnel"`
	Hosts      []string `yaml:"hosts"`
	HostPort   int32    `yaml:"host_port"`
	Allow      []string `yaml:"allow"`
}

func (a mtApp) key() string { return a.Namespace + "/" + a.Deployment }

const (
	mtIslandNamespace    = "island"
	mtPriorityClass      = "maintenance-island"
	mtTwinLabel          = "island-twin"
	mtAppLabel           = "maintenance.viktorbarzin.me/app"
	mtManagedBy          = "homelab-maintenance"
	mtTwinSuffix         = "-twin"
	mtOpportunisticTaint = "node-role.viktorbarzin.me/opportunistic"
	mtStorageClass       = "local-path"
)

// mtDataNames are the shared Postgres and Garage names a Twin keeps using.
// hostAliases point them at the Precision.
var mtDataNames = []string{
	"pg-cluster-rw.dbaas.svc.cluster.local", "pg-cluster-rw.dbaas",
	"postgresql.dbaas.svc.cluster.local", "postgresql.dbaas",
	"garage.garage.svc.cluster.local", "garage.garage",
}

var errMtNotFound = errors.New("not found")

// mtKubeReader is the read-only half of kubectl. Get and List return the
// `-o json` body; an absent object is errMtNotFound.
type mtKubeReader interface {
	Get(ctx context.Context, ns, resource, name string) ([]byte, error)
	List(ctx context.Context, ns, resource, selector string) ([]byte, error)
	Exec(ctx context.Context, ns, pod, container string, argv []string, stdin io.Reader, stdout io.Writer) error
}
type mtKube interface {
	mtKubeReader
	Apply(ctx context.Context, manifest []byte) error
	Delete(ctx context.Context, ns, resource, name string) error
	Scale(ctx context.Context, ns, resource, name string, replicas int32) error
	Patch(ctx context.Context, ns, resource, name string, mergePatch []byte) error
}

type mtResolver func(ctx context.Context, host string) ([]net.IP, error)
type mtPublicGet func(ctx context.Context, url string) (status int, body string, err error)

type mtWindow struct {
	StartedAt         time.Time             `json:"started_at"`
	ListYAML          string                `json:"list_yaml"`
	Apps              map[string]mtAppState `json:"apps"`
	ConnectorReplicas map[string]int32      `json:"connector_replicas"`
}
type mtAppState struct {
	Reached  string   `json:"reached"`
	Replicas int32    `json:"replicas"`
	CronJobs []string `json:"cronjobs"`
}
type mtMarkerState struct {
	VaultActive bool
	KVActive    bool
	Window      *mtWindow
}
type mtMarker interface {
	Read(ctx context.Context) (mtMarkerState, error)
	Set(ctx context.Context, w mtWindow) error
	Save(ctx context.Context, w mtWindow) error
	Clear(ctx context.Context) error
}
type mtHA interface {
	State(ctx context.Context, entity string) (string, error)
	Call(ctx context.Context, service, entity string) error
}

// mtSource is everything the Twin generator reads from the live cluster.
type mtSource struct {
	App         mtApp
	Deployment  appsv1.Deployment
	Service     corev1.Service
	Ingresses   []networkingv1.Ingress
	ForwardAuth map[string]bool
	Secrets     map[string]corev1.Secret
	ConfigMaps  map[string]corev1.ConfigMap
	PVCs        map[string]corev1.PersistentVolumeClaim
	DBSecrets   map[string]string
	Namespaces  []string
	CronJobs    []string
	NodeIP      string
	NodeTaints  []corev1.Taint
}
type mtFinding struct{ Where, Name, Why string }
type mtDatabase struct{ Name, Owner, Secret string }
type mtBucketKey struct{ Secret, IDKey, SecretKey, AccessKeyID string }
type mtTwin struct {
	App           mtApp
	Deployment    appsv1.Deployment
	SecretCopies  []corev1.Secret
	PVCCopies     []corev1.PersistentVolumeClaim
	NetworkPolicy networkingv1.NetworkPolicy
	AppPort       int32
	Databases     []mtDatabase
	BucketKeys    []mtBucketKey
	CronJobs      []string
	Findings      []mtFinding
}
type mtBlocker struct{ App, Reason string }

// Implemented by cli-twin.
//   func parseMtList(raw []byte) (mtList, error)
//   func mtReadList(cwd, home string) (mtList, []byte, error)
//   func mtLoadSource(ctx context.Context, kube mtKubeReader, list mtList, app mtApp) (mtSource, error)
//   func mtBuildTwin(ctx context.Context, src mtSource, p mtPrecision, resolve mtResolver) (mtTwin, []mtBlocker)
//   func mtGarageBuckets(ctx context.Context, kube mtKubeReader, accessKeyID string) ([]string, error)
//   func mtYAML[T any](obj T) ([]byte, error)   -- generic is fine; marshals with sigs.k8s.io/yaml
//   func newMtKubectl() mtKube
//   func newMtMarker(cfg mtMarkerConfig) mtMarker
//   func newMtHA(p mtPrecision) mtHA
//   func newMtResolver(servers []string) mtResolver
//   func newMtPublicGet(servers []string) mtPublicGet
//   func maintenanceCheckMain(args []string) error
// Implemented by cli-window.
//   func maintenanceStartMain(args []string) error
//   func maintenanceEndMain(args []string) error
//   func maintenanceAbortMain(args []string) error
//   func maintenancePurgeMain(args []string) error

func maintenanceCommands() []Command {
	return []Command{
		{Path: []string{"maintenance"}, Tier: TierRead, Summary: "Maintenance window verbs: check|start|end|abort|purge (run `homelab maintenance` for help)", Run: maintenanceHelp},
		{Path: []string{"maintenance", "check"}, Tier: TierRead, Summary: "build each Twin from the live cluster without creating it and list what blocks a window; changes nothing", Run: maintenanceCheckMain},
		{Path: []string{"maintenance", "start"}, Tier: TierWrite, Summary: "open a Maintenance window: marker, wake the Precision, Island, Twins, tunnels; ends with 'R730 safe to shut down'", Run: maintenanceStartMain},
		{Path: []string{"maintenance", "end"}, Tier: TierWrite, Summary: "close the window: Sofia connectors back, data restored and checked, marker cleared, Precision off", Run: maintenanceEndMain},
		{Path: []string{"maintenance", "abort"}, Tier: TierWrite, Summary: "undo a started window: undo apps before their copy, run end for the rest", Run: maintenanceAbortMain},
		{Path: []string{"maintenance", "purge"}, Tier: TierWrite, Summary: "delete Island data on the Precision and the _prewindow databases; refuses while a window is open", Run: maintenancePurgeMain},
	}
}
