package main

import (
	"context"
	"errors"
	"fmt"
	"strings"
)

// mtPrewindowSQL lists every database prewindowName ever wrote:
// <db>_prewindow_<YYYYMMDD>t<HHMMSS>, maybe with _<n>.
const mtPrewindowSQL = `SELECT datname FROM pg_database WHERE datname ~ '_prewindow_[0-9]{8}t[0-9]{6}(_[0-9]+)?$' ORDER BY 1;
`

// mtPurge deletes what windows leave behind on purpose (spec 005
// purge.explicit): every <db>_prewindow_* database on Sofia, found by the
// name prewindowName writes, and the island data on the Precision. It
// refuses while a window is open, because the island data is then the live
// copy. It builds no Twin: the name alone finds the databases.
//
// The databases go first, since they need only Sofia. end leaves the
// Precision off, so an unreachable Precision is not an error: its island
// data stays, and the next start wipes it (island-base wipes on a new
// window stamp).
func mtPurge(ctx context.Context, env mtWindowEnv) error {
	st, err := env.Marker.Read(ctx)
	if err != nil {
		return fmt.Errorf("read the window marker: %w", err)
	}
	if st.VaultActive || st.KVActive {
		return fmt.Errorf("a maintenance window is open (Vault %t, Workers KV %t): run `homelab maintenance end` or `abort` first", st.VaultActive, st.KVActive)
	}
	s := &mtSession{env: env, list: env.List, win: &mtWindow{Apps: map[string]mtAppState{}}}
	out, err := s.sofiaSQL(ctx, "postgres", mtPrewindowSQL)
	if err != nil {
		return err
	}
	for _, name := range strings.Fields(out) {
		if _, err := s.sofiaSQL(ctx, "postgres", fmt.Sprintf("DROP DATABASE %s;\n", mtIdent(name))); err != nil {
			return err
		}
		fmt.Fprintf(env.Out, "Dropped database %s.\n", name)
	}
	node := s.list.Precision.Node
	_, err = s.nodeRun(ctx, "rm", "-rf", mtIslandRoot)
	var unreachable *mtNodeUnreachable
	switch {
	case errors.As(err, &unreachable):
		fmt.Fprintf(env.Out, "%v\n%s stays on %s. The next `homelab maintenance start` wipes it.\n", unreachable, mtIslandRoot, node)
	case err != nil:
		return fmt.Errorf("delete %s on %s: %w", mtIslandRoot, node, err)
	default:
		fmt.Fprintf(env.Out, "Deleted %s on %s.\n", mtIslandRoot, node)
	}
	return nil
}
