package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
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

// kubeBuiltinPaths maps each built-in resource the CLI lists to its GA
// group version. Kubernetes keeps a GA v1 for the life of the major version.
var kubeBuiltinPaths = map[string]string{
	"namespaces":             "/api/v1",
	"nodes":                  "/api/v1",
	"pods":                   "/api/v1",
	"services":               "/api/v1",
	"secrets":                "/api/v1",
	"configmaps":             "/api/v1",
	"persistentvolumes":      "/api/v1",
	"persistentvolumeclaims": "/api/v1",
	"deployments":            "/apis/apps/v1",
	"statefulsets":           "/apis/apps/v1",
	"replicasets":            "/apis/apps/v1",
	"jobs":                   "/apis/batch/v1",
	"cronjobs":               "/apis/batch/v1",
	"ingresses":              "/apis/networking.k8s.io/v1",
	"poddisruptionbudgets":   "/apis/policy/v1",
	"priorityclasses":        "/apis/scheduling.k8s.io/v1",
}

// kubeAPI resolves list paths and runs the lists. A CRD resource, named
// "<plural>.<group>" (middlewares.traefik.io), lists at its group's
// preferred version, the one `kubectl get` uses. It comes from one `/apis`
// discovery read per kubeAPI, made the first time a CRD is listed, so an
// add-on upgrade that moves its served version needs no change here.
type kubeAPI struct {
	run func(ctx context.Context, argv []string, stdin io.Reader, stdout io.Writer) error

	mu     sync.Mutex
	groups map[string]string // group -> preferred group/version
}

// kubeLive is the kubeAPI over the kubectl binary and the ambient kubeconfig.
var kubeLive = &kubeAPI{run: mtRunKubectl}

func (a *kubeAPI) get(ctx context.Context, path string) ([]byte, error) {
	var out bytes.Buffer
	if err := a.run(ctx, []string{"get", "--raw", path}, nil, &out); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// groupVersion is the preferred "<group>/<version>" of an API group.
func (a *kubeAPI) groupVersion(ctx context.Context, group string) (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.groups == nil {
		raw, err := a.get(ctx, "/apis")
		if err != nil {
			return "", fmt.Errorf("API discovery: %w", err)
		}
		var l struct {
			Groups []struct {
				Name             string `json:"name"`
				PreferredVersion struct {
					GroupVersion string `json:"groupVersion"`
				} `json:"preferredVersion"`
			} `json:"groups"`
		}
		if err := json.Unmarshal(raw, &l); err != nil {
			return "", fmt.Errorf("API discovery: %w", err)
		}
		a.groups = map[string]string{}
		for _, g := range l.Groups {
			a.groups[g.Name] = g.PreferredVersion.GroupVersion
		}
	}
	gv, ok := a.groups[group]
	if !ok {
		return "", fmt.Errorf("API group %s is not served: %w", group, errMtNotFound)
	}
	return gv, nil
}

// listPath builds the raw API path that lists resource in ns, or in every
// namespace when ns is "".
func (a *kubeAPI) listPath(ctx context.Context, ns, resource, labelSelector, fieldSelector string) (string, error) {
	plural, group, isCRD := strings.Cut(resource, ".")
	p, ok := kubeBuiltinPaths[resource]
	switch {
	case ok:
	case isCRD:
		gv, err := a.groupVersion(ctx, group)
		if err != nil {
			return "", err
		}
		p = "/apis/" + gv
	default:
		return "", fmt.Errorf("no API path for %q: name a CRD as <plural>.<group>, or add a built-in to kubeBuiltinPaths", resource)
	}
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

// list lists resource as JSON through the API's raw path. A missing
// resource type is errMtNotFound, as with mtRunKubectl.
func (a *kubeAPI) list(ctx context.Context, ns, resource, labelSelector, fieldSelector string) ([]byte, error) {
	p, err := a.listPath(ctx, ns, resource, labelSelector, fieldSelector)
	if err != nil {
		return nil, err
	}
	return a.get(ctx, p)
}

// kubeList lists through kubeLive.
func kubeList(ctx context.Context, ns, resource, labelSelector, fieldSelector string) ([]byte, error) {
	return kubeLive.list(ctx, ns, resource, labelSelector, fieldSelector)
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
