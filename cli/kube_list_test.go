package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// fakeAPIServer is an API server that serves traefik.io at v1, not the
// v1alpha1 the live cluster serves today, and no calico group. It records
// every request.
func fakeAPIServer(t *testing.T) (*kubeAPI, func() []string) {
	t.Helper()
	if _, err := exec.LookPath("kubectl"); err != nil {
		t.Skip("kubectl not on PATH")
	}
	var mu sync.Mutex
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.URL.RequestURI())
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/apis":
			_, _ = w.Write([]byte(`{"kind":"APIGroupList","groups":[
				{"name":"apps","preferredVersion":{"groupVersion":"apps/v1","version":"v1"}},
				{"name":"traefik.io","preferredVersion":{"groupVersion":"traefik.io/v1","version":"v1"}}]}`))
		case "/apis/traefik.io/v1/middlewares":
			_, _ = w.Write([]byte(`{"kind":"MiddlewareList","items":[{"metadata":{"namespace":"shop","name":"auth"}}]}`))
		case "/apis/traefik.io/v1/ingressroutes", "/apis/apps/v1/deployments", "/api/v1/namespaces/shop/pods":
			_, _ = w.Write([]byte(`{"kind":"List","items":[]}`))
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"kind":"Status","status":"Failure","reason":"NotFound","code":404}`))
		}
	}))
	t.Cleanup(srv.Close)
	kc := filepath.Join(t.TempDir(), "kubeconfig")
	cfg := "apiVersion: v1\nkind: Config\nclusters:\n- name: fake\n  cluster:\n    server: " + srv.URL +
		"\ncontexts:\n- name: fake\n  context:\n    cluster: fake\n    user: fake\ncurrent-context: fake\nusers:\n- name: fake\n  user: {}\n"
	if err := os.WriteFile(kc, []byte(cfg), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("KUBECONFIG", kc)
	return &kubeAPI{run: mtRunKubectl}, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), seen...)
	}
}

// A CRD lists at the version the cluster serves, read once from discovery,
// so an add-on upgrade that moves its version keeps the list working.
// Built-ins skip discovery.
func TestKubeList_followsServedVersion(t *testing.T) {
	api, seen := fakeAPIServer(t)
	ctx := context.Background()
	for _, c := range []struct{ ns, resource, selector string }{
		{"", "deployments", ""},
		{"shop", "pods", "app=shop,tier!=db"},
		{"", "middlewares.traefik.io", ""},
		{"", "ingressroutes.traefik.io", ""},
	} {
		if _, err := api.list(ctx, c.ns, c.resource, c.selector, ""); err != nil {
			t.Fatalf("list %s: %v", c.resource, err)
		}
	}
	want := []string{
		"/apis/apps/v1/deployments",
		"/api/v1/namespaces/shop/pods?labelSelector=app%3Dshop%2Ctier%21%3Ddb",
		"/apis",
		"/apis/traefik.io/v1/middlewares",
		"/apis/traefik.io/v1/ingressroutes",
	}
	if got := seen(); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("requests:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	out, err := api.list(ctx, "", "middlewares.traefik.io", "", "")
	if err != nil || !strings.Contains(string(out), `"name":"auth"`) {
		t.Fatalf("list body %q %v", out, err)
	}
}

func TestKubeList_missingGroupIsNotFound(t *testing.T) {
	api, _ := fakeAPIServer(t)
	_, err := api.list(context.Background(), "", "ippools.crd.projectcalico.org", "", "")
	if !errors.Is(err, errMtNotFound) {
		t.Fatalf("a group the cluster does not serve must be errMtNotFound: %v", err)
	}
	if _, err := api.list(context.Background(), "", "widgets", "", ""); err == nil {
		t.Fatal("an unknown built-in must fail, not list something else")
	}
}
