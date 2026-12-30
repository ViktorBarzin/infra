package main

import (
	"context"
	"fmt"
	"net/url"
	"strings"
	"sync"
)

// Cluster-wide lists go through `kubectl get --raw <API path>`. The API
// server answers a full list in 10-100 ms, but `kubectl get -o json` then
// spends 0.2-2 s decoding every item and printing it again. The raw body is
// the same List, with one difference: its items carry no kind or apiVersion,
// which `kubectl -o json` fills in. A parser that needs an item's kind gets
// it from which resource it listed.

// kubeListPaths maps each resource name the CLI lists to its API group
// version path. Raw paths skip kubectl's discovery, so the version is
// fixed here; a CRD that changes its served version needs its row changed.
var kubeListPaths = map[string]string{
	"namespaces":                          "/api/v1",
	"nodes":                               "/api/v1",
	"pods":                                "/api/v1",
	"services":                            "/api/v1",
	"secrets":                             "/api/v1",
	"configmaps":                          "/api/v1",
	"persistentvolumes":                   "/api/v1",
	"persistentvolumeclaims":              "/api/v1",
	"deployments":                         "/apis/apps/v1",
	"statefulsets":                        "/apis/apps/v1",
	"replicasets":                         "/apis/apps/v1",
	"jobs":                                "/apis/batch/v1",
	"cronjobs":                            "/apis/batch/v1",
	"ingresses":                           "/apis/networking.k8s.io/v1",
	"poddisruptionbudgets":                "/apis/policy/v1",
	"priorityclasses":                     "/apis/scheduling.k8s.io/v1",
	"clusters.postgresql.cnpg.io":         "/apis/postgresql.cnpg.io/v1",
	"ippools.crd.projectcalico.org":       "/apis/crd.projectcalico.org/v1",
	"ingressroutes.traefik.io":            "/apis/traefik.io/v1alpha1",
	"middlewares.traefik.io":              "/apis/traefik.io/v1alpha1",
	"externalsecrets.external-secrets.io": "/apis/external-secrets.io/v1",
}

// kubeListPath builds the raw API path that lists resource in ns, or in
// every namespace when ns is "". resource is the plural name, with its
// group for a CRD (ippools.crd.projectcalico.org), as kubeListPaths keys it.
func kubeListPath(ns, resource, labelSelector, fieldSelector string) (string, error) {
	gv, ok := kubeListPaths[resource]
	if !ok {
		return "", fmt.Errorf("kubeListPath: no API path for %q; add it to kubeListPaths", resource)
	}
	plural, _, _ := strings.Cut(resource, ".")
	p := gv
	if ns != "" {
		p += "/namespaces/" + url.PathEscape(ns)
	}
	p += "/" + plural
	q := url.Values{}
	if labelSelector != "" {
		q.Set("labelSelector", labelSelector)
	}
	if fieldSelector != "" {
		q.Set("fieldSelector", fieldSelector)
	}
	if len(q) > 0 {
		p += "?" + q.Encode()
	}
	return p, nil
}

// kubeListArgv is the kubectl argv for kubeListPath.
func kubeListArgv(ns, resource, labelSelector, fieldSelector string) ([]string, error) {
	p, err := kubeListPath(ns, resource, labelSelector, fieldSelector)
	if err != nil {
		return nil, err
	}
	return []string{"get", "--raw", p}, nil
}

// kubeList lists resource as JSON through the API's raw path. A missing
// resource type is errMtNotFound, as with mtRunKubectl.
func kubeList(ctx context.Context, ns, resource, labelSelector, fieldSelector string) ([]byte, error) {
	argv, err := kubeListArgv(ns, resource, labelSelector, fieldSelector)
	if err != nil {
		return nil, err
	}
	var out strings.Builder
	if err := mtRunKubectl(ctx, argv, nil, &out); err != nil {
		return nil, err
	}
	return []byte(out.String()), nil
}

// kubeParallel runs fs at once, each with a context that ends when the
// first of them fails, and returns that first error. When the API server
// is unreachable, the failing reads stop together instead of each waiting
// out its own connect.
func kubeParallel(ctx context.Context, fs ...func(context.Context) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var once sync.Once
	var first error
	var wg sync.WaitGroup
	for _, f := range fs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := f(ctx); err != nil {
				once.Do(func() {
					first = err
					cancel()
				})
			}
		}()
	}
	wg.Wait()
	return first
}
