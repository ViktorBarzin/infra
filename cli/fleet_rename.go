package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"time"
)

// homelab fleet rename <old> <new>: give a Site a new slug end to end
// (docs/architecture/ha-fleet.md, "Renaming a Site"). The Box's own names
// and bundle, its tailnet node, the Terraform state, the site list, the
// repo, tunnel, DNS name and secrets (one apply), the boot server entry and
// the Recovery key all move to the new slug; Home Assistant is not touched.
//
// The site list carries the progress. Step 2 marks the old entry with
// renaming_to, which stops every other apply (applyFleet here, the stack's
// precondition everywhere else) while the state and the list disagree.
// Step 6 moves the entry to the new slug with renamed_from and no mark;
// step 11 drops renamed_from. Every step checks whether it is done and skips
// itself, so a rename that stopped is finished by the same command again.

const (
	// The address may be down while the tunnel and DNS name change.
	fleetRenameWait       = 3 * time.Minute
	fleetRenameOpsTimeout = 60 * time.Second
	fleetRenameRepoOwner  = "ha-fleet"
)

// A state address keyed by a string, such as forgejo_repository.site["a1"].
var fleetStateKeyRe = regexp.MustCompile(`^(.+)\["([^"]+)"\]$`)

// fleetRenameRefused is a rename refused before any change.
func fleetRenameRefused(old, next, format string, a ...any) error {
	return fmt.Errorf("cannot rename %s to %s: %s; nothing changed", old, next, fmt.Sprintf(format, a...))
}

// fleetRenameBlock refuses while a site is being renamed, naming the rename
// and the command that finishes it. After step 6 other changes run, except
// one that brings the old slug back before step 11: its Recovery key would
// land where step 11 checks and destroys the renamed Box's.
func fleetRenameBlock(sites map[string]fleetSite) error {
	for _, slug := range sortedKeys(sites) {
		if to := sites[slug].RenamingTo; to != "" {
			return fmt.Errorf("a rename of %s to %s is unfinished; finish it with homelab fleet rename %s %s", slug, to, slug, to)
		}
	}
	for _, slug := range sortedKeys(sites) {
		if from := sites[slug].RenamedFrom; from != "" {
			if _, back := sites[from]; back {
				return fmt.Errorf("site %s was renamed to %s and that rename is unfinished; finish it with homelab fleet rename %s %s before you use the slug %s again", from, slug, from, slug, from)
			}
		}
	}
	return nil
}

// fleetRenameConflict refuses a rename of old to next that would cross
// another unfinished rename: one still marked (steps 2 to 6), or one past
// step 6 that would lose its renamed_from or get its old slug back. Its
// Recovery keys stay under its old slug until its step 11, so a Site that
// took that slug would merge its key into them, and the stack refuses a list
// that holds a renamed_from slug again.
func fleetRenameConflict(sites map[string]fleetSite, old, next string) error {
	for _, slug := range sortedKeys(sites) {
		s := sites[slug]
		if to := s.RenamingTo; to != "" && slug != old {
			return fmt.Errorf("a rename of %s to %s is unfinished; finish it with homelab fleet rename %s %s", slug, to, slug, to)
		}
		from := s.RenamedFrom
		if from == "" || (slug == next && from == old) {
			continue
		}
		if from == next || slug == old {
			return fmt.Errorf("a rename of %s to %s is unfinished; finish it with homelab fleet rename %s %s first", from, slug, from, slug)
		}
	}
	return nil
}

