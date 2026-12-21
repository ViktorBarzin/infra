package main

import (
	"context"
	"fmt"
	"net/url"
	"regexp"
	"sort"
	"strings"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	sigsyaml "sigs.k8s.io/yaml"
)

// The Twin generator (spec 005 twin.*, design section 4). It is pure apart
// from the injected resolver the scan uses.

const mtManagedByLabel = "app.kubernetes.io/managed-by"

var (
	mtMaxVolume   = resource.MustParse("1Gi")
	mtGarageKeyID = regexp.MustCompile(`^GK[0-9a-f]{24}$`)
	mtGarageKey   = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// mtYAML renders one typed object as YAML.
func mtYAML[T any](obj T) ([]byte, error) {
	return sigsyaml.Marshal(obj)
}

// mtAppLabelValue is the maintenance.viktorbarzin.me/app value: a label
// value cannot hold "/", so it is "<ns>.<deploy>".
func mtAppLabelValue(a mtApp) string { return a.Namespace + "." + a.Deployment }

// mtCopyLabels are the labels of every object start creates beside a Twin.
func mtCopyLabels(a mtApp) map[string]string {
	return map[string]string{mtTwinLabel: "true", mtAppLabel: mtAppLabelValue(a), mtManagedByLabel: mtManagedBy}
}

// mtDropAnnotation says whether the Twin loses an annotation: Reloader keys,
// the Kyverno wait-for and the Deployment controller's own.
func mtDropAnnotation(k string) bool {
	return strings.HasPrefix(k, "reloader.stakater.com/") || strings.Contains(k, ".reloader.stakater.com/") ||
		k == "dependency.kyverno.io/wait-for" || k == "deployment.kubernetes.io/revision" || k == "kubernetes.io/change-cause"
}

func mtCleanAnnotations(in map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range in {
		if !mtDropAnnotation(k) {
			out[k] = v
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func mtMergeLabels(base map[string]string, extra map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range base {
		out[k] = v
	}
	for k, v := range extra {
		out[k] = v
	}
	return out
}

// mtBuildTwin builds the Twin of one Listed app and lists what blocks it.
func mtBuildTwin(ctx context.Context, src mtSource, p mtPrecision, resolve mtResolver) (mtTwin, []mtBlocker) {
	app := src.App
	tw := mtTwin{App: app, CronJobs: append([]string(nil), src.CronJobs...)}
	var blockers []mtBlocker
	block := func(reason string) {
		blockers = append(blockers, mtBlocker{App: app.key(), Reason: reason})
	}

	// list.rules: hosts and forward auth.
	for _, ing := range src.Ingresses {
		if src.ForwardAuth[ing.Name] {
			block(fmt.Sprintf("ingress %s has Authentik forward auth; the Island cannot serve it", ing.Name))
		}
	}
	appPort, covered, portErr := mtAppPort(src)
	if portErr != "" {
		block(portErr)
	}
	for _, h := range app.Hosts {
		if !covered[strings.ToLower(h)] {
			block(fmt.Sprintf("host %s has no ingress routing to Service %s", h, src.Service.Name))
		}
	}
	tw.AppPort = appPort

	dep := mtTwinDeployment(src, p)
	spec := &dep.Spec.Template.Spec

	// Memory requests equal limits on every container.
	for _, cs := range [][]corev1.Container{spec.InitContainers, spec.Containers} {
		for i := range cs {
			if !mtPinMemory(&cs[i]) {
				block(fmt.Sprintf("container %s has no memory request or limit", cs[i].Name))
			}
		}
	}

	// hostPort on the app port.
	if appPort != 0 {
		found := false
		for ci := range spec.Containers {
			for pi := range spec.Containers[ci].Ports {
				if spec.Containers[ci].Ports[pi].ContainerPort == appPort && !found {
					spec.Containers[ci].Ports[pi].HostPort = app.HostPort
					found = true
				}
			}
		}
		if !found {
			block(fmt.Sprintf("no container declares the app port %d, so the hostPort has nowhere to go", appPort))
		}
	}

	// Volumes: PVCs become local-path copies; other kinds the Island cannot copy refuse the entry.
	for i := range spec.Volumes {
		v := &spec.Volumes[i]
		switch {
		case v.PersistentVolumeClaim != nil:
			name := v.PersistentVolumeClaim.ClaimName
			pvc, ok := src.PVCs[name]
			if !ok {
				block(fmt.Sprintf("volume %s: PVC %s was not read", v.Name, name))
				continue
			}
			if sc := pvc.Spec.StorageClassName; sc != nil && strings.Contains(strings.ToLower(*sc), "nfs") {
				block(fmt.Sprintf("volume %s: PVC %s is on NFS storage class %s", v.Name, name, *sc))
			}
			size := pvc.Spec.Resources.Requests[corev1.ResourceStorage]
			if size.Cmp(mtMaxVolume) > 0 {
				block(fmt.Sprintf("volume %s: PVC %s requests %s, over 1Gi", v.Name, name, size.String()))
			}
			tw.PVCCopies = append(tw.PVCCopies, mtPVCCopy(app, pvc, size))
			v.PersistentVolumeClaim.ClaimName = name + mtTwinSuffix
		case v.Secret != nil, v.ConfigMap != nil, v.EmptyDir != nil, v.DownwardAPI != nil, v.Projected != nil:
		case v.NFS != nil:
			block(fmt.Sprintf("volume %s is NFS, which the Island cannot copy", v.Name))
		case v.HostPath != nil:
			block(fmt.Sprintf("volume %s is hostPath, which the Island cannot copy", v.Name))
		case v.ISCSI != nil:
			block(fmt.Sprintf("volume %s is iSCSI, which the Island cannot copy", v.Name))
		default:
			block(fmt.Sprintf("volume %s has a type the Island cannot copy", v.Name))
		}
	}
	mtRenameSecretRefs(spec)
	tw.Deployment = dep

	// twin.secret-copies
	for _, name := range sortedKeys(src.Secrets) {
		tw.SecretCopies = append(tw.SecretCopies, mtSecretCopy(app, src.Secrets[name]))
	}

	tw.NetworkPolicy = mtTwinNetworkPolicy(src, appPort)

	// Data the window copies.
	var dbBlocks []string
	tw.Databases, dbBlocks = mtDatabases(src)
	for _, b := range dbBlocks {
		block(b)
	}
	var keyBlocks []string
	tw.BucketKeys, keyBlocks = mtBucketKeys(src)
	for _, b := range keyBlocks {
		block(b)
	}

	// twin.scan
	tw.Findings = mtScan(ctx, mtScanValues(src), app, src.Namespaces, resolve)
	for _, f := range tw.Findings {
		block(fmt.Sprintf("%s names %s: it %s; add it to allow if the app may lose it", f.Where, f.Name, f.Why))
	}
	return tw, blockers
}

// mtTwinDeployment copies the live Deployment and applies design section 4
// changes 1 to 3 and the hostPort consequences.
func mtTwinDeployment(src mtSource, p mtPrecision) appsv1.Deployment {
	app := src.App
	orig := src.Deployment.DeepCopy()
	appLabels := map[string]string{mtTwinLabel: "true", mtAppLabel: mtAppLabelValue(app)}

	dep := appsv1.Deployment{
		TypeMeta: metav1.TypeMeta{APIVersion: "apps/v1", Kind: "Deployment"},
		ObjectMeta: metav1.ObjectMeta{
			Name:        orig.Name + mtTwinSuffix,
			Namespace:   orig.Namespace,
			Labels:      mtMergeLabels(orig.Labels, mtMergeLabels(appLabels, map[string]string{mtManagedByLabel: mtManagedBy})),
			Annotations: mtCleanAnnotations(orig.Annotations),
		},
		Spec: orig.Spec,
	}
	one := int32(1)
	dep.Spec.Replicas = &one
	dep.Spec.Strategy = appsv1.DeploymentStrategy{Type: appsv1.RecreateDeploymentStrategyType}
	sel := metav1.LabelSelector{MatchLabels: map[string]string{mtTwinLabel: "true"}}
	if orig.Spec.Selector != nil {
		sel.MatchLabels = mtMergeLabels(orig.Spec.Selector.MatchLabels, sel.MatchLabels)
		sel.MatchExpressions = orig.Spec.Selector.MatchExpressions
	}
	dep.Spec.Selector = &sel

	tmpl := &dep.Spec.Template
	tmpl.Labels = mtMergeLabels(tmpl.Labels, appLabels)
	tmpl.Annotations = mtCleanAnnotations(tmpl.Annotations)
	tmpl.CreationTimestamp = metav1.Time{}

	s := &tmpl.Spec
	s.NodeSelector = map[string]string{"kubernetes.io/hostname": p.Node}
	s.NodeName = ""
	s.Affinity = nil
	s.TopologySpreadConstraints = nil
	s.Tolerations = mtTwinTolerations(s.Tolerations, src.NodeTaints)
	s.DNSPolicy = corev1.DNSNone
	ndots := "1"
	s.DNSConfig = &corev1.PodDNSConfig{
		Nameservers: append([]string(nil), p.Resolvers...),
		Options:     []corev1.PodDNSConfigOption{{Name: "ndots", Value: &ndots}},
	}
	s.HostAliases = append(s.HostAliases, corev1.HostAlias{IP: src.NodeIP, Hostnames: append([]string(nil), mtDataNames...)})
	s.PriorityClassName = mtPriorityClass
	s.Priority = nil
	return dep
}

// mtTwinTolerations keeps the pod's own tolerations and adds the node's
// taints and unreachable and not-ready with no time limit.
func mtTwinTolerations(own []corev1.Toleration, taints []corev1.Taint) []corev1.Toleration {
	var out []corev1.Toleration
	for _, t := range own {
		if t.Key == "node.kubernetes.io/unreachable" || t.Key == "node.kubernetes.io/not-ready" {
			continue
		}
		out = append(out, t)
	}
	for _, t := range taints {
		tol := corev1.Toleration{Key: t.Key, Operator: corev1.TolerationOpEqual, Value: t.Value, Effect: t.Effect}
		if t.Value == "" {
			tol.Operator = corev1.TolerationOpExists
		}
		out = append(out, tol)
	}
	for _, k := range []string{"node.kubernetes.io/unreachable", "node.kubernetes.io/not-ready"} {
		out = append(out, corev1.Toleration{Key: k, Operator: corev1.TolerationOpExists, Effect: corev1.TaintEffectNoExecute})
	}
	return out
}

// mtPinMemory sets the memory request equal to the limit. A missing limit
// takes the request. It returns false when neither is set.
func mtPinMemory(c *corev1.Container) bool {
	lim, hasLim := c.Resources.Limits[corev1.ResourceMemory]
	req, hasReq := c.Resources.Requests[corev1.ResourceMemory]
	switch {
	case hasLim:
	case hasReq:
		lim = req
	default:
		return false
	}
	if c.Resources.Limits == nil {
		c.Resources.Limits = corev1.ResourceList{}
	}
	if c.Resources.Requests == nil {
		c.Resources.Requests = corev1.ResourceList{}
	}
	c.Resources.Limits[corev1.ResourceMemory] = lim.DeepCopy()
	c.Resources.Requests[corev1.ResourceMemory] = lim.DeepCopy()
	return true
}

// mtRenameSecretRefs points every Secret reference at its <name>-twin copy.
func mtRenameSecretRefs(s *corev1.PodSpec) {
	for _, cs := range [][]corev1.Container{s.InitContainers, s.Containers} {
		for ci := range cs {
			c := &cs[ci]
			for ei := range c.Env {
				if vf := c.Env[ei].ValueFrom; vf != nil && vf.SecretKeyRef != nil {
					vf.SecretKeyRef.Name += mtTwinSuffix
				}
			}
			for ei := range c.EnvFrom {
				if c.EnvFrom[ei].SecretRef != nil {
					c.EnvFrom[ei].SecretRef.Name += mtTwinSuffix
				}
			}
		}
	}
	for vi := range s.Volumes {
		v := &s.Volumes[vi]
		if v.Secret != nil {
			v.Secret.SecretName += mtTwinSuffix
		}
		if v.Projected != nil {
			for si := range v.Projected.Sources {
				if v.Projected.Sources[si].Secret != nil {
					v.Projected.Sources[si].Secret.Name += mtTwinSuffix
				}
			}
		}
	}
	for i := range s.ImagePullSecrets {
		s.ImagePullSecrets[i].Name += mtTwinSuffix
	}
}

func mtSecretCopy(app mtApp, s corev1.Secret) corev1.Secret {
	data := map[string][]byte{}
	for k, v := range s.Data {
		data[k] = append([]byte(nil), v...)
	}
	for k, v := range s.StringData {
		data[k] = []byte(v)
	}
	return corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: s.Name + mtTwinSuffix, Namespace: s.Namespace, Labels: mtCopyLabels(app)},
		Type:       s.Type,
		Data:       data,
	}
}

func mtPVCCopy(app mtApp, pvc corev1.PersistentVolumeClaim, size resource.Quantity) corev1.PersistentVolumeClaim {
	sc := mtStorageClass
	return corev1.PersistentVolumeClaim{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "PersistentVolumeClaim"},
		ObjectMeta: metav1.ObjectMeta{Name: pvc.Name + mtTwinSuffix, Namespace: pvc.Namespace, Labels: mtCopyLabels(app)},
		Spec: corev1.PersistentVolumeClaimSpec{
			AccessModes:      []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce},
			StorageClassName: &sc,
			Resources: corev1.VolumeResourceRequirements{
				Requests: corev1.ResourceList{corev1.ResourceStorage: size.DeepCopy()},
			},
		},
	}
}

