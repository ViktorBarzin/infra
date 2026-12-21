package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// The live objects a Twin is built from. Everything here is read-only.

const (
	mtMiddlewareAnnotation = "traefik.ingress.kubernetes.io/router.middlewares"
	mtForwardAuthMarker    = "outpost.goauthentik.io"
	mtDBStore              = "vault-database"
	mtDBRemotePrefix       = "static-creds/pg-"
)

// mtMiddleware is the part of a Traefik Middleware the forward-auth check
// reads.
type mtMiddleware struct {
	Metadata metav1.ObjectMeta `json:"metadata"`
	Spec     struct {
		ForwardAuth *struct {
			Address string `json:"address"`
		} `json:"forwardAuth"`
		Chain *struct {
			Middlewares []struct {
				Name      string `json:"name"`
				Namespace string `json:"namespace"`
			} `json:"middlewares"`
		} `json:"chain"`
	} `json:"spec"`
}

// mtExternalSecret is the part of an ESO ExternalSecret that names a
// database role's Secret.
type mtExternalSecret struct {
	Metadata metav1.ObjectMeta `json:"metadata"`
	Spec     struct {
		SecretStoreRef struct {
			Name string `json:"name"`
		} `json:"secretStoreRef"`
		Target struct {
			Name string `json:"name"`
		} `json:"target"`
		Data []struct {
			RemoteRef struct {
				Key string `json:"key"`
			} `json:"remoteRef"`
		} `json:"data"`
	} `json:"spec"`
}

type mtObjList[T any] struct {
	Items []T `json:"items"`
}

func mtGetInto[T any](ctx context.Context, kube mtKubeReader, ns, resource, name string) (T, error) {
	var obj T
	raw, err := kube.Get(ctx, ns, resource, name)
	if err != nil {
		return obj, err
	}
	if err := json.Unmarshal(raw, &obj); err != nil {
		return obj, fmt.Errorf("decode %s %s/%s: %w", resource, ns, name, err)
	}
	return obj, nil
}

func mtListInto[T any](ctx context.Context, kube mtKubeReader, ns, resource string) ([]T, error) {
	raw, err := kube.List(ctx, ns, resource, "")
	if err != nil {
		return nil, fmt.Errorf("list %s in %q: %w", resource, ns, err)
	}
	var l mtObjList[T]
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil, fmt.Errorf("decode %s list in %q: %w", resource, ns, err)
	}
	return l.Items, nil
}

