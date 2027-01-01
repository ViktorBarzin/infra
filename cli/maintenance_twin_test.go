package main

import (
	"context"
	"reflect"
	"slices"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// Tests for mtBuildTwin. Each test name carries the spec 005 ID it covers.
// The sources come from the fake cluster's moved set (mtFixtureSource).

func mtBuild(t *testing.T, src mtSource) (mtTwin, []mtBlocker) {
	t.Helper()
	return mtBuildTwin(context.Background(), src, mtFixtureList(t).Precision)
}

func mtMustBuild(t *testing.T, ns string) (mtTwin, mtSource) {
	t.Helper()
	return mtMustBuildApp(t, ns, ns)
}

func mtMustBuildApp(t *testing.T, ns, deploy string) (mtTwin, mtSource) {
	t.Helper()
	src := mtFixtureSource(t, ns, deploy)
	tw, blockers := mtBuild(t, src)
	if len(blockers) != 0 {
		t.Fatalf("outcome.check-live: %s/%s blockers %+v", ns, deploy, blockers)
	}
	return tw, src
}

// mtHostPortOf is the hostPort the moved set gave a target port.
func mtHostPortOf(t *testing.T, a mtApp, target int32) int32 {
	t.Helper()
	for _, p := range a.Ports {
		if p.TargetPort == target {
			return p.HostPort
		}
	}
	t.Fatalf("%s has no port with target %d: %+v", a.key(), target, a.Ports)
	return 0
}

func mtWantBlocker(t *testing.T, blockers []mtBlocker, want string) {
	t.Helper()
	for _, b := range blockers {
		if strings.Contains(b.Reason, want) {
			return
		}
	}
	t.Fatalf("no blocker mentions %q; got %+v", want, blockers)
}

func TestMaintenance_outcomeCheckLive_bothAppsBuildWithoutBlockers(t *testing.T) {
	for _, ns := range []string{"vaultwarden", "tatkovagradina"} {
		tw, _ := mtMustBuild(t, ns)
		if tw.Deployment.Name != ns+"-twin" {
			t.Fatalf("twin name %q", tw.Deployment.Name)
		}
	}
}

func TestMaintenance_twinGenerated_keepsImageEnvAndInitContainers(t *testing.T) {
	tw, src := mtMustBuild(t, "tatkovagradina")
	orig, got := src.Deployment.Spec.Template.Spec, tw.Deployment.Spec.Template.Spec
	if len(got.Containers) != len(orig.Containers) || len(got.InitContainers) != 1 {
		t.Fatalf("containers %d init %d", len(got.Containers), len(got.InitContainers))
	}
	if got.Containers[0].Image != orig.Containers[0].Image || got.InitContainers[0].Image != orig.InitContainers[0].Image {
		t.Fatal("twin.generated: the image must not change")
	}
	if got.InitContainers[0].Name != "migrate" {
		t.Fatal("twin.generated: init container lost")
	}
	// twin.names: no env value is rewritten; only Secret names change.
	for i, e := range orig.Containers[0].Env {
		ge := got.Containers[0].Env[i]
		if ge.Name != e.Name || ge.Value != e.Value {
			t.Fatalf("twin.names: env %s changed from %q to %q", e.Name, e.Value, ge.Value)
		}
		if e.ValueFrom != nil && e.ValueFrom.SecretKeyRef != nil {
			if ge.ValueFrom.SecretKeyRef.Name != e.ValueFrom.SecretKeyRef.Name+mtTwinSuffix || ge.ValueFrom.SecretKeyRef.Key != e.ValueFrom.SecretKeyRef.Key {
				t.Fatalf("twin.secret-copies: env %s refers to %v", e.Name, ge.ValueFrom.SecretKeyRef)
			}
		}
	}
	if tw.Deployment.Namespace != "tatkovagradina" || tw.Deployment.Kind != "Deployment" || tw.Deployment.APIVersion != "apps/v1" {
		t.Fatalf("twin meta %s %s %s", tw.Deployment.Namespace, tw.Deployment.APIVersion, tw.Deployment.Kind)
	}
	// The source is not changed in place.
	if src.Deployment.Name != "tatkovagradina" || src.Deployment.Spec.Template.Spec.Containers[0].EnvFrom[0].SecretRef.Name != "tatkovagradina-secrets" {
		t.Fatal("mtBuildTwin changed its input")
	}
}

func TestMaintenance_twinLabels_keepsAppLabelsAndDropsAnnotations(t *testing.T) {
	tw, src := mtMustBuild(t, "tatkovagradina")
	d := tw.Deployment
	for k, v := range src.Deployment.Labels {
		if d.Labels[k] != v {
			t.Fatalf("twin.labels: label %s lost", k)
		}
	}
	for k, v := range src.Deployment.Spec.Template.Labels {
		if d.Spec.Template.Labels[k] != v {
			t.Fatalf("twin.labels: pod label %s lost; the Service must still select the twin", k)
		}
	}
	for _, labels := range []map[string]string{d.Labels, d.Spec.Template.Labels} {
		if labels[mtTwinLabel] != "true" || labels[mtAppLabel] != "tatkovagradina.tatkovagradina" {
			t.Fatalf("twin.labels: labels = %v", labels)
		}
	}
	if d.Spec.Selector.MatchLabels["app"] != "tatkovagradina" || d.Spec.Selector.MatchLabels[mtTwinLabel] != "true" {
		t.Fatalf("selector = %v", d.Spec.Selector.MatchLabels)
	}
	for _, ann := range []map[string]string{d.Annotations, d.Spec.Template.Annotations} {
		for k := range ann {
			if strings.Contains(k, "reloader.stakater.com/") || k == "dependency.kyverno.io/wait-for" || k == "deployment.kubernetes.io/revision" || k == "kubernetes.io/change-cause" {
				t.Fatalf("twin.labels: annotation %s kept", k)
			}
		}
	}
	if d.UID != "" || d.ResourceVersion != "" || d.Generation != 0 || len(d.ManagedFields) != 0 || !d.CreationTimestamp.IsZero() || d.Status.Replicas != 0 {
		t.Fatal("server fields kept")
	}
}

func TestMaintenance_twinLabels_dropsWaitForAndKeepsOtherAnnotations(t *testing.T) {
	src := mtFixtureSource(t, "vaultwarden", "vaultwarden")
	src.Deployment.Spec.Template.Annotations = map[string]string{"dependency.kyverno.io/wait-for": "x:5432", "keep.me/too": "yes"}
	src.Deployment.Annotations["keep.me"] = "yes"
	tw, _ := mtBuild(t, src)
	if tw.Deployment.Annotations["keep.me"] != "yes" || tw.Deployment.Spec.Template.Annotations["keep.me/too"] != "yes" {
		t.Fatalf("twin.labels: other annotations must stay: %v %v", tw.Deployment.Annotations, tw.Deployment.Spec.Template.Annotations)
	}
	if _, ok := tw.Deployment.Spec.Template.Annotations["dependency.kyverno.io/wait-for"]; ok {
		t.Fatal("twin.labels: wait-for kept")
	}
	if _, ok := tw.Deployment.Annotations["reloader.stakater.com/search"]; ok {
		t.Fatal("twin.labels: reloader kept")
	}
}

func TestMaintenance_twinPlacement_selectsPrecisionAndToleratesForever(t *testing.T) {
	src := mtFixtureSource(t, "vaultwarden", "vaultwarden")
	src.Deployment.Spec.Template.Spec.Affinity = &corev1.Affinity{}
	src.Deployment.Spec.Template.Spec.TopologySpreadConstraints = []corev1.TopologySpreadConstraint{{MaxSkew: 1}}
	src.Deployment.Spec.Template.Spec.NodeSelector = map[string]string{"zone": "pve"}
	tw, _ := mtBuild(t, src)
	s := tw.Deployment.Spec.Template.Spec
	if !reflect.DeepEqual(s.NodeSelector, map[string]string{"kubernetes.io/hostname": "dell-worker"}) {
		t.Fatalf("twin.placement: nodeSelector = %v", s.NodeSelector)
	}
	if s.Affinity != nil || len(s.TopologySpreadConstraints) != 0 {
		t.Fatal("twin.placement: affinity and spread must go")
	}
	want := map[string]bool{mtOpportunisticTaint: false, "node.kubernetes.io/unreachable": false, "node.kubernetes.io/not-ready": false}
	for _, tol := range s.Tolerations {
		if _, ok := want[tol.Key]; !ok {
			continue
		}
		want[tol.Key] = true
		if tol.Key != mtOpportunisticTaint {
			if tol.Operator != corev1.TolerationOpExists || tol.Effect != corev1.TaintEffectNoExecute || tol.TolerationSeconds != nil {
				t.Fatalf("twin.placement: %s toleration %+v, want Exists NoExecute with no time limit", tol.Key, tol)
			}
		} else if tol.Effect != corev1.TaintEffectNoSchedule || tol.Value != "true" {
			t.Fatalf("twin.placement: taint toleration %+v", tol)
		}
	}
	for k, ok := range want {
		if !ok {
			t.Fatalf("twin.placement: no toleration for %s", k)
		}
	}
	if *tw.Deployment.Spec.Replicas != 1 || tw.Deployment.Spec.Strategy.Type != "Recreate" || tw.Deployment.Spec.Strategy.RollingUpdate != nil {
		t.Fatal("a hostPort twin runs one replica with Recreate")
	}
}

func TestMaintenance_twinNames_dnsNoneAndHostAliases(t *testing.T) {
	tw, _ := mtMustBuild(t, "tatkovagradina")
	s := tw.Deployment.Spec.Template.Spec
	if s.DNSPolicy != corev1.DNSNone || s.DNSConfig == nil || !reflect.DeepEqual(s.DNSConfig.Nameservers, []string{"1.1.1.1", "8.8.8.8"}) {
		t.Fatalf("twin.names: dns %v %+v", s.DNSPolicy, s.DNSConfig)
	}
	if len(s.DNSConfig.Options) != 1 || s.DNSConfig.Options[0].Name != "ndots" || *s.DNSConfig.Options[0].Value != "1" {
		t.Fatalf("twin.names: options %+v", s.DNSConfig.Options)
	}
}

// twin.names: one hostAlias at the node IP holds the Island names (Postgres
// with Authentik's pgbouncer, Garage, every Redis Service) and each moved
// sibling's Service names, sorted, once each. No env value changes.
func TestMaintenance_TwinNames_IslandAndSiblingAliases(t *testing.T) {
	tw, src := mtMustBuildApp(t, "orders", "api")
	s := tw.Deployment.Spec.Template.Spec
	if len(s.HostAliases) != 1 || s.HostAliases[0].IP != src.NodeIP {
		t.Fatalf("hostAliases %+v", s.HostAliases)
	}
	names := s.HostAliases[0].Hostnames
	for _, want := range []string{
		"pg-cluster-rw.dbaas.svc.cluster.local", "postgresql.dbaas", "pgbouncer.authentik", "pgbouncer.authentik.svc.cluster.local",
		"garage.garage.svc.cluster.local", "redis-master.redis", "redis-master.redis.svc.cluster.local", "redis-v2-headless.redis.svc",
		"api", "api.orders", "api.orders.svc", "api.orders.svc.cluster.local", "cache", "cache.orders.svc.cluster.local",
	} {
		if !slices.Contains(names, want) {
			t.Errorf("twin.names: hostAliases lack %s: %v", want, names)
		}
	}
	if !slices.IsSorted(names) || len(slices.Compact(slices.Clone(names))) != len(names) {
		t.Errorf("twin.names: names not sorted once each: %v", names)
	}
	if !reflect.DeepEqual(tw.Deployment.Spec.Template.Spec.Containers[0].Env, mtRenamedEnv(src.Deployment.Spec.Template.Spec.Containers[0].Env)) {
		t.Error("twin.names: an env value changed")
	}
}

// mtRenamedEnv is env with each Secret reference pointed at its copy.
func mtRenamedEnv(env []corev1.EnvVar) []corev1.EnvVar {
	var out []corev1.EnvVar
	for _, e := range env {
		e = *e.DeepCopy()
		if e.ValueFrom != nil && e.ValueFrom.SecretKeyRef != nil {
			e.ValueFrom.SecretKeyRef.Name += mtTwinSuffix
		}
		out = append(out, e)
	}
	return out
}

// twin.class-from-group: a Twin carries no priority of its own, even when
// the source Deployment names a class, so Kyverno gives it its namespace's
// restart-group class and its reject rule does not refuse the pod.
func TestMaintenance_TwinClassFromGroup_NoOwnClass(t *testing.T) {
	src := mtFixtureSource(t, "orders", "api")
	src.Deployment.Spec.Template.Spec.PriorityClassName = "critical"
	p := int32(5)
	src.Deployment.Spec.Template.Spec.Priority = &p
	never := corev1.PreemptNever
	src.Deployment.Spec.Template.Spec.PreemptionPolicy = &never
	tw, _ := mtBuild(t, src)
	s := tw.Deployment.Spec.Template.Spec
	if s.PriorityClassName != "" || s.Priority != nil || s.PreemptionPolicy != nil {
		t.Errorf("class %q priority %v policy %v", s.PriorityClassName, s.Priority, s.PreemptionPolicy)
	}
}

// move.sibling-names: each container port a Service targets gets the
// hostPort the set assigned, once, however many Service ports share it.
// Authentik's server is the case: two Services, four Service ports, two
// container ports; its metrics port gets none.
func TestMaintenance_MoveSiblingNames_HostPortPerContainerPort(t *testing.T) {
	tw, src := mtMustBuildApp(t, "authentik", "goauthentik-server")
	got := map[int32]int32{}
	for _, cp := range tw.Deployment.Spec.Template.Spec.Containers[0].Ports {
		if _, dup := got[cp.ContainerPort]; dup {
			t.Fatalf("container port %d listed twice", cp.ContainerPort)
		}
		got[cp.ContainerPort] = cp.HostPort
	}
	want := map[int32]int32{9000: mtHostPortOf(t, src.App, 9000), 9443: mtHostPortOf(t, src.App, 9443), 9300: 0}
	if !reflect.DeepEqual(got, want) || want[9000] == 0 || want[9443] == want[9000] {
		t.Fatalf("hostPorts %v, want %v", got, want)
	}

	// A numeric target no container declares is declared on the only
	// container; with two containers it has nowhere to go.
	src = mtFixtureSource(t, "orders", "api")
	src.Deployment.Spec.Template.Spec.Containers[0].Ports = nil
	src.Services[0].Spec.Ports[0].TargetPort = intstr.FromInt32(8080)
	tw, blockers := mtBuild(t, src)
	if len(blockers) != 0 || len(tw.Deployment.Spec.Template.Spec.Containers[0].Ports) != 1 || tw.Deployment.Spec.Template.Spec.Containers[0].Ports[0].HostPort != mtHostPortOf(t, src.App, 8080) {
		t.Fatalf("one container: ports %+v blockers %v", tw.Deployment.Spec.Template.Spec.Containers[0].Ports, blockers)
	}
	src.Deployment.Spec.Template.Spec.Containers = append(src.Deployment.Spec.Template.Spec.Containers, *src.Deployment.Spec.Template.Spec.Containers[0].DeepCopy())
	src.Deployment.Spec.Template.Spec.Containers[1].Name = "sidecar"
	_, blockers = mtBuild(t, src)
	mtWantBlocker(t, blockers, "targets container port 8080, which none of the 2 containers declares")
}

// twin.labels: Sablier's labels leave the Twin Deployment, or Sablier would
// scale it to 0 while the API is up; the pod template keeps its labels.
func TestMaintenance_TwinLabels_DropsSablierFromDeploymentOnly(t *testing.T) {
	src := mtFixtureSource(t, "orders", "api")
	src.Deployment.Labels = map[string]string{"app": "api", "sablier.enable": "true", "sablier.group": "orders", "sablier.ready-after": "5s"}
	src.Deployment.Spec.Template.Labels["sablier.group"] = "orders"
	tw, _ := mtBuild(t, src)
	for k := range tw.Deployment.Labels {
		if strings.HasPrefix(k, "sablier.") {
			t.Errorf("Twin Deployment keeps label %s", k)
		}
	}
	if tw.Deployment.Labels["app"] != "api" || tw.Deployment.Spec.Template.Labels["sablier.group"] != "orders" {
		t.Errorf("labels %v / pod %v", tw.Deployment.Labels, tw.Deployment.Spec.Template.Labels)
	}
	if src.Deployment.Labels["sablier.enable"] != "true" {
		t.Error("the source changed")
	}
}

func TestMaintenance_twinSecretCopies_copiesEverySecretAndRenamesRefs(t *testing.T) {
	tw, src := mtMustBuild(t, "tatkovagradina")
	if len(tw.SecretCopies) != len(src.Secrets) {
		t.Fatalf("twin.secret-copies: %d copies for %d secrets", len(tw.SecretCopies), len(src.Secrets))
	}
	for _, c := range tw.SecretCopies {
		orig, ok := src.Secrets[strings.TrimSuffix(c.Name, mtTwinSuffix)]
		if !ok || !strings.HasSuffix(c.Name, mtTwinSuffix) {
			t.Fatalf("twin.secret-copies: copy %s has no source", c.Name)
		}
		if c.Type != orig.Type || !reflect.DeepEqual(c.Data, orig.Data) || c.Namespace != orig.Namespace {
			t.Fatalf("twin.secret-copies: %s differs from its source", c.Name)
		}
		if len(c.OwnerReferences) != 0 || len(c.Annotations) != 0 {
			t.Fatalf("twin.secret-copies: %s keeps owner refs or annotations", c.Name)
		}
		if c.Labels[mtTwinLabel] != "true" || c.Labels[mtAppLabel] != "tatkovagradina.tatkovagradina" || c.Labels["app.kubernetes.io/managed-by"] != mtManagedBy {
			t.Fatalf("twin.secret-copies: labels %v", c.Labels)
		}
		if c.Kind != "Secret" || c.APIVersion != "v1" {
			t.Fatal("copy needs its type meta for apply")
		}
	}
	s := tw.Deployment.Spec.Template.Spec
	for _, ef := range s.Containers[0].EnvFrom {
		if !strings.HasSuffix(ef.SecretRef.Name, mtTwinSuffix) {
			t.Fatalf("twin.secret-copies: envFrom %s", ef.SecretRef.Name)
		}
	}
	if s.Volumes[0].Secret.SecretName != "tatkovagradina-db-creds-twin" {
		t.Fatalf("twin.secret-copies: volume %s", s.Volumes[0].Secret.SecretName)
	}
	if s.ImagePullSecrets[0].Name != "ghcr-credentials-twin" {
		t.Fatalf("twin.secret-copies: pull secret %s", s.ImagePullSecrets[0].Name)
	}
	// Changing a copy must not change the source.
	tw.SecretCopies[0].Data["x"] = []byte("y")
	for _, orig := range src.Secrets {
		if _, ok := orig.Data["x"]; ok {
			t.Fatal("copy shares its data map with the source")
		}
	}
}

func TestMaintenance_twinGenerated_pvcCopiesAndHostPort(t *testing.T) {
	tw, _ := mtMustBuild(t, "vaultwarden")
	if len(tw.PVCCopies) != 1 {
		t.Fatalf("pvc copies %d", len(tw.PVCCopies))
	}
	p := tw.PVCCopies[0]
	if p.Name != "vaultwarden-data-encrypted-twin" || *p.Spec.StorageClassName != mtStorageClass ||
		!reflect.DeepEqual(p.Spec.AccessModes, []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce}) ||
		p.Spec.Resources.Requests.Storage().Cmp(resource.MustParse("1Gi")) != 0 || p.Kind != "PersistentVolumeClaim" {
		t.Fatalf("pvc copy %+v", p)
	}
	if p.Labels[mtTwinLabel] != "true" {
		t.Fatal("pvc copy labels")
	}
	s := tw.Deployment.Spec.Template.Spec
	if s.Volumes[0].PersistentVolumeClaim.ClaimName != "vaultwarden-data-encrypted-twin" {
		t.Fatalf("volume claim %s", s.Volumes[0].PersistentVolumeClaim.ClaimName)
	}
	if hp := mtHostPortOf(t, tw.App, s.Containers[0].Ports[0].ContainerPort); hp == 0 || s.Containers[0].Ports[0].HostPort != hp {
		t.Fatalf("host port %d, want %d", s.Containers[0].Ports[0].HostPort, hp)
	}
	if pb, _ := mtMustBuild(t, "plotting-book"); !reflect.DeepEqual(pb.CronJobs, []string{"plotting-book-backup"}) {
		t.Fatalf("cronjobs %v", pb.CronJobs)
	}
	// Memory requests equal limits.
	r := s.Containers[0].Resources
	if r.Requests.Memory().Cmp(*r.Limits.Memory()) != 0 || r.Limits.Memory().Cmp(resource.MustParse("512Mi")) != 0 {
		t.Fatalf("memory %v / %v", r.Requests.Memory(), r.Limits.Memory())
	}
}

