package main

import "fmt"

func edgesCommands() []Command {
	return []Command{
		{Path: []string{"edges"}, Tier: TierRead,
			Summary: "who-talks-to-whom trail: edges [--ns|--src|--dst|--peers-of N] [--new-since 24h] [--denied] [--json] [--limit N] | edges --dependents SVC [--hops 1-3] [--json]",
			Run:     edgesRun},
	}
}

// edgesRun renders the filter flags to SQL and runs it read-only against the
// goldmane_edges CNPG DB via the dbaas primary pod (same exec path as `k8s db`).
func edgesRun(args []string) error {
	for _, a := range args {
		if a == "-h" || a == "--help" {
			fmt.Print(edgesUsage())
			return nil
		}
	}
	o, err := parseEdgesArgs(args)
	if err != nil {
		return fmt.Errorf("%w\n\n%s", err, edgesUsage())
	}
	if o.dependents != "" {
		return dependentsRun(o)
	}
	sql, err := buildEdgesQuery(o)
	if err != nil {
		return err
	}
	// The pod behind the apps' `postgresql` Service (see planDBExec).
	pod, err := resolveServicePod("dbaas", "postgresql")
	if err != nil {
		return fmt.Errorf("could not resolve the Postgres primary pod: %v", err)
	}
	exec := []string{"exec", pod, "-c", "postgres", "--", "psql", "-U", "postgres", "-d", "goldmane_edges"}
	if o.asJSON {
		exec = append(exec, "-tAc", sql) // raw tuple → the JSON array
	} else {
		exec = append(exec, "-P", "pager=off", "-c", sql) // aligned table for humans
	}
	return kubectlStream("dbaas", exec...)
}

func edgesUsage() string {
	return `homelab edges — query the who-talks-to-whom trail (goldmane_edges, ADR-0014)

Usage: homelab edges [filters]

Filters (AND-combined; namespace values are validated to the k8s name charset):
  --ns NAME         edges touching NAME (either direction)
  --src NAME        edges where source namespace = NAME
  --dst NAME        edges where destination namespace = NAME
  --peers-of NAME   distinct peer namespaces of NAME (both directions)
  --new-since SPEC  first seen since SPEC: a duration (24h, 7d, 30m, 90s) or a date (YYYY-MM-DD)
  --denied          only denied (action='deny') edges — blocked / lateral-movement attempts
  --json            output a JSON array (for agents/pipelines)
  --limit N         cap rows (default 200)

Dependents (reads the service graph over HTTP, not psql; no other filter combines with it):
  --dependents SVC  Services that depend on SVC: one row per Dependent with its
                    hop, edge kinds (declared, live, observed) and via
  --hops N          also walk N hops out, 1 to 3 (default 1)
  --json            the same rows as JSON
  Graph URL: $SERVICE_GRAPH_URL, default https://service-graph.viktorbarzin.me/v1/graph

Examples:
  homelab edges --ns immich                # everything immich talks to / is talked to by
  homelab edges --peers-of authentik       # authentik's peer namespaces
  homelab edges --src recruiter-responder  # that namespace's egress peers
  homelab edges --new-since 24h            # edges first seen in the last day
  homelab edges --denied --json            # blocked flows, machine-readable
  homelab edges --dependents dbaas --hops 2  # blast radius of dbaas (ADR-0064)

Read-only SELECT against CNPG DB goldmane_edges via the dbaas primary pod.
`
}
