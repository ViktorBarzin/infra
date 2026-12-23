package main

// The shared contract of `homelab maintenance` (spec 005, ADR-0053,
// ADR-0055). go-check owns this file.

import (
	"context"
	"errors"
	"io"
	"net"
	"sort"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
)

// mtListFile is the Maintenance list, at the infra repo root.
const mtListFile = "maintenance-apps.yaml"

// mtList is maintenance-apps.yaml (list.excludes). It names what stays, not
// what moves: check and start compute the moved set from the live cluster.
type mtList struct {
	Marker    mtMarkerConfig      `yaml:"marker"`
	Precision mtPrecision         `yaml:"precision"`
	Tunnels   map[string]mtTunnel `yaml:"tunnels"`
	Exclude   []mtExclude         `yaml:"exclude"`
	Absent    mtAbsentConfig      `yaml:"absent"`
	Tiers     mtTierExceptions    `yaml:"tiers"`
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

// mtTunnel is one Cloudflare tunnel. A host belongs to the tunnel when it
// equals one of Domains or ends in "." plus one of them.
type mtTunnel struct {
	Namespace   string   `yaml:"namespace"`
	Deployment  string   `yaml:"deployment"`
	Secret      string   `yaml:"secret"`
	Key         string   `yaml:"key"`
	MetricsPort int      `yaml:"metrics_port"`
	Domains     []string `yaml:"domains"`
}

// mtExclude keeps a whole namespace in Sofia, or one Deployment when
// Deployment is set.
type mtExclude struct {
	Namespace  string `yaml:"namespace"`
	Deployment string `yaml:"deployment,omitempty"`
	Reason     string `yaml:"reason"`
}

// mtAbsentConfig names the Absent services: a lowercase host, a "<svc>.<ns>"
// Service name, "ns:<namespace>" for every Service of a namespace, or an IP.
// Shared ones apply to every Moved app, Namespaces[ns] to that namespace.
type mtAbsentConfig struct {
	Shared     []string            `yaml:"shared"`
	Namespaces map[string][]string `yaml:"namespaces"`
}

// mtTierExceptions override the tier rule for whole namespaces.
type mtTierExceptions struct {
	UserFacing []string `yaml:"user_facing"`
	Internal   []string `yaml:"internal"`
}

// mtTier is an Island tier (tier.classes).
type mtTier string

const (
	mtTierIsland     mtTier = "island"
	mtTierUserFacing mtTier = "user-facing"
	mtTierInternal   mtTier = "internal"
)

// mtTiers lists the tiers highest first.
var mtTiers = []mtTier{mtTierIsland, mtTierUserFacing, mtTierInternal}

// mtTierClass is the PriorityClass of a tier. stacks/opportunistic-nodes
// declares them: maintenance-island 1500000, maintenance-user-facing
// 1450000, maintenance-internal 1400000.
func mtTierClass(t mtTier) string {
	switch t {
	case mtTierIsland:
		return "maintenance-island"
	case mtTierUserFacing:
		return "maintenance-user-facing"
	default:
		return "maintenance-internal"
	}
}

// mtTierRank sorts tiers: 0 is the highest.
func mtTierRank(t mtTier) int {
	for i, x := range mtTiers {
		if x == t {
			return i
		}
	}
	return len(mtTiers)
}

// mtAuth is how Sofia guards a route.
type mtAuth string

const (
	mtAuthAnonymous     mtAuth = ""
	mtAuthForward       mtAuth = "forward-auth"        // Authentik embedded outpost
	mtAuthForwardPublic mtAuth = "forward-auth-public" // Authentik public outpost; such a route stays
	mtAuthBasic         mtAuth = "basic-auth"
	mtAuthIPAllowList   mtAuth = "ip-allow-list"
)

// mtApp is one Moved app: a Deployment check and start computed to move. It
// is computed, never written in the list, and saved in the Vault state.
type mtApp struct {
	Namespace   string    `json:"namespace"`
	Deployment  string    `json:"deployment"`
	Tier        mtTier    `json:"tier"`
	MemoryBytes int64     `json:"memory_bytes"`
	Routes      []mtRoute `json:"routes,omitempty"`
	Ports       []mtPort  `json:"ports,omitempty"`
	// Absent are the Absent services the app reads, as canonical names
	// ("<svc>.<ns>", a host or an IP).
	Absent []string `json:"absent,omitempty"`
	// Closed are the routes of Deployments that stay, on hosts this app
	// serves. island-proxy answers 503 on them (move.partial-host). Two
	// moved apps on one host carry the same Closed routes.
	Closed []mtRoute `json:"closed,omitempty"`
}

func (a mtApp) key() string { return a.Namespace + "/" + a.Deployment }

// hosts are the distinct route hosts, sorted.
func (a mtApp) hosts() []string {
	seen := map[string]bool{}
	var out []string
	for _, r := range a.Routes {
		if !seen[r.Host] {
			seen[r.Host] = true
			out = append(out, r.Host)
		}
	}
	sort.Strings(out)
	return out
}

// mtRoute is one Ingress path or IngressRoute route that reaches the app.
// Match is the raw IngressRoute match, "" for an Ingress. Tunnel is "" when
// the host is outside every tunnel's domains; such a route gets no island
// route. BasicAuthSecret is "<ns>/<name>" of the Secret a basicAuth
// Middleware reads. IPAllowList says an IP allow list guards the route as
// well; Auth is then the other guard, or ip-allow-list when there is none.
// island-proxy reproduces no allow list, so check blocks a moved route that
// has one (island.forward-auth). Guards are the "<ns>-<name>" keys of the
// route's other forwardAuth Middlewares, such as Turnstile, Anubis or x402;
// island-proxy reproduces none, so check blocks those routes too.
type mtRoute struct {
	Host            string   `json:"host"`
	Path            string   `json:"path,omitempty"`
	Match           string   `json:"match,omitempty"`
	Tunnel          string   `json:"tunnel,omitempty"`
	Auth            mtAuth   `json:"auth,omitempty"`
	IPAllowList     bool     `json:"ip_allow_list,omitempty"`
	Guards          []string `json:"guards,omitempty"`
	BasicAuthSecret string   `json:"basic_auth_secret,omitempty"`
	Service         string   `json:"service"`
	ServicePort     int32    `json:"service_port"`
	TargetPort      int32    `json:"target_port"`
}

// mtPort is one Service port of a Moved app. HostPort is keyed by the
// container TargetPort, so two Service ports with one target share it.
type mtPort struct {
	Service    string `json:"service"`
	Port       int32  `json:"port"`
	TargetPort int32  `json:"target_port"`
	HostPort   int32  `json:"host_port"`
	HTTP       bool   `json:"http"`
}

// mtStay is a Deployment, or a whole namespace when Deployment is "", that
// stays in Sofia, with the reason.
type mtStay struct {
	Namespace  string `json:"namespace"`
	Deployment string `json:"deployment,omitempty"`
	Reason     string `json:"reason"`
}

// mtMovedSet is what moves. Moved is sorted by tier rank, then namespace,
// then Deployment, and holds the Authentik server with tier island.
type mtMovedSet struct {
	Moved []mtApp  `json:"moved"`
	Stays []mtStay `json:"stays"`
}

const (
	mtIslandNamespace    = "island"
	mtTwinLabel          = "island-twin"
	mtAppLabel           = "maintenance.viktorbarzin.me/app"
	mtManagedBy          = "homelab-maintenance"
	mtTwinSuffix         = "-twin"
	mtOpportunisticTaint = "node-role.viktorbarzin.me/opportunistic"
	mtStorageClass       = "local-path"
	mtRedisNamespace     = "redis"
	mtAuthentikNamespace = "authentik"
	mtAuthentikServer    = "goauthentik-server"
	mtFirstHostPort      = 18100
)

// mtPriorityClass is the Island services' class.
var mtPriorityClass = mtTierClass(mtTierIsland)

// mtClusterNames are the three in-cluster forms of a Service name.
func mtClusterNames(svc, ns string) []string {
	base := svc + "." + ns
	return []string{base, base + ".svc", base + ".svc.cluster.local"}
}

func mtClusterNamesOf(pairs ...[2]string) []string {
	var out []string
	for _, p := range pairs {
		out = append(out, mtClusterNames(p[0], p[1])...)
	}
	return out
}

// mtIslandPostgresNames are the shared Postgres names island-postgres
// answers, Authentik's pgbouncer among them.
var mtIslandPostgresNames = mtClusterNamesOf(
	[2]string{"pg-cluster-rw", "dbaas"},
	[2]string{"postgresql", "dbaas"},
	[2]string{"pgbouncer", mtAuthentikNamespace},
)

// mtIslandGarageNames are the Garage names island-garage answers.
var mtIslandGarageNames = mtClusterNames("garage", "garage")

// mtDBSizes returns each shared Postgres database's size in bytes, keyed by
// name. A database with no entry does not exist.
type mtDBSizes func(ctx context.Context) (map[string]int64, error)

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
	Set               []mtApp               `json:"set"`
	Pending           []string              `json:"pending,omitempty"`
	Apps              map[string]mtAppState `json:"apps"`
	ConnectorReplicas map[string]int32      `json:"connector_replicas"`
}