// twin.netpol-island: the NetworkPolicy admits the node IP, namespace
// traefik and the Twins of its namespace, on every port with a hostPort.
func TestMaintenance_TwinNetpolIsland_EveryPortAndSameNsTwins(t *testing.T) {
	tw, src := mtMustBuildApp(t, "authentik", "goauthentik-server")
	np := tw.NetworkPolicy
	if np.Name != "goauthentik-server-island-twin" || np.Namespace != "authentik" || np.Kind != "NetworkPolicy" {
		t.Fatalf("twin.netpol-island: %s/%s %s", np.Namespace, np.Name, np.Kind)
	}
	if np.Spec.PodSelector.MatchLabels["app.kubernetes.io/component"] != "server" || np.Spec.PodSelector.MatchLabels[mtTwinLabel] != "true" {
		t.Fatalf("twin.netpol-island: selector %v", np.Spec.PodSelector.MatchLabels)
	}
	if len(np.Spec.Ingress) != 1 || len(np.Spec.Ingress[0].From) != 3 {
		t.Fatalf("twin.netpol-island: rules %+v", np.Spec.Ingress)
	}
	from := np.Spec.Ingress[0].From
	if from[0].IPBlock == nil || from[0].IPBlock.CIDR != src.NodeIP+"/32" {
		t.Fatalf("twin.netpol-island: ipBlock %+v", from[0].IPBlock)
	}
	if from[1].NamespaceSelector == nil || from[1].NamespaceSelector.MatchLabels["kubernetes.io/metadata.name"] != "traefik" {
		t.Fatalf("twin.netpol-island: namespace selector %+v", from[1].NamespaceSelector)
	}
	if from[2].PodSelector == nil || from[2].NamespaceSelector != nil || !reflect.DeepEqual(from[2].PodSelector.MatchLabels, map[string]string{mtTwinLabel: "true"}) {
		t.Fatalf("twin.netpol-island: same-namespace Twins %+v", from[2])
	}
	var ports []int
	for _, p := range np.Spec.Ingress[0].Ports {
		if *p.Protocol != corev1.ProtocolTCP {
			t.Fatalf("protocol %v", *p.Protocol)
		}
		ports = append(ports, p.Port.IntValue())
	}
	if !reflect.DeepEqual(ports, []int{9000, 9443}) {
		t.Fatalf("twin.netpol-island: ports %v", ports)
	}
}

