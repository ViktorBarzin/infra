package main

// The shared contract of `homelab maintenance` (spec 005, ADR-0053,
// ADR-0055). go-check owns this file.

import (
	"context"
	"errors"
	"io"
	"net"
	"sort"
	"strings"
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
	Node       string `yaml:"node"`
	NodeIP     string `yaml:"node_ip"`
	SSH        string `yaml:"ssh"`
	HAURL      string `yaml:"ha_url"`
	HAInstance string `yaml:"ha_instance"`
	PlugEntity string `yaml:"plug_entity"`
	// AgentUser is the local account the Precision's T3 server runs as;
	// window endings and `homelab precision off` leave the Precision on
	// while one of its turns runs. Empty means no T3 runs there.
	AgentUser string `yaml:"agent_user"`
	// T3URL is that T3 server, which `homelab precision on` waits for.
	T3URL         string   `yaml:"t3_url"`
	Resolvers     []string `yaml:"resolvers"`
	SofiaTraefik  string   `yaml:"sofia_traefik"`
	UnlistedProbe string   `yaml:"unlisted_probe"`
	// SofiaNetworks are the CIDRs drill outage cuts the Precision off from
	// (drill.outage), less the Precision's own Calico blocks.
	SofiaNetworks []string `yaml:"sofia_networks"`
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
	Namespace  string `json:"namespace"`
	Deployment string `json:"deployment"`
	// Group is the restart group of the app's namespace (ADR-0066). check
	// and start sort the moved set by it. The state does not keep it; a
	// state saved with the old "tier" field still reads.
	Group       rsGroup   `json:"-"`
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
	// DBOwner is the key of the owner of the app's Database group
	// (db.group), the owner's own key on the owner, and "" when the app
	// shares no database with another Deployment.
	DBOwner string `json:"db_owner,omitempty"`
	// Stops, on a group's owner only, are the group's other Deployments as
	// "<ns>/<name>", sorted: its other Moved apps and its Stopped writers
	// (move.stopped-writer). The owner's sablier-off, suspend-cronjobs and
	// scale-down cover them, and its cleanup-app starts them again.
	Stops []string `json:"stops,omitempty"`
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

// dbMember says the app belongs to a Database group it does not own: the
// owner stops, copies, restores and starts the group (db.group).
func (a mtApp) dbMember() bool { return a.DBOwner != "" && a.DBOwner != a.key() }

// groupKey is the key of the app's Database group: its owner's key, or
// its own for an app in no group.
func (a mtApp) groupKey() string {
	if a.DBOwner != "" {
		return a.DBOwner
	}
	return a.key()
}

// mtMovedSet is what moves. Moved is sorted by the namespace's restart
// group (group 1 first, no group last), then namespace, then Deployment.
// Groups are the Database groups with more than one Deployment.
type mtMovedSet struct {
	Moved  []mtApp     `json:"moved"`
	Stays  []mtStay    `json:"stays"`
	Groups []mtDBGroup `json:"groups,omitempty"`
	// Suspended are the CronJobs that write a moved database and that
	// start suspends only because they belong to a Moved app.
	Suspended []mtSuspendedWriter `json:"suspended,omitempty"`
}

// mtSuspendedWriter is a CronJob "<ns>/<name>" that writes the moved
// Databases, which start suspends because it belongs to the Moved apps
// Owners. A Drill batch that moves none of the Owners leaves it running
// (mtDrillIslandFit).
type mtSuspendedWriter struct {
	CronJob   string   `json:"cronjob"`
	Owners    []string `json:"owners"`
	Databases []string `json:"databases"`
}

// mtDBGroup is one Database group (db.group): the databases its moved
// Deployments use, its Moved apps in start order with the owner first, and
// its Stopped writers.
type mtDBGroup struct {
	Databases []string          `json:"databases"`
	Owner     string            `json:"owner"`
	Members   []string          `json:"members"`
	Writers   []mtStoppedWriter `json:"writers,omitempty"`
}

// mtStoppedWriter is a staying Deployment "<ns>/<name>" and the group's
// databases it uses (move.stopped-writer).
type mtStoppedWriter struct {
	Deployment string   `json:"deployment"`
	Databases  []string `json:"databases"`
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
	// Drill is set while the window is a Drill batch (drill.verb). The
	// deploy gate reads drill.batch and drill.namespaces
	// (gate.drill-scoped); a window without it is a real one.
	Drill *mtDrill `json:"drill,omitempty"`
}

// mtDrill is an open Drill batch. Namespaces are the namespaces it moves
// or stops, sorted. Baseline is each probed host's status class when the
// batch opened (0: no answer), Protected the hosts of Protected apps, and
// Failed what went wrong so far; the verb that closes the batch records
// them in secret/maintenance-drills (drill.pass).
type mtDrill struct {
	Batch      string         `json:"batch"`
	Namespaces []string       `json:"namespaces"`
	Baseline   map[string]int `json:"baseline,omitempty"`
	Protected  []string       `json:"protected,omitempty"`
	Failed     []string       `json:"failed,omitempty"`
	// Skipped are the apps a trial did not try: those that sat it out and
	// those whose trial Twin stayed Pending.
	Skipped []string `json:"skipped,omitempty"`
	// Degraded are the hosts that answered 5xx while their apps lacked an
	// Absent service of their namespace, as "<host>: needs <names>"
	// (gate.absent-degraded).
	Degraded []string `json:"degraded,omitempty"`
	// StepError is the step error of the last app or nice-to-have run; a
	// run that completes the steps clears it, and the close records one
	// that is left.
	StepError string `json:"step_error,omitempty"`
	// Args are the namespaces `drill app` named, so a second run of the
	// same command resumes the batch. CutAt is when drill outage armed the
	// cut; outage-hold waits for its timer from then.
	Args  []string   `json:"args,omitempty"`
	CutAt *time.Time `json:"cut_at,omitempty"`
}

// mtAppState is one app's progress. Replicas holds the Sofia replicas
// start found once Recorded is true, 0 included (a Sablier-parked app goes
// back to 0). Sablier says start set sablier.enable=false on the Sofia
// Deployment, so end sets it back to true.
//
// On a Database group's owner, Stopped holds the replicas of each
// Deployment of mtApp.Stops, recorded once, and StoppedSablier the ones
// whose sablier.enable the owner turned off. Their keys are
// "<ns>/<name>"; a key with no "/" names a Deployment of the app's own
// namespace, as a state saved before 2027-01-01 named the Authentik worker
// (JSON "held"). CronJobs are names in the app's namespace or
// "<ns>/<name>" in another. A member's state records none of these.
type mtAppState struct {
	Reached        string           `json:"reached"`
	Replicas       int32            `json:"replicas"`
	Recorded       bool             `json:"recorded,omitempty"`
	Sablier        bool             `json:"sablier,omitempty"`
	Stopped        map[string]int32 `json:"held,omitempty"`
	StoppedSablier []string         `json:"stopped_sablier,omitempty"`
	CronJobs       []string         `json:"cronjobs"`
}

// mtRefIn splits a "<ns>/<name>" reference, or a bare name in ns.
func mtRefIn(ns, ref string) (string, string) {
	if n, name, ok := strings.Cut(ref, "/"); ok {
		return n, name
	}
	return ns, ref
}

// mtRefFrom is the reference mtRefIn reads back: the bare name when ns is
// the app's own namespace.
func mtRefFrom(appNS, ns, name string) string {
	if ns == appNS {
		return name
	}
	return ns + "/" + name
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
	// ClearVault writes active=false and leaves Workers KV alone: the
	// close of a window whose marker is Vault alone (drill.no-edge).
	ClearVault(ctx context.Context) error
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
		{Path: []string{"maintenance"}, Tier: TierRead, Summary: "Maintenance window verbs: check|start|end|abort|drill|purge (run `homelab maintenance` for help)", Run: maintenanceHelp},
		{Path: []string{"maintenance", "check"}, Tier: TierRead, Summary: "build each Twin from the live cluster without creating it and list what blocks a window; changes nothing", Run: maintenanceCheckMain},
		{Path: []string{"maintenance", "start"}, Tier: TierWrite, Summary: "open a Maintenance window: marker, wake the Precision, Island, Twins, tunnels; ends with 'R730 safe to shut down'", Run: maintenanceStartMain},
		{Path: []string{"maintenance", "end"}, Tier: TierWrite, Summary: "close the window or a drill app|nice-to-have batch: Sofia connectors back, data restored and checked, marker cleared, Precision off; records a batch's result", Run: maintenanceEndMain},
		{Path: []string{"maintenance", "abort"}, Tier: TierWrite, Summary: "undo a started window or close any Drill batch: undo apps before their copy, run end for the rest", Run: maintenanceAbortMain},
		{Path: []string{"maintenance", "drill"}, Tier: TierWrite, Summary: "run one Drill batch: trial|app <namespace>...|nice-to-have|outage, each only after the one before it passed", Run: maintenanceDrillMain},
		{Path: []string{"maintenance", "purge"}, Tier: TierWrite, Summary: "delete Island data on the Precision and the _prewindow databases; refuses while a window is open", Run: maintenancePurgeMain},
	}
}
