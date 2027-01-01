package main

import (
	"context"
	"fmt"
	"slices"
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

// mtBuildTwin builds the Twin of one Moved app and lists its structural
// blockers: a container with no memory size or asking for a device such
// as a GPU, a volume the Island cannot
// copy, and a Service target port with nowhere to put its hostPort. The
// move rules (data, names, hosts) are the moved-set walk's; it calls this
// for the structural part.
func mtBuildTwin(_ context.Context, src mtSource, p mtPrecision) (mtTwin, []mtBlocker) {
	app := src.App
	tw := mtTwin{App: app, CronJobs: append([]string(nil), src.CronJobs...)}
	var blockers []mtBlocker
	block := func(reason string) {
		blockers = append(blockers, mtBlocker{App: app.key(), Reason: reason})
	}

	dep := mtTwinDeployment(src, p)
	spec := &dep.Spec.Template.Spec

	// Memory requests equal limits on every container.
	for _, cs := range [][]corev1.Container{spec.InitContainers, spec.Containers} {
		for i := range cs {
			if !mtPinMemory(&cs[i]) {
				block(fmt.Sprintf("container %s has no memory request or limit", cs[i].Name))
			}
			for _, r := range mtDeviceResources(cs[i].Resources) {
				block(fmt.Sprintf("container %s asks for %s, which the Precision does not run", cs[i].Name, r))
			}
		}
	}

	// move.sibling-names: a hostPort on every Service target port.
	for _, b := range mtPlaceHostPorts(spec, src) {
		block(b)
	}

	// Volumes: PVCs become local-path copies; other kinds the Island cannot copy refuse the app.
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
			if size.Cmp(mtMaxPVC) > 0 {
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

	tw.NetworkPolicy = mtTwinNetworkPolicy(src, mtHostPortsOf(*spec))

	// Data the window copies. Their problems are move rules: the walk
	// keeps such an app in Sofia before it gets here.
	tw.Databases, _ = mtFindDatabases(src)
	tw.BucketKeys, _ = mtFindBucketKeys(src)
	return tw, blockers
}

// mtPlaceHostPorts gives every container port a Service targets the app's
// hostPort for it (move.sibling-names). A numeric target that no container
// declares is declared on the only container; with several containers the
// hostPort has nowhere to go, which is a blocker. A target with no hostPort
// in app.Ports (the walk builds before it assigns them) is declared and left
// without one.
func mtPlaceHostPorts(spec *corev1.PodSpec, src mtSource) []string {
	host := map[int32]int32{}
	for _, p := range src.App.Ports {
		if p.HostPort > 0 {
			host[p.TargetPort] = p.HostPort
		}
	}
	var problems []string
	done := map[int32]bool{}
	for _, svc := range src.Services {
		for _, sp := range svc.Spec.Ports {
			if sp.Protocol != "" && sp.Protocol != corev1.ProtocolTCP {
				continue
			}
			target, ok := mtTargetPort(sp, src.Deployment)
			if !ok || done[target] {
				continue
			}
			done[target] = true
			ci, pi := mtFindContainerPort(spec.Containers, target)
			if ci < 0 {
				if len(spec.Containers) != 1 {
					problems = append(problems, fmt.Sprintf("Service %s port %d targets container port %d, which none of the %d containers declares, so its hostPort has nowhere to go", svc.Name, sp.Port, target, len(spec.Containers)))
					continue
				}
				spec.Containers[0].Ports = append(spec.Containers[0].Ports, corev1.ContainerPort{ContainerPort: target, Protocol: corev1.ProtocolTCP})
				ci, pi = 0, len(spec.Containers[0].Ports)-1
			}
			spec.Containers[ci].Ports[pi].HostPort = host[target]
		}
	}
	return problems
}

func mtFindContainerPort(cs []corev1.Container, port int32) (int, int) {
	for ci := range cs {
		for pi, cp := range cs[ci].Ports {
			if cp.ContainerPort == port && (cp.Protocol == "" || cp.Protocol == corev1.ProtocolTCP) {
				return ci, pi
			}
		}
	}
	return -1, -1
}

// mtHostPortsOf lists the container ports that carry a hostPort, sorted.
func mtHostPortsOf(spec corev1.PodSpec) []int32 {
	var out []int32
	for _, c := range spec.Containers {
		for _, cp := range c.Ports {
			if cp.HostPort > 0 {
				out = append(out, cp.ContainerPort)
			}
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// mtSablierLabel prefixes the labels Sablier reads on a Deployment. A
// Twin drops them, or Sablier would scale it to 0 while the API is up.
const mtSablierLabel = "sablier."

// The names modules/kubernetes/loop gives a Loop's containers (ADR-0069).
const (
	mtLoopContainer = "loop"
	mtLoopInit      = "loop-install"
)

// mtWithoutLoop is the Deployment without its Loop (twin.no-loop): the
// `loop` container, the `loop-install` init container and every volume
// only they mount. The Sofia pod stops at window start and its Loop with
// it, so the Twin runs no periodic tasks, like the CronJobs the window
// suspends. Every move rule and the Twin read this copy, so a volume only
// the Loop mounts, such as an NFS backup target, keeps no app in Sofia.
func mtWithoutLoop(dep appsv1.Deployment) appsv1.Deployment {
	out := *dep.DeepCopy()
	s := &out.Spec.Template.Spec
	isLoop := func(c corev1.Container) bool { return c.Name == mtLoopContainer || c.Name == mtLoopInit }
	if !slices.ContainsFunc(s.Containers, isLoop) && !slices.ContainsFunc(s.InitContainers, isLoop) {
		return out
	}
	s.Containers = slices.DeleteFunc(s.Containers, isLoop)
	s.InitContainers = slices.DeleteFunc(s.InitContainers, isLoop)
	used := map[string]bool{}
	for _, c := range append(append([]corev1.Container(nil), s.InitContainers...), s.Containers...) {
		for _, m := range c.VolumeMounts {
			used[m.Name] = true
		}
		for _, d := range c.VolumeDevices {
			used[d.Name] = true
		}
	}
	s.Volumes = slices.DeleteFunc(s.Volumes, func(v corev1.Volume) bool { return !used[v.Name] })
	return out
}

// mtTwinDeployment copies the live Deployment and applies design section 4:
// placement on the Precision, public resolvers, hostAliases for the Island
// and the moved siblings (twin.names), and no priority of its own: Kyverno
// gives the Twin its namespace's restart-group class (twin.class-from-group).
func mtTwinDeployment(src mtSource, p mtPrecision) appsv1.Deployment {
	app := src.App
	orig := src.Deployment.DeepCopy()
	appLabels := map[string]string{mtTwinLabel: "true", mtAppLabel: mtAppLabelValue(app)}
	labels := mtMergeLabels(orig.Labels, mtMergeLabels(appLabels, map[string]string{mtManagedByLabel: mtManagedBy}))
	for k := range labels {
		if strings.HasPrefix(k, mtSablierLabel) {
			delete(labels, k)
		}
	}

	dep := appsv1.Deployment{
		TypeMeta: metav1.TypeMeta{APIVersion: "apps/v1", Kind: "Deployment"},
		ObjectMeta: metav1.ObjectMeta{
			Name:        orig.Name + mtTwinSuffix,
			Namespace:   orig.Namespace,
			Labels:      labels,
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
	s.HostAliases = append(s.HostAliases, corev1.HostAlias{IP: src.NodeIP, Hostnames: mtTwinHostnames(src)})
	s.PriorityClassName = ""
	s.Priority = nil
	s.PreemptionPolicy = nil
	return dep
}

// mtTwinHostnames are the Island names and the moved siblings' Service
// names, sorted, once each (twin.names).
func mtTwinHostnames(src mtSource) []string {
	seen := map[string]bool{}
	var out []string
	for _, n := range append(append([]string(nil), src.IslandNames...), src.SiblingNames...) {
		if !seen[n] {
			seen[n] = true
			out = append(out, n)
		}
	}
	sort.Strings(out)
	return out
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

// mtDeviceResources lists, sorted, the device resources (GPUs and other
// extended resources, any name with a domain) a container requests or
// limits. An app that needs one stays in Sofia (move.rules): the
// Precision offers no device resources, and GPU work is kept off it.
func mtDeviceResources(r corev1.ResourceRequirements) []string {
	seen := map[string]bool{}
	for _, l := range []corev1.ResourceList{r.Requests, r.Limits} {
		for name := range l {
			if strings.Contains(string(name), "/") {
				seen[string(name)] = true
			}
		}
	}
	return sortedKeys(seen)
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

// mtTwinNetworkPolicy admits the node IP (island-proxy), namespace traefik
// and the Twins of the same namespace on every port with a hostPort
// (twin.netpol-island). A Twin with no such port gets none: its Name is "".
func mtTwinNetworkPolicy(src mtSource, ports []int32) networkingv1.NetworkPolicy {
	if len(ports) == 0 {
		return networkingv1.NetworkPolicy{}
	}
	sel := map[string]string{mtTwinLabel: "true"}
	if src.Deployment.Spec.Selector != nil {
		sel = mtMergeLabels(src.Deployment.Spec.Selector.MatchLabels, sel)
	}
	tcp := corev1.ProtocolTCP
	var np []networkingv1.NetworkPolicyPort
	for _, p := range ports {
		port := intstr.FromInt32(p)
		np = append(np, networkingv1.NetworkPolicyPort{Protocol: &tcp, Port: &port})
	}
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
					{PodSelector: &metav1.LabelSelector{MatchLabels: map[string]string{mtTwinLabel: "true"}}},
				},
				Ports: np,
			}},
		},
	}
}