// twin.netpol-island: a Twin no Service selects takes no traffic, so it
// gets no NetworkPolicy, and the twin step skips it.
func TestMaintenance_TwinNetpolIsland_NoServiceNoPolicy(t *testing.T) {
	tw, _ := mtMustBuildApp(t, "orders", "mailer")
	if tw.NetworkPolicy.Name != "" || len(tw.NetworkPolicy.Spec.Ingress) != 0 {
		t.Fatalf("a worker got a NetworkPolicy: %+v", tw.NetworkPolicy)
	}
}

func TestMaintenance_twinGenerated_databasesAndBucketKeys(t *testing.T) {
	tw, _ := mtMustBuild(t, "tatkovagradina")
	if len(tw.Databases) != 1 || tw.Databases[0].Name != "tatkovagradina" || tw.Databases[0].Owner != "tatkovagradina" || tw.Databases[0].Secret == "" || tw.Databases[0].Key == "" {
		t.Fatalf("databases %+v", tw.Databases)
	}
	if len(tw.BucketKeys) != 1 {
		t.Fatalf("bucket keys %+v", tw.BucketKeys)
	}
	k := tw.BucketKeys[0]
	if k.Secret != "tatkovagradina-bucket" || k.IDKey != "S3_ACCESS_KEY_ID" || k.SecretKey != "S3_SECRET_ACCESS_KEY" || !strings.HasPrefix(k.AccessKeyID, "GK") {
		t.Fatalf("bucket key %+v", k)
	}
	vw, _ := mtMustBuild(t, "vaultwarden")
	if len(vw.Databases) != 0 || len(vw.BucketKeys) != 0 {
		t.Fatal("vaultwarden keeps its data in its PVC")
	}
}