// mtAppState is one app's progress. Replicas holds the Sofia replicas
// start found once Recorded is true, 0 included (a Sablier-parked app goes
// back to 0). Sablier says start set sablier.enable=false on the Sofia
// Deployment, so end sets it back to true. Held are the Sofia Deployments
// of the namespace that stop with the app and do not move, with their
// replicas (mtHeldWith). go-island added Recorded, Sablier and Held.
type mtAppState struct {
	Reached  string           `json:"reached"`
	Replicas int32            `json:"replicas"`
	Recorded bool             `json:"recorded,omitempty"`
	Sablier  bool             `json:"sablier,omitempty"`
	Held     map[string]int32 `json:"held,omitempty"`
	CronJobs []string         `json:"cronjobs"`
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

// mtSource is everything the Twin generator reads for one Moved app.
// mtSourceFor builds it from the snapshot. IslandNames are the names the
// Twin's hostAliases point at the node: Postgres, Garage and every Redis
// Service form. SiblingNames are the bare name and the three forms of each
// same-namespace Service that selects a moved Deployment. DBSecrets maps a
// database role to the Secret its vault-database ExternalSecret syncs, with
// "-" and "_" in the role read as equal.
type mtSource struct {
	App          mtApp
	Deployment   appsv1.Deployment
	Services     []corev1.Service
	Secrets      map[string]corev1.Secret
	ConfigMaps   map[string]corev1.ConfigMap
	PVCs         map[string]corev1.PersistentVolumeClaim
	DBSecrets    map[string]string
	Namespaces   []string
	CronJobs     []string
	NodeIP       string
	NodeTaints   []corev1.Taint
	IslandNames  []string
	SiblingNames []string
}

// mtDatabase is one shared-Postgres database a Moved app uses. The role
// password is Secret[Key], or the password inside the URL held there when
// KeyHoldsURL.
type mtDatabase struct {
	Name, Owner, Secret, Key string
	KeyHoldsURL              bool
}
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
}
type mtBlocker struct{ App, Reason string }