// mtAppPort follows ingress backend port -> Service port -> targetPort ->
// containerPort. It returns the port, the entry hosts that route to the
// Service, and a problem when the port cannot be found or is not unique.
func mtAppPort(src mtSource) (int32, map[string]bool, string) {
	covered := map[string]bool{}
	ports := map[int32]bool{}
	var problem string
	for _, ing := range src.Ingresses {
		for _, r := range ing.Spec.Rules {
			if r.HTTP == nil || !mtContainsFold(src.App.Hosts, r.Host) {
				continue
			}
			for _, path := range r.HTTP.Paths {
				b := path.Backend.Service
				if b == nil || b.Name != src.Service.Name {
					continue
				}
				covered[strings.ToLower(r.Host)] = true
				port, err := mtResolveTargetPort(src, b.Port)
				if err != "" {
					problem = err
					continue
				}
				ports[port] = true
			}
		}
	}
	if len(ports) > 1 {
		var list []string
		for p := range ports {
			list = append(list, fmt.Sprint(p))
		}
		sort.Strings(list)
		return 0, covered, "the entry hosts route to more than one app port: " + strings.Join(list, ", ")
	}
	for p := range ports {
		return p, covered, ""
	}
	if problem == "" && len(covered) > 0 {
		problem = "no app port found"
	}
	return 0, covered, problem
}