// The Twin's structural blockers: volumes the Island cannot copy and a
// container with no memory size. The move rules are the walk's.
func TestMaintenance_moveRules_twinBlockers(t *testing.T) {
	cases := []struct {
		name string
		edit func(*mtSource)
		want string
	}{
		{"pvc over 1Gi", func(s *mtSource) {
			p := s.PVCs["vaultwarden-data-encrypted"]
			p.Spec.Resources.Requests[corev1.ResourceStorage] = resource.MustParse("2Gi")
			s.PVCs["vaultwarden-data-encrypted"] = p
		}, "over 1Gi"},
		{"nfs pvc", func(s *mtSource) {
			p := s.PVCs["vaultwarden-data-encrypted"]
			sc := "nfs-pve"
			p.Spec.StorageClassName = &sc
			s.PVCs["vaultwarden-data-encrypted"] = p
		}, "NFS"},
		{"nfs volume", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Volumes = append(s.Deployment.Spec.Template.Spec.Volumes, corev1.Volume{Name: "media", VolumeSource: corev1.VolumeSource{NFS: &corev1.NFSVolumeSource{Server: "x", Path: "/"}}})
		}, "media"},
		{"hostPath volume", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Volumes = append(s.Deployment.Spec.Template.Spec.Volumes, corev1.Volume{Name: "hp", VolumeSource: corev1.VolumeSource{HostPath: &corev1.HostPathVolumeSource{Path: "/x"}}})
		}, "hp"},
		{"no memory size", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Containers[0].Resources = corev1.ResourceRequirements{}
		}, "memory"},
		{"gpu", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Containers[0].Resources.Limits["nvidia.com/gpu"] = resource.MustParse("1")
		}, "nvidia.com/gpu"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			src := mtFixtureSource(t, "vaultwarden", "vaultwarden")
			c.edit(&src)
			_, blockers := mtBuild(t, src)
			mtWantBlocker(t, blockers, c.want)
			for _, b := range blockers {
				if b.App != "vaultwarden/vaultwarden" {
					t.Fatalf("blocker app %q", b.App)
				}
			}
		})
	}
}