// go-check owns the list, the snapshot, the moved-set walk, the database
// finder, the scan and check:
//   func parseMtList(raw []byte) (mtList, error)
//   func mtReadList(cwd, home string) (mtList, []byte, error)
//   func mtReadSnapshot(ctx context.Context, kube mtKubeReader, nodeName string) (mtSnapshot, error)
//   func mtComputeSet(ctx context.Context, env mtSetEnv) (mtMovedSet, error)
//   func mtSourceFor(snap mtSnapshot, list mtList, set mtMovedSet, app mtApp) mtSource
//   func mtFindDatabases(src mtSource) ([]mtDatabase, []string)
//   func mtFindBucketKeys(src mtSource) ([]mtBucketKey, []string)
//   func newMtDBSizes() mtDBSizes
//   func mtCheck(ctx context.Context, env mtCheckEnv) (mtCheckReport, error)
// go-island owns the Twin generator, the Island and the window verbs:
//   func mtBuildTwin(ctx context.Context, src mtSource, p mtPrecision) (mtTwin, []mtBlocker)
//     -- structural blockers only: memory, volume type, a target port no container declares
//   func mtIslandBlockers(p mtPrecision, apps []mtApp) []mtBlocker
//     -- what island-proxy cannot serve; check reports it and start refuses it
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
