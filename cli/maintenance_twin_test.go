package main

import (
	"context"
	"reflect"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
)

// Tests for mtBuildTwin. Each test name carries the spec 005 ID it covers.

func mtLoadFixtureSource(t *testing.T, ns string) (mtSource, mtList) {
	t.Helper()
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), mtFixtureKube(t), l, mtFixtureApp(t, l, ns))
	if err != nil {
		t.Fatal(err)
	}
	return src, l
}

func mtBuild(t *testing.T, src mtSource, l mtList) (mtTwin, []mtBlocker) {
	t.Helper()
	return mtBuildTwin(context.Background(), src, l.Precision, publicResolver().resolve)
}

func mtMustBuild(t *testing.T, ns string) (mtTwin, mtSource) {
	t.Helper()
	src, l := mtLoadFixtureSource(t, ns)
	tw, blockers := mtBuild(t, src, l)
	if len(blockers) != 0 {
		t.Fatalf("outcome.check-live: %s blockers %+v", ns, blockers)
	}
	return tw, src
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
	src, l := mtLoadFixtureSource(t, "vaultwarden")
	src.Deployment.Spec.Template.Annotations = map[string]string{"dependency.kyverno.io/wait-for": "x:5432", "keep.me/too": "yes"}
	src.Deployment.Annotations["keep.me"] = "yes"
	tw, _ := mtBuild(t, src, l)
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
	src, l := mtLoadFixtureSource(t, "vaultwarden")
	src.Deployment.Spec.Template.Spec.Affinity = &corev1.Affinity{}
	src.Deployment.Spec.Template.Spec.TopologySpreadConstraints = []corev1.TopologySpreadConstraint{{MaxSkew: 1}}
	src.Deployment.Spec.Template.Spec.NodeSelector = map[string]string{"zone": "pve"}
	tw, _ := mtBuild(t, src, l)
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
	if s.PriorityClassName != mtPriorityClass || s.Priority != nil {
		t.Fatalf("priority class %q", s.PriorityClassName)
	}
}

