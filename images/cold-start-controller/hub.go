package main

// hubDrift compares each namespace's hub annotation with the graph
// (priority.hub). A namespace labelled 1-critical with at least 20
// transitive dependents should carry it; no other should. It returns the
// namespaces where the two differ, each mapped to what it should be. A
// namespace counts as annotated only when the value is "true", the same test
// the Kyverno priority policy makes. Terraform declares the annotation, so
// the controller only reports the difference (alert.hub-drift).
func hubDrift(nss map[string]nsInfo, d depGraph) map[string]bool {
	out := map[string]bool{}
	for name, ns := range nss {
		want := ns.Labelled == groupCritical && d.dependents(name) >= hubThreshold
		if has := ns.Annotations[annHub] == "true"; has != want {
			out[name] = want
		}
	}
	return out
}