func TestMaintenance_twinGenerated_memoryLimitFromRequest(t *testing.T) {
	src := mtFixtureSource(t, "vaultwarden", "vaultwarden")
	src.Deployment.Spec.Template.Spec.Containers[0].Resources = corev1.ResourceRequirements{
		Requests: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("300Mi")},
	}
	tw, blockers := mtBuild(t, src)
	if len(blockers) != 0 {
		t.Fatal(blockers)
	}
	r := tw.Deployment.Spec.Template.Spec.Containers[0].Resources
	if r.Limits.Memory().Cmp(resource.MustParse("300Mi")) != 0 || r.Requests.Memory().Cmp(resource.MustParse("300Mi")) != 0 {
		t.Fatalf("memory %v / %v", r.Requests.Memory(), r.Limits.Memory())
	}
}

func TestMaintenance_twinGenerated_yamlHasNoServerFields(t *testing.T) {
	tw, _ := mtMustBuild(t, "vaultwarden")
	out, err := mtYAML(tw.Deployment)
	if err != nil {
		t.Fatal(err)
	}
	s := string(out)
	for _, bad := range []string{"uid:", "resourceVersion:", "managedFields:", "reloader.stakater.com"} {
		if strings.Contains(s, bad) {
			t.Fatalf("twin YAML holds %q:\n%s", bad, s)
		}
	}
	if !strings.Contains(s, "kind: Deployment") || !strings.Contains(s, "name: vaultwarden-twin") {
		t.Fatalf("twin YAML:\n%s", s)
	}
}