// mtLoadSource reads one Listed app and its surroundings from the live
// cluster. It changes nothing.
func mtLoadSource(ctx context.Context, kube mtKubeReader, list mtList, app mtApp) (mtSource, error) {
	ns := app.Namespace
	src := mtSource{
		App:         app,
		ForwardAuth: map[string]bool{},
		Secrets:     map[string]corev1.Secret{},
		ConfigMaps:  map[string]corev1.ConfigMap{},
		PVCs:        map[string]corev1.PersistentVolumeClaim{},
		DBSecrets:   map[string]string{},
	}
	dep, err := mtGetInto[appsv1.Deployment](ctx, kube, ns, "deployments", app.Deployment)
	if err != nil {
		return src, fmt.Errorf("deployment %s: %w", app.key(), err)
	}
	src.Deployment = dep

	services, err := mtListInto[corev1.Service](ctx, kube, ns, "services")
	if err != nil {
		return src, err
	}
	ingresses, err := mtListInto[networkingv1.Ingress](ctx, kube, ns, "ingresses")
	if err != nil {
		return src, err
	}
	src.Ingresses = mtEntryIngresses(ingresses, app.Hosts)
	svc, ok := mtPickService(services, dep.Spec.Template.Labels, src.Ingresses)
	if !ok {
		return src, fmt.Errorf("no Service in %s selects the pods of %s", ns, app.key())
	}
	src.Service = svc

	middlewares, err := mtListInto[mtMiddleware](ctx, kube, "", "middlewares.traefik.io")
	if err != nil {
		return src, err
	}
	fa := mtForwardAuthSet(middlewares)
	for _, ing := range src.Ingresses {
		src.ForwardAuth[ing.Name] = mtIngressHasForwardAuth(ing, fa)
	}

	spec := dep.Spec.Template.Spec
	for _, ref := range mtPodSecretRefs(spec) {
		s, err := mtGetInto[corev1.Secret](ctx, kube, ns, "secrets", ref.Name)
		if errors.Is(err, errMtNotFound) && ref.Optional {
			continue
		}
		if err != nil {
			return src, fmt.Errorf("secret %s/%s: %w", ns, ref.Name, err)
		}
		src.Secrets[ref.Name] = s
	}
	for _, ref := range mtPodConfigMapRefs(spec) {
		c, err := mtGetInto[corev1.ConfigMap](ctx, kube, ns, "configmaps", ref.Name)
		if errors.Is(err, errMtNotFound) && ref.Optional {
			continue
		}
		if err != nil {
			return src, fmt.Errorf("configmap %s/%s: %w", ns, ref.Name, err)
		}
		src.ConfigMaps[ref.Name] = c
	}
	for _, v := range spec.Volumes {
		if v.PersistentVolumeClaim == nil {
			continue
		}
		name := v.PersistentVolumeClaim.ClaimName
		pvc, err := mtGetInto[corev1.PersistentVolumeClaim](ctx, kube, ns, "persistentvolumeclaims", name)
		if err != nil {
			return src, fmt.Errorf("pvc %s/%s: %w", ns, name, err)
		}
		src.PVCs[name] = pvc
	}

	externalSecrets, err := mtListInto[mtExternalSecret](ctx, kube, ns, "externalsecrets.external-secrets.io")
	if err != nil {
		return src, err
	}
	for _, es := range externalSecrets {
		if es.Spec.SecretStoreRef.Name != mtDBStore {
			continue
		}
		target := es.Spec.Target.Name
		if target == "" {
			target = es.Metadata.Name
		}
		for _, d := range es.Spec.Data {
			if role, ok := strings.CutPrefix(d.RemoteRef.Key, mtDBRemotePrefix); ok {
				src.DBSecrets[role] = target
			}
		}
	}

	namespaces, err := mtListInto[corev1.Namespace](ctx, kube, "", "namespaces")
	if err != nil {
		return src, err
	}
	for _, n := range namespaces {
		src.Namespaces = append(src.Namespaces, n.Name)
	}
	sort.Strings(src.Namespaces)

	if len(src.PVCs) > 0 {
		cronJobs, err := mtListInto[batchv1.CronJob](ctx, kube, ns, "cronjobs")
		if err != nil {
			return src, err
		}
		for _, cj := range cronJobs {
			for _, v := range cj.Spec.JobTemplate.Spec.Template.Spec.Volumes {
				if v.PersistentVolumeClaim != nil {
					if _, ok := src.PVCs[v.PersistentVolumeClaim.ClaimName]; ok {
						src.CronJobs = append(src.CronJobs, cj.Name)
						break
					}
				}
			}
		}
		sort.Strings(src.CronJobs)
	}

	node, err := mtGetInto[corev1.Node](ctx, kube, "", "nodes", list.Precision.Node)
	switch {
	case errors.Is(err, errMtNotFound):
		src.NodeIP = list.Precision.NodeIP
		src.NodeTaints = []corev1.Taint{{Key: mtOpportunisticTaint, Value: "true", Effect: corev1.TaintEffectNoSchedule}}
	case err != nil:
		return src, fmt.Errorf("node %s: %w", list.Precision.Node, err)
	default:
		src.NodeIP = list.Precision.NodeIP
		for _, a := range node.Status.Addresses {
			if a.Type == corev1.NodeInternalIP && !strings.Contains(a.Address, ":") {
				src.NodeIP = a.Address
				break
			}
		}
		src.NodeTaints = node.Spec.Taints
	}
	return src, nil
}