func mtResolveTargetPort(src mtSource, bp networkingv1.ServiceBackendPort) (int32, string) {
	for _, sp := range src.Service.Spec.Ports {
		if (bp.Name != "" && sp.Name == bp.Name) || (bp.Name == "" && sp.Port == bp.Number) {
			tp := sp.TargetPort
			switch {
			case tp.Type == intstr.Int && tp.IntVal != 0:
				return tp.IntVal, ""
			case tp.Type == intstr.String && tp.StrVal != "":
				for _, c := range src.Deployment.Spec.Template.Spec.Containers {
					for _, cp := range c.Ports {
						if cp.Name == tp.StrVal {
							return cp.ContainerPort, ""
						}
					}
				}
				return 0, fmt.Sprintf("Service %s targets port name %q, which no container declares", src.Service.Name, tp.StrVal)
			default:
				return sp.Port, ""
			}
		}
	}
	return 0, fmt.Sprintf("Service %s has no port %s", src.Service.Name, mtBackendPortString(bp))
}

func mtBackendPortString(bp networkingv1.ServiceBackendPort) string {
	if bp.Name != "" {
		return bp.Name
	}
	return fmt.Sprint(bp.Number)
}

func mtTwinNetworkPolicy(src mtSource, appPort int32) networkingv1.NetworkPolicy {
	sel := map[string]string{mtTwinLabel: "true"}
	if src.Deployment.Spec.Selector != nil {
		sel = mtMergeLabels(src.Deployment.Spec.Selector.MatchLabels, sel)
	}
	tcp := corev1.ProtocolTCP
	port := intstr.FromInt32(appPort)
	labels := mtCopyLabels(src.App)
	delete(labels, mtTwinLabel)
	return networkingv1.NetworkPolicy{
		TypeMeta:   metav1.TypeMeta{APIVersion: "networking.k8s.io/v1", Kind: "NetworkPolicy"},
		ObjectMeta: metav1.ObjectMeta{Name: src.App.Deployment + "-island-twin", Namespace: src.App.Namespace, Labels: labels},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: metav1.LabelSelector{MatchLabels: sel},
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress},
			Ingress: []networkingv1.NetworkPolicyIngressRule{{
				From: []networkingv1.NetworkPolicyPeer{
					{IPBlock: &networkingv1.IPBlock{CIDR: src.NodeIP + "/32"}},
					{NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"kubernetes.io/metadata.name": "traefik"}}},
				},
				Ports: []networkingv1.NetworkPolicyPort{{Protocol: &tcp, Port: &port}},
			}},
		},
	}
}