// twin.no-loop: the Twin leaves out the Loop (ADR-0069): the `loop`
// container, its `loop-install` init container and the volumes only they
// mount. vaultwarden's Loop mounts the NFS backup PVC and a script
// ConfigMap; neither keeps the app in Sofia, and the Twin has neither. The
// Sofia pod stops at window start, so its Loop stops with it.
func TestMaintenance_TwinNoLoop_DropsLoopContainerAndItsVolumes(t *testing.T) {
	set := mtFixtureSet(t)
	mtMovedApp(t, set, "vaultwarden/vaultwarden")
	tw, src := mtMustBuild(t, "vaultwarden")
	s := tw.Deployment.Spec.Template.Spec
	var names []string
	for _, c := range append(append([]corev1.Container(nil), s.InitContainers...), s.Containers...) {
		names = append(names, c.Name)
	}
	if strings.Join(names, ",") != "vaultwarden" {
		t.Fatalf("twin.no-loop: containers %v, want vaultwarden only", names)
	}
	var vols []string
	for _, v := range s.Volumes {
		vols = append(vols, v.Name)
	}
	if strings.Join(vols, ",") != "data" {
		t.Fatalf("twin.no-loop: volumes %v, want data only", vols)
	}
	if len(tw.PVCCopies) != 1 || tw.PVCCopies[0].Name != "vaultwarden-data-encrypted-twin" {
		t.Fatalf("twin.no-loop: PVC copies %+v", tw.PVCCopies)
	}
	if len(src.PVCs) != 1 || len(tw.CronJobs) != 0 {
		t.Fatalf("twin.no-loop: source PVCs %v, CronJobs %v", src.PVCs, tw.CronJobs)
	}
}