func parseFleetRenameArgs(args []string) (old, next string, err error) {
	var pos []string
	for _, a := range args {
		if strings.HasPrefix(a, "-") {
			return "", "", fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		pos = append(pos, a)
	}
	if len(pos) != 2 {
		return "", "", fmt.Errorf("usage: homelab fleet rename <old slug> <new slug>")
	}
	return pos[0], pos[1], nil
}

// fleetRenamer is one run of a rename.
type fleetRenamer struct {
	e         fleetEnv
	old, next string
	creds     fleetCreds
	site      fleetSite // the entry, under either slug
	resumed   bool      // the site list already holds the new slug: steps 2 to 6 are done
	node      headscaleNode
	claimed   bool
	answer    int  // the status code the new address answered in step 9
	finished  bool // every step ran in an earlier run: nothing to do
}

type fleetRenameStep struct {
	name string
	// run does the step, or reports it was already done.
	run func() (done bool, err error)
}

func fleetRename(e fleetEnv, old, next string) error {
	r := &fleetRenamer{e: e, old: old, next: next}
	if err := r.check(); err != nil {
		return err
	}
	if r.finished {
		fmt.Fprintf(e.stdout, "%s: already renamed to %s; every step is done\n", old, next)
		return nil
	}
	defer r.release()
	steps := []fleetRenameStep{
		{"find the Box", r.findBox},
		{"mark the rename", r.mark},
		{"rename the Box", r.renameBox},
		{"rename the tailnet node", r.renameNode},
		{"move the Terraform state", r.moveState},
		{"write the site list", r.writeSites},
		{"apply " + fleetStack, r.apply},
		{"rename the boot server entry", r.renameBootEntry},
		{"wait for the new address", r.waitPublic},
		{"clear the Box's previous repo", r.clearPrev},
		{"remove the old copies", r.cleanUp},
	}
	for i, s := range steps {
		n := i + 1
		if r.resumed && n >= 2 && n <= 6 {
			e.logf("rename %s: step %d (%s): done in an earlier run", old, n, s.name)
			continue
		}
		done, err := s.run()
		if err != nil {
			fmt.Fprintf(e.stdout, "%s: failed at step %d (%s): %v\n", old, n, s.name, err)
			fmt.Fprintln(e.stdout, "run the same command again to finish")
			return fmt.Errorf("the rename of %s to %s stopped at step %d", old, next, n)
		}
		if done {
			e.logf("rename %s: step %d (%s): already done", old, n, s.name)
		} else {
			e.logf("rename %s: step %d (%s): done", old, n, s.name)
		}
	}
	host := r.site.live().hostname(next)
	if r.answer == http.StatusOK {
		fmt.Fprintf(e.stdout, "%s: renamed to %s; https://%s answers\n", old, next, host)
	} else {
		fmt.Fprintf(e.stdout, "%s: renamed to %s; https://%s reaches the Box, but its Home Assistant does not answer (%d), as before the rename\n", old, next, host, r.answer)
	}
	// The GitHub copy follows the repo, outside the numbered steps: a
	// failure is only a warning, which fleet mirror <new> finishes.
	e.mirrorFleetSite(next, old)
	return nil
}

// check refuses a rename that cannot start or resume, before any change.
func (r *fleetRenamer) check() error {
	old, next := r.old, r.next
	if err := validateFleetSlug(old); err != nil {
		return fleetRenameRefused(old, next, "%v", err)
	}
	if err := validateFleetSlug(next); err != nil {
		return fleetRenameRefused(old, next, "the new %v", err)
	}
	if old == next {
		return fleetRenameRefused(old, next, "the new slug is the current one")
	}
	creds, err := readFleetCreds(r.e.kv)
	if err != nil {
		return fleetRenameRefused(old, next, "%v", err)
	}
	r.creds = creds
	sites, _, err := readFleetSites(r.e.kv)
	if err != nil {
		return fleetRenameRefused(old, next, "%v", err)
	}
	oldSite, hasOld := sites[old]
	newSite, hasNew := sites[next]
	switch {
	case !hasOld && !hasNew:
		return fleetRenameRefused(old, next, "site %s is not in the site list", old)
	case hasOld && hasNew:
		return fleetRenameRefused(old, next, "site %s is already in the site list; pick a slug no Site uses", next)
	case hasNew && newSite.RenamedFrom == "":
		renamed, err := r.renamedEarlier(newSite)
		if err != nil {
			return fleetRenameRefused(old, next, "site %s is already in the site list, and the boot server could not say whether it was renamed from %s: %v", next, old, err)
		}
		if !renamed {
			return fleetRenameRefused(old, next, "site %s is already in the site list and the list does not record it as renamed from %s; pick a slug no Site uses", next, old)
		}
		r.finished = true
		return nil
	case hasNew && newSite.RenamedFrom != old:
		return fleetRenameRefused(old, next, "site %s is already in the site list and the list does not record it as renamed from %s; pick a slug no Site uses", next, old)
	case hasOld && oldSite.RenamingTo != "" && oldSite.RenamingTo != next:
		return fleetRenameRefused(old, next, "a rename of %s to %s is unfinished; finish it with homelab fleet rename %s %s", old, oldSite.RenamingTo, old, oldSite.RenamingTo)
	}
	if err := fleetRenameConflict(sites, old, next); err != nil {
		return fleetRenameRefused(old, next, "%v", err)
	}
	r.site, r.resumed = oldSite, hasNew
	if hasNew {
		r.site = newSite
	}
	if n := len(r.site.Tunnels); n > 1 {
		return fleetRenameRefused(old, next, "the Site has %d tunnels, so a domain move is unfinished; finish it by running the same homelab fleet domain command again", n)
	}
	return nil
}

// renamedEarlier reports whether site, listed under the new slug without
// renamed_from, is the end of this very rename: step 11 cleared the field,
// and the boot server's newest "renamed" event of its Box is old -> new. A
// rerun of a finished rename (from the fleet manager's Finish button, or a
// worker that stopped after the last write) then succeeds without a change.
func (r *fleetRenamer) renamedEarlier(site fleetSite) (bool, error) {
	events, err := r.e.bootEvents(r.creds, site.Serial)
	if err != nil {
		return false, err
	}
	for _, ev := range events {
		if ev.Kind == "renamed" {
			return ev.Detail != nil && *ev.Detail == r.old+" -> "+r.next, nil
		}
	}
	return false, nil
}

// release drops the presence claim of step 5 on every exit.
func (r *fleetRenamer) release() {
	if !r.claimed {
		return
	}
	if _, err := r.e.homelab(false, "release", "stack:"+fleetStack); err != nil {
		r.e.logf("could not release the presence claim stack:%s: %v", fleetStack, err)
	}
	r.claimed = false
}

// 1. The Box answers fleet-ops status over the tailnet, as fleet-<old> or
// fleet-<new>. Every run stops here when it does not, a rename that
// started too: step 7 renames the repo, and a Box that did not take step 3
// could no longer fetch its Site config.
func (r *fleetRenamer) findBox() (bool, error) {
	return false, r.reachBox()
}

func (r *fleetRenamer) reachBox() error {
	nodes, err := r.e.headscaleNodes(r.creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	n, ok := siteNode(nodes, r.old, r.next)
	if !ok {
		return fmt.Errorf("the Box could not be reached: Headscale has no node fleet-%s or fleet-%s", r.old, r.next)
	}
	r.node = n
	if !n.Online || n.ipv4() == "" {
		return fmt.Errorf("the Box could not be reached: its node %s is offline on the tailnet", n.GivenName)
	}
	var status fleetOpsStatus
	if err := r.e.fleetOps(n.ipv4(), "status", "", fleetStatusTimeout, &status); err != nil {
		return fmt.Errorf("the Box could not be reached: %w", err)
	}
	if err := status.check(); err != nil {
		return fmt.Errorf("the Box could not be reached: fleet-ops status: %w", err)
	}
	return r.e.probeFleetRename(n.ipv4())
}

// probeFleetRename checks, before the mark, that the Box has the rename
// verb: a Box on a Release from before it would stop the rename at step 3
// with every apply in the fleet refused. It sends an empty request, which
// the verb refuses with "nothing changed"; the forced command or fleet-ops of
// an older Release answers with its list of verbs instead.
func (e fleetEnv) probeFleetRename(host string) error {
	var out struct{}
	err := e.fleetOps(host, "rename", "{}\n", fleetStatusTimeout, &out)
	if err != nil && strings.Contains(err.Error(), "fleet-ops: rename: ") && strings.Contains(err.Error(), "nothing changed") {
		return nil
	}
	if err == nil {
		return errors.New("fleet-ops rename accepted an empty request, so the Box's Release is not one this CLI knows")
	}
	return fmt.Errorf("the Box runs a Release without fleet-ops rename (%v); wait for its next good apply config, then run the same command again", err)
}

// 2. Mark the old entry with renaming_to, then copy the Recovery key.
func (r *fleetRenamer) mark() (bool, error) {
	sites, ver, err := readFleetSites(r.e.kv)
	if err != nil {
		return false, err
	}
	site, ok := sites[r.old]
	if !ok {
		return false, fmt.Errorf("site %s left the site list while this ran", r.old)
	}
	if err := fleetRenameConflict(sites, r.old, r.next); err != nil {
		return false, fmt.Errorf("the site list changed while this ran: %w", err)
	}
	// The backup store keeps the id the Site was added with, so Home
	// Assistant's backup location survives the rename.
	done := site.RenamingTo == r.next && site.StoreID != ""
	if !done {
		site.RenamingTo = r.next
		site.StoreID = site.storeID(r.old)
		sites[r.old] = site
		if err := putFleetSites(r.e.kv, sites, ver); err != nil {
			return false, err
		}
		r.site = site
	}
	copied, err := r.copyRecovery()
	if err != nil {
		return false, err
	}
	return done && !copied, nil
}

// copyRecovery copies the Recovery keys of the old slug to the new one with
// a check-and-set write and reads them back. It reports whether it wrote.
// No old keys is fine: there is nothing to copy.
func (r *fleetRenamer) copyRecovery() (bool, error) {
	kv := r.e.kv
	oldPath, newPath := fleetRecoveryPrefix+r.old, fleetRecoveryPrefix+r.next
	oldKeys, _, err := kv.Get(oldPath)
	if errors.Is(err, errFleetNotFound) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("reading %s: %w", oldPath, err)
	}
	newKeys, ver, err := kv.Get(newPath)
	switch {
	case errors.Is(err, errFleetNotFound):
		newKeys = map[string]string{}
	case err != nil:
		return false, fmt.Errorf("reading %s: %w", newPath, err)
	}
	wrote := false
	merged := map[string]string{}
	for serial, key := range newKeys {
		merged[serial] = key
	}
	for serial, key := range oldKeys {
		cur, ok := newKeys[serial]
		switch {
		case !ok:
			merged[serial] = key
			wrote = true
		case cur != key:
			return false, fmt.Errorf("%s holds a different Recovery key for %s than %s; a Box may use either, so stopping", newPath, serial, oldPath)
		}
	}
	if wrote {
		if err := kv.PutCAS(newPath, merged, ver); err != nil {
			return false, fmt.Errorf("writing %s: %w", newPath, err)
		}
	}
	return wrote, r.recoveryCopied(oldKeys)
}

// recoveryCopied reads the new Recovery key path back and checks it holds
// every old key.
func (r *fleetRenamer) recoveryCopied(oldKeys map[string]string) error {
	newPath := fleetRecoveryPrefix + r.next
	got, _, err := r.e.kv.Get(newPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s back: %w", newPath, err)
	}
	for serial, key := range oldKeys {
		if got[serial] != key {
			return fmt.Errorf("%s does not read back the Recovery key for %s", newPath, serial)
		}
	}
	return nil
}

// fleetRepoFor is the site repo URL of slug, in the form of base, the repo
// URL of the slug base belongs to.
func fleetRepoFor(base, baseSlug, slug string) (string, error) {
	suffix := "/" + fleetRenameRepoOwner + "/site-" + baseSlug + ".git"
	prefix, ok := strings.CutSuffix(base, suffix)
	if !ok || !strings.HasPrefix(prefix, "ssh://git@") {
		return "", fmt.Errorf("the site repo URL %q is not ssh://git@<host>%s", base, suffix)
	}
	return prefix + "/" + fleetRenameRepoOwner + "/site-" + slug + ".git", nil
}

// fleetRenameInput is what `fleet-ops rename` reads on stdin.
type fleetRenameInput struct {
	Slug            string `json:"slug"`
	Hostname        string `json:"hostname"`
	SiteRepoSSH     string `json:"site_repo_ssh"`
	SiteRepoSSHPrev string `json:"site_repo_ssh_prev,omitempty"`
}

func (r *fleetRenamer) boxRename(in fleetRenameInput) error {
	raw, err := json.Marshal(in)
	if err != nil {
		return err
	}
	var out struct {
		Slug string `json:"slug"`
	}
	if err := r.e.fleetOps(r.node.ipv4(), "rename", string(raw)+"\n", fleetRenameOpsTimeout, &out); err != nil {
		return err
	}
	if out.Slug != in.Slug {
		return fmt.Errorf("fleet-ops rename printed slug %q, want %q", out.Slug, in.Slug)
	}
	return nil
}

// 3. The Box takes the new slug, hostname and repo URL, and keeps the old
// repo URL to fetch from until the repo is renamed.
func (r *fleetRenamer) renameBox() (bool, error) {
	sitePath := fleetVaultPrefix + r.old
	d, _, err := r.e.kv.Get(sitePath)
	if err != nil {
		return false, fmt.Errorf("reading %s: %w", sitePath, err)
	}
	prev := d["site_repo_ssh"]
	repo, err := fleetRepoFor(prev, r.old, r.next)
	if err != nil {
		return false, err
	}
	return false, r.boxRename(fleetRenameInput{Slug: r.next, Hostname: r.site.live().hostname(r.next), SiteRepoSSH: repo, SiteRepoSSHPrev: prev})
}

// 4. The Box's node gets the given name fleet-<new>; offline fleet-<old>
// nodes an earlier install left behind are deleted.
func (r *fleetRenamer) renameNode() (bool, error) {
	nodes, err := r.e.headscaleNodes(r.creds)
	if err != nil {
		return false, fmt.Errorf("listing Headscale nodes: %w", err)
	}
	if r.node.ID == "" {
		// Step 1 did not reach Headscale, or found no node: look again.
		n, ok := siteNode(nodes, r.old, r.next)
		if !ok {
			r.e.logf("rename %s: Headscale has no node fleet-%s or fleet-%s, so none to rename", r.old, r.old, r.next)
			return true, nil
		}
		r.node = n
	}
	want := "fleet-" + r.next
	done := true
	found := false
	for _, n := range nodes {
		if n.ID != r.node.ID {
			continue
		}
		found = true
		if n.GivenName != want {
			if _, err := r.e.renameHeadscaleNode(r.creds, n.ID, want); err != nil {
				return false, err
			}
			done = false
		}
	}
	if !found {
		return false, fmt.Errorf("the Box's Headscale node %s (id %s) is gone", r.node.GivenName, r.node.ID)
	}
	for _, n := range siteNodes(nodes, r.old, "") {
		if n.ID == r.node.ID {
			continue
		}
		if n.Online {
			return false, fmt.Errorf("another node named fleet-%s (id %s) is online; power that machine off and run the same command again", r.old, n.ID)
		}
		if err := r.e.deleteHeadscaleNode(r.creds, n.ID); err != nil {
			return false, err
		}
		r.e.logf("rename %s: deleted the offline Headscale node %s (id %s) an earlier install left", r.old, n.GivenName, n.ID)
		done = false
	}
	return done, nil
}

// fleetStateMoves maps each state address keyed by old or old/<gen> to its
// address under next. The site.yml file is removed instead (empty target):
// its provider would destroy it through the repo's old name, which Forgejo
// answers with a redirect, so the apply recreates it under the new key.
func fleetStateMoves(addrs []string, old, next string) [][2]string {
	var out [][2]string
	for _, a := range addrs {
		m := fleetStateKeyRe.FindStringSubmatch(strings.TrimSpace(a))
		if m == nil {
			continue
		}
		key := m[2]
		var to string
		if key == old {
			to = next
		} else if gen, ok := strings.CutPrefix(key, old+"/"); ok && gen != "" && strings.Trim(gen, "0123456789") == "" {
			to = next + "/" + gen
		} else {
			continue
		}
		target := m[1] + `["` + to + `"]`
		if strings.HasPrefix(m[1], "gitea_repository_file.") {
			target = ""
		}
		out = append(out, [2]string{m[0], target})
	}
	return out
}

func (r *fleetRenamer) stateList() ([]string, error) {
	out, err := r.e.homelab(true, "tf", "state", fleetStack, "list")
	if err != nil {
		return nil, fmt.Errorf("homelab tf state %s list: %w", fleetStack, err)
	}
	return strings.Split(out, "\n"), nil
}

// 5. Every state address keyed by the old slug moves to the new key, under
// the stack's presence claim, which holds until the apply of step 7.
func (r *fleetRenamer) moveState() (bool, error) {
	if !r.claimed {
		if _, err := r.e.homelab(false, "claim", "stack:"+fleetStack, "--purpose",
			"homelab fleet rename "+r.old+" "+r.next+": moving the state to the new slug"); err != nil {
			return false, fmt.Errorf("presence claim stack:%s: %w", fleetStack, err)
		}
		r.claimed = true
	}
	addrs, err := r.stateList()
	if err != nil {
		return false, err
	}
	moves := fleetStateMoves(addrs, r.old, r.next)
	for _, m := range moves {
		args := []string{"tf", "state", fleetStack, "mv", m[0], m[1]}
		if m[1] == "" {
			args = []string{"tf", "state", fleetStack, "rm", m[0]}
		}
		if _, err := r.e.homelab(false, args...); err != nil {
			return false, fmt.Errorf("homelab %s: %w", strings.Join(args, " "), err)
		}
	}
	if addrs, err = r.stateList(); err != nil {
		return false, err
	}
	if left := fleetStateMoves(addrs, r.old, r.next); len(left) > 0 {
		return false, fmt.Errorf("the state still has %s", left[0][0])
	}
	return len(moves) == 0, nil
}

// 6. The site list holds the entry under the new slug, with renamed_from
// and without the mark, so applies may run again.
func (r *fleetRenamer) writeSites() (bool, error) {
	sites, ver, err := readFleetSites(r.e.kv)
	if err != nil {
		return false, err
	}
	site, ok := sites[r.old]
	if !ok || site.RenamingTo != r.next {
		return false, fmt.Errorf("site %s is no longer marked as renaming to %s", r.old, r.next)
	}
	if _, taken := sites[r.next]; taken {
		return false, fmt.Errorf("site %s appeared in the site list while this ran", r.next)
	}
	site.RenamingTo, site.RenamedFrom = "", r.old
	delete(sites, r.old)
	sites[r.next] = site
	if err := putFleetSites(r.e.kv, sites, ver); err != nil {
		return false, err
	}
	r.site, r.resumed = site, true
	return false, nil
}

// 7. The apply renames the repo, the tunnel, the DNS name and the ingress in
// place, and writes the site's secrets under the new slug.
func (r *fleetRenamer) apply() (bool, error) {
	err := r.e.applyFleet("the Box keeps fetching its Site config from either repo name")
	r.release()
	return false, err
}

// 8. The boot server entry takes the new slug and keeps its state. An entry
// that is armed and unclaimed also gets a new bundle, as a tunnel rotation
// gives it: the stored one names the old slug, hostname and repo, and a
// Box that claimed it would join the tailnet as fleet-<old> and fetch from a
// repo name Forgejo SSH no longer answers.
func (r *fleetRenamer) renameBootEntry() (bool, error) {
	entries, err := r.e.bootEntries(r.creds)
	if err != nil {
		return false, fmt.Errorf("listing boot server entries: %w", err)
	}
	en, ok := entryFor(entries, r.site.Serial)
	if !ok {
		r.e.logf("rename %s: the boot server has no entry for %s, so nothing to rename there", r.old, r.site.Serial)
		return true, nil
	}
	done := true
	if en.Slug != r.next {
		got, err := r.e.renameBootEntry(r.creds, r.site.Serial, r.next)
		if err != nil {
			return false, err
		}
		if got.Slug != r.next {
			return false, fmt.Errorf("the boot server entry of %s reads slug %q after the change, want %q", r.site.Serial, got.Slug, r.next)
		}
		done = false
	}
	if en.State != fleetEntryArmed {
		return done, nil
	}
	if exp, err := time.Parse(time.RFC3339, en.ExpiresAt); err == nil && !exp.After(r.e.now()) {
		r.e.logf("rename %s: the boot server entry of %s expired on %s, so no Box can claim its bundle", r.old, r.site.Serial, en.ExpiresAt)
		return done, nil
	}
	if err := r.e.rearmFleetSite(r.creds, r.next, r.site, en); err != nil {
		return false, fmt.Errorf("the entry is armed and still has the bundle of %s, and a new one could not be put there: %w", r.old, err)
	}
	r.e.logf("rename %s: new bundle on the boot server for the armed entry of %s", r.old, r.site.Serial)
	return false, nil
}

// 9. The new address reaches the Box. A rename does not touch Home
// Assistant, so a Box whose Home Assistant is down answers 502 from its own
// cloudflared, which only a tunnel that routes the new name gives: Cloudflare
// answers 530 without a tunnel connection and the Box's catch-all 404
// without an ingress rule.
func (r *fleetRenamer) waitPublic() (bool, error) {
	host := r.site.live().hostname(r.next)
	return false, r.e.waitFleetPublicFor(host, "does not answer 200, or 502 from the Box while its Home Assistant is down,", func(code int) bool {
		r.answer = code
		return code == http.StatusOK || code == http.StatusBadGateway
	}, fleetRenameWait)
}

// 10. The repo answers under its new name, so the Box drops the old URL.
func (r *fleetRenamer) clearPrev() (bool, error) {
	name := "site-" + r.next
	ok, err := r.e.forgejoRepoExists(fleetRenameRepoOwner, name)
	if err != nil {
		return false, err
	}
	if !ok {
		return false, fmt.Errorf("the Forgejo repo %s/%s does not exist yet; the Box keeps fetching from the old name", fleetRenameRepoOwner, name)
	}
	sitePath := fleetVaultPrefix + r.next
	d, _, err := r.e.kv.Get(sitePath)
	if err != nil {
		return false, fmt.Errorf("reading %s: %w", sitePath, err)
	}
	if _, err := fleetRepoFor(d["site_repo_ssh"], r.next, r.next); err != nil {
		return false, err
	}
	return false, r.boxRename(fleetRenameInput{Slug: r.next, Hostname: r.site.live().hostname(r.next), SiteRepoSSH: d["site_repo_ssh"]})
}

// 11. The old Recovery key path goes once the new one reads back, and the
// site list drops renamed_from.
func (r *fleetRenamer) cleanUp() (bool, error) {
	done := true
	oldPath := fleetRecoveryPrefix + r.old
	oldKeys, _, err := r.e.kv.Get(oldPath)
	switch {
	case errors.Is(err, errFleetNotFound):
	case err != nil:
		return false, fmt.Errorf("reading %s: %w", oldPath, err)
	default:
		if err := r.recoveryCopied(oldKeys); err != nil {
			return false, err
		}
		if err := r.e.kv.Destroy(oldPath); err != nil {
			return false, fmt.Errorf("destroying %s: %w", oldPath, err)
		}
		done = false
	}
	sites, ver, err := readFleetSites(r.e.kv)
	if err != nil {
		return false, err
	}
	site, ok := sites[r.next]
	if !ok {
		return false, fmt.Errorf("site %s left the site list while this ran", r.next)
	}
	if site.RenamedFrom != "" {
		site.RenamedFrom = ""
		sites[r.next] = site
		if err := putFleetSites(r.e.kv, sites, ver); err != nil {
			return false, err
		}
		done = false
	}
	return done, nil
}