var mtPostgresURL = regexp.MustCompile(`postgres(?:ql)?://[^\s"',]+`)

// mtDatabases finds the shared-Postgres databases the app uses, from
// postgres:// URLs in env literals and Secret values whose host is a data
// name. The role password is the single key of the Secret its
// vault-database ExternalSecret syncs.
func mtDatabases(src mtSource) ([]mtDatabase, []string) {
	var dbs []mtDatabase
	var problems []string
	seen := map[string]bool{}
	for _, v := range mtScanValues(src) {
		for _, raw := range mtPostgresURL.FindAllString(v.Value, -1) {
			u, err := url.Parse(raw)
			if err != nil || !mtContainsFold(mtDataNames, u.Hostname()) {
				continue
			}
			name := strings.TrimPrefix(u.Path, "/")
			owner := u.User.Username()
			if name == "" || seen[name] {
				continue
			}
			seen[name] = true
			if owner == "" {
				problems = append(problems, fmt.Sprintf("database %s: the URL in %s names no role", name, v.Where))
				continue
			}
			secret := src.DBSecrets[owner]
			dbs = append(dbs, mtDatabase{Name: name, Owner: owner, Secret: secret})
			if secret == "" {
				problems = append(problems, fmt.Sprintf("database %s: no ExternalSecret from %s syncs %s%s", name, mtDBStore, mtDBRemotePrefix, owner))
				continue
			}
			s, ok := src.Secrets[secret]
			if !ok {
				problems = append(problems, fmt.Sprintf("database %s: Secret %s of role %s is not used by the pod, so the Twin has no copy", name, secret, owner))
				continue
			}
			if len(s.Data) != 1 {
				problems = append(problems, fmt.Sprintf("database %s: Secret %s has %d keys; the role password needs a single-key Secret", name, secret, len(s.Data)))
			}
		}
	}
	return dbs, problems
}

// mtBucketKeys finds Garage keys in the referenced Secrets: a value shaped
// like a key id, with its secret as the sibling value in the same Secret.
func mtBucketKeys(src mtSource) ([]mtBucketKey, []string) {
	var keys []mtBucketKey
	var problems []string
	for _, name := range sortedKeys(src.Secrets) {
		s := src.Secrets[name]
		for _, k := range sortedKeys(s.Data) {
			id := string(s.Data[k])
			if !mtGarageKeyID.MatchString(id) {
				continue
			}
			var siblings []string
			for _, k2 := range sortedKeys(s.Data) {
				if k2 != k && mtGarageKey.Match(s.Data[k2]) {
					siblings = append(siblings, k2)
				}
			}
			if len(siblings) != 1 {
				problems = append(problems, fmt.Sprintf("Secret %s key %s holds a Garage key id but %d keys look like its secret", name, k, len(siblings)))
				continue
			}
			keys = append(keys, mtBucketKey{Secret: name, IDKey: k, SecretKey: siblings[0], AccessKeyID: id})
		}
	}
	return keys, problems
}