// mtEntryIngresses keeps the Ingresses with a rule for one of hosts.
func mtEntryIngresses(all []networkingv1.Ingress, hosts []string) []networkingv1.Ingress {
	var out []networkingv1.Ingress
	for _, ing := range all {
		for _, r := range ing.Spec.Rules {
			if mtContainsFold(hosts, r.Host) {
				out = append(out, ing)
				break
			}
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// mtPickService finds the Service that selects the pod labels. When several
// do, the one the entry's Ingresses route to wins.
func mtPickService(services []corev1.Service, podLabels map[string]string, ings []networkingv1.Ingress) (corev1.Service, bool) {
	var matches []corev1.Service
	for _, s := range services {
		if len(s.Spec.Selector) == 0 {
			continue
		}
		ok := true
		for k, v := range s.Spec.Selector {
			if podLabels[k] != v {
				ok = false
				break
			}
		}
		if ok {
			matches = append(matches, s)
		}
	}
	if len(matches) == 0 {
		return corev1.Service{}, false
	}
	sort.Slice(matches, func(i, j int) bool { return matches[i].Name < matches[j].Name })
	for _, s := range matches {
		for _, ing := range ings {
			for _, r := range ing.Spec.Rules {
				if r.HTTP == nil {
					continue
				}
				for _, p := range r.HTTP.Paths {
					if p.Backend.Service != nil && p.Backend.Service.Name == s.Name {
						return s, true
					}
				}
			}
		}
	}
	return matches[0], true
}

// mtForwardAuthSet names every Middleware that ends in Authentik forward
// auth, keyed "<ns>-<name>" the way the Ingress annotation names them. A
// chain counts when any member does.
func mtForwardAuthSet(mws []mtMiddleware) map[string]bool {
	byKey := map[string]mtMiddleware{}
	for _, m := range mws {
		byKey[m.Metadata.Namespace+"-"+m.Metadata.Name] = m
	}
	memo := map[string]bool{}
	var isFA func(key string, depth int) bool
	isFA = func(key string, depth int) bool {
		if v, ok := memo[key]; ok {
			return v
		}
		m, ok := byKey[key]
		if !ok || depth > 10 {
			return false
		}
		v := false
		if m.Spec.ForwardAuth != nil && strings.Contains(m.Spec.ForwardAuth.Address, mtForwardAuthMarker) {
			v = true
		}
		if m.Spec.Chain != nil {
			for _, c := range m.Spec.Chain.Middlewares {
				ns := c.Namespace
				if ns == "" {
					ns = m.Metadata.Namespace
				}
				if isFA(ns+"-"+c.Name, depth+1) {
					v = true
				}
			}
		}
		memo[key] = v
		return v
	}
	out := map[string]bool{}
	for key := range byKey {
		if isFA(key, 0) {
			out[key] = true
		}
	}
	return out
}

func mtIngressHasForwardAuth(ing networkingv1.Ingress, fa map[string]bool) bool {
	for _, ref := range strings.Split(ing.Annotations[mtMiddlewareAnnotation], ",") {
		name, _, _ := strings.Cut(strings.TrimSpace(ref), "@")
		if name == "" {
			continue
		}
		if fa[name] || fa[ing.Namespace+"-"+name] {
			return true
		}
	}
	return false
}

// mtRef is one Secret or ConfigMap a pod spec names.
type mtRef struct {
	Name     string
	Optional bool
}

func mtOptional(p *bool) bool { return p != nil && *p }

// mtAddRef keeps one entry per name; a name is optional only when every
// reference to it is.
func mtAddRef(refs *[]mtRef, name string, optional bool) {
	if name == "" {
		return
	}
	for i, r := range *refs {
		if r.Name == name {
			(*refs)[i].Optional = r.Optional && optional
			return
		}
	}
	*refs = append(*refs, mtRef{Name: name, Optional: optional})
}

func mtAllContainers(spec corev1.PodSpec) []corev1.Container {
	return append(append([]corev1.Container(nil), spec.InitContainers...), spec.Containers...)
}

// mtPodSecretRefs lists every Secret the pod spec names: env, envFrom,
// volumes, projected sources and imagePullSecrets.
func mtPodSecretRefs(spec corev1.PodSpec) []mtRef {
	var refs []mtRef
	for _, c := range mtAllContainers(spec) {
		for _, e := range c.Env {
			if e.ValueFrom != nil && e.ValueFrom.SecretKeyRef != nil {
				mtAddRef(&refs, e.ValueFrom.SecretKeyRef.Name, mtOptional(e.ValueFrom.SecretKeyRef.Optional))
			}
		}
		for _, ef := range c.EnvFrom {
			if ef.SecretRef != nil {
				mtAddRef(&refs, ef.SecretRef.Name, mtOptional(ef.SecretRef.Optional))
			}
		}
	}
	for _, v := range spec.Volumes {
		if v.Secret != nil {
			mtAddRef(&refs, v.Secret.SecretName, mtOptional(v.Secret.Optional))
		}
		if v.Projected != nil {
			for _, s := range v.Projected.Sources {
				if s.Secret != nil {
					mtAddRef(&refs, s.Secret.Name, mtOptional(s.Secret.Optional))
				}
			}
		}
	}
	for _, p := range spec.ImagePullSecrets {
		mtAddRef(&refs, p.Name, false)
	}
	return refs
}

// mtPodConfigMapRefs lists every ConfigMap the pod spec names.
func mtPodConfigMapRefs(spec corev1.PodSpec) []mtRef {
	var refs []mtRef
	for _, c := range mtAllContainers(spec) {
		for _, e := range c.Env {
			if e.ValueFrom != nil && e.ValueFrom.ConfigMapKeyRef != nil {
				mtAddRef(&refs, e.ValueFrom.ConfigMapKeyRef.Name, mtOptional(e.ValueFrom.ConfigMapKeyRef.Optional))
			}
		}
		for _, ef := range c.EnvFrom {
			if ef.ConfigMapRef != nil {
				mtAddRef(&refs, ef.ConfigMapRef.Name, mtOptional(ef.ConfigMapRef.Optional))
			}
		}
	}
	for _, v := range spec.Volumes {
		if v.ConfigMap != nil {
			mtAddRef(&refs, v.ConfigMap.Name, mtOptional(v.ConfigMap.Optional))
		}
		if v.Projected != nil {
			for _, s := range v.Projected.Sources {
				if s.ConfigMap != nil {
					mtAddRef(&refs, s.ConfigMap.Name, mtOptional(s.ConfigMap.Optional))
				}
			}
		}
	}
	return refs
}

func mtContainsFold(xs []string, x string) bool {
	for _, s := range xs {
		if strings.EqualFold(s, x) {
			return true
		}
	}
	return false
}
