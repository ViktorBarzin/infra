package main

import (
	"context"
	"io"
	"strings"
	"testing"
)

// A cluster-wide list goes to the API's raw path. `kubectl get -o json`
// spends 0.2-2 s per list re-encoding what the API answered in 10-100 ms,
// and a wrong group or version here lists nothing.
func TestKubeList_rawPath(t *testing.T) {
	var got []string
	k := mtKubectl{run: func(_ context.Context, argv []string, _ io.Reader, _ io.Writer) error {
		got = append(got, strings.Join(argv, " "))
		return nil
	}}
	ctx := context.Background()
	for _, c := range []struct{ ns, resource, selector string }{
		{"", "deployments", ""},
		{"shop", "pods", "app=shop,tier!=db"},
		{"", "ippools.crd.projectcalico.org", ""},
		{"", "middlewares.traefik.io", ""},
	} {
		if _, err := k.List(ctx, c.ns, c.resource, c.selector); err != nil {
			t.Fatal(err)
		}
	}
	want := []string{
		"get --raw /apis/apps/v1/deployments",
		"get --raw /api/v1/namespaces/shop/pods?labelSelector=app%3Dshop%2Ctier%21%3Ddb",
		"get --raw /apis/crd.projectcalico.org/v1/ippools",
		"get --raw /apis/traefik.io/v1alpha1/middlewares",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("argv:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if _, err := k.List(ctx, "", "widgets.example.com", ""); err == nil {
		t.Fatal("an unknown resource must fail, not list something else")
	}
}