func TestMaintenance_twinNames_dnsNoneAndHostAliases(t *testing.T) {
	tw, src := mtMustBuild(t, "tatkovagradina")
	s := tw.Deployment.Spec.Template.Spec
	if s.DNSPolicy != corev1.DNSNone || s.DNSConfig == nil || !reflect.DeepEqual(s.DNSConfig.Nameservers, []string{"1.1.1.1", "8.8.8.8"}) {
		t.Fatalf("twin.names: dns %v %+v", s.DNSPolicy, s.DNSConfig)
	}
	if len(s.DNSConfig.Options) != 1 || s.DNSConfig.Options[0].Name != "ndots" || *s.DNSConfig.Options[0].Value != "1" {
		t.Fatalf("twin.names: options %+v", s.DNSConfig.Options)
	}
	if len(s.HostAliases) != 1 || s.HostAliases[0].IP != src.NodeIP || !reflect.DeepEqual(s.HostAliases[0].Hostnames, mtDataNames) {
		t.Fatalf("twin.names: hostAliases %+v", s.HostAliases)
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
	if tw.AppPort != 80 || s.Containers[0].Ports[0].HostPort != 18081 {
		t.Fatalf("app port %d host port %d", tw.AppPort, s.Containers[0].Ports[0].HostPort)
	}
	if !reflect.DeepEqual(tw.CronJobs, []string{"vaultwarden-backup", "vaultwarden-integrity-check"}) {
		t.Fatalf("cronjobs %v", tw.CronJobs)
	}
	// Memory requests equal limits.
	r := s.Containers[0].Resources
	if r.Requests.Memory().Cmp(*r.Limits.Memory()) != 0 || r.Limits.Memory().Cmp(resource.MustParse("512Mi")) != 0 {
		t.Fatalf("memory %v / %v", r.Requests.Memory(), r.Limits.Memory())
	}
}

func TestMaintenance_twinNetpol_admitsNodeAndTraefikOnAppPort(t *testing.T) {
	tw, src := mtMustBuild(t, "tatkovagradina")
	np := tw.NetworkPolicy
	if np.Name != "tatkovagradina-island-twin" || np.Namespace != "tatkovagradina" || np.Kind != "NetworkPolicy" {
		t.Fatalf("twin.netpol: %s/%s %s", np.Namespace, np.Name, np.Kind)
	}
	if np.Spec.PodSelector.MatchLabels["app"] != "tatkovagradina" || np.Spec.PodSelector.MatchLabels[mtTwinLabel] != "true" {
		t.Fatalf("twin.netpol: selector %v", np.Spec.PodSelector.MatchLabels)
	}
	if len(np.Spec.Ingress) != 1 || len(np.Spec.Ingress[0].From) != 2 || len(np.Spec.Ingress[0].Ports) != 1 {
		t.Fatalf("twin.netpol: rules %+v", np.Spec.Ingress)
	}
	from := np.Spec.Ingress[0].From
	if from[0].IPBlock == nil || from[0].IPBlock.CIDR != src.NodeIP+"/32" {
		t.Fatalf("twin.netpol: ipBlock %+v", from[0].IPBlock)
	}
	if from[1].NamespaceSelector == nil || from[1].NamespaceSelector.MatchLabels["kubernetes.io/metadata.name"] != "traefik" {
		t.Fatalf("twin.netpol: namespace selector %+v", from[1].NamespaceSelector)
	}
	port := np.Spec.Ingress[0].Ports[0]
	if port.Port.IntValue() != 3000 || *port.Protocol != corev1.ProtocolTCP || tw.AppPort != 3000 {
		t.Fatalf("twin.netpol: port %v", port)
	}
	if tw.Deployment.Spec.Template.Spec.Containers[0].Ports[0].HostPort != 18082 || tw.Deployment.Spec.Template.Spec.Containers[0].Ports[1].HostPort != 0 {
		t.Fatal("hostPort goes on the app port only")
	}
}

func TestMaintenance_twinGenerated_databasesAndBucketKeys(t *testing.T) {
	tw, _ := mtMustBuild(t, "tatkovagradina")
	if !reflect.DeepEqual(tw.Databases, []mtDatabase{{Name: "tatkovagradina", Owner: "tatkovagradina", Secret: "tatkovagradina-db-creds"}}) {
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

func TestMaintenance_listRules_blockers(t *testing.T) {
	cases := []struct {
		name string
		ns   string
		edit func(*mtSource)
		want string
	}{
		{"pvc over 1Gi", "vaultwarden", func(s *mtSource) {
			p := s.PVCs["vaultwarden-data-encrypted"]
			p.Spec.Resources.Requests[corev1.ResourceStorage] = resource.MustParse("2Gi")
			s.PVCs["vaultwarden-data-encrypted"] = p
		}, "over 1Gi"},
		{"nfs pvc", "vaultwarden", func(s *mtSource) {
			p := s.PVCs["vaultwarden-data-encrypted"]
			sc := "nfs-truenas"
			p.Spec.StorageClassName = &sc
			s.PVCs["vaultwarden-data-encrypted"] = p
		}, "NFS"},
		{"nfs volume", "vaultwarden", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Volumes = append(s.Deployment.Spec.Template.Spec.Volumes, corev1.Volume{Name: "media", VolumeSource: corev1.VolumeSource{NFS: &corev1.NFSVolumeSource{Server: "x", Path: "/"}}})
		}, "media"},
		{"hostPath volume", "vaultwarden", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Volumes = append(s.Deployment.Spec.Template.Spec.Volumes, corev1.Volume{Name: "hp", VolumeSource: corev1.VolumeSource{HostPath: &corev1.HostPathVolumeSource{Path: "/x"}}})
		}, "hp"},
		{"forward auth", "vaultwarden", func(s *mtSource) { s.ForwardAuth["vaultwarden"] = true }, "forward auth"},
		{"host without ingress", "tatkovagradina", func(s *mtSource) { s.Ingresses = s.Ingresses[:1] }, "www.tatkovagradina.com"},
		{"db secret with two keys", "tatkovagradina", func(s *mtSource) {
			sec := s.Secrets["tatkovagradina-db-creds"]
			sec.Data = map[string][]byte{"a": []byte("1"), "b": []byte("2")}
			s.Secrets["tatkovagradina-db-creds"] = sec
		}, "single-key"},
		{"db without external secret", "tatkovagradina", func(s *mtSource) { s.DBSecrets = map[string]string{} }, "tatkovagradina"},
		{"no memory size", "vaultwarden", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Containers[0].Resources = corev1.ResourceRequirements{}
		}, "memory"},
		{"finding not allowed", "vaultwarden", func(s *mtSource) {
			s.App.Allow = nil
		}, "env SMTP_HOST (container vaultwarden) names mail.viktorbarzin.me"},
		{"app port has no container port", "vaultwarden", func(s *mtSource) {
			s.Deployment.Spec.Template.Spec.Containers[0].Ports = nil
		}, "port"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			src, l := mtLoadFixtureSource(t, c.ns)
			c.edit(&src)
			_, blockers := mtBuild(t, src, l)
			mtWantBlocker(t, blockers, c.want)
			for _, b := range blockers {
				if b.App != c.ns+"/"+c.ns {
					t.Fatalf("blocker app %q", b.App)
				}
			}
		})
	}
}

func TestMaintenance_twinGenerated_memoryLimitFromRequest(t *testing.T) {
	src, l := mtLoadFixtureSource(t, "vaultwarden")
	src.Deployment.Spec.Template.Spec.Containers[0].Resources = corev1.ResourceRequirements{
		Requests: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("300Mi")},
	}
	tw, blockers := mtBuild(t, src, l)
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
