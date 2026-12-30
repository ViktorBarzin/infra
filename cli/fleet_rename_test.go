package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

const (
	renameIP     = "100.64.0.21"
	renameSerial = "ABC1234"
	renameHost   = "fleet-site-b.example.test"
)

// renameWorld is a world with one running Site, site-a, whose Box is online.
func renameWorld(t *testing.T) (*fleetWorld, *fakeBox) {
	t.Helper()
	w := newFleetWorld(t)
	box := runningSite(t, w, "site-a", renameSerial, renameIP, "21")
	if _, _, err := w.kv.Get(fleetRecoveryPrefix + "site-a"); err != nil {
		t.Fatalf("the Site has no Recovery key to move: %v", err)
	}
	w.hl.destroyed = nil
	return w, box
}

func (w *fleetWorld) reset() {
	w.hl.calls = nil
	w.stdout.Reset()
	w.stderr.Reset()
}

func homelabCalls(calls [][]string, verb ...string) int {
	n := 0
	for _, c := range calls {
		if len(c) >= len(verb) && reflect.DeepEqual(c[:len(verb)], verb) {
			n++
		}
	}
	return n
}

func renamesWithPrev(box *fakeBox) int {
	n := 0
	for _, in := range box.renames {
		if in.SiteRepoSSHPrev != "" {
			n++
		}
	}
	return n
}

// assertRenamed checks that every part of the fleet holds site-b and none
// holds site-a.
func assertRenamed(t *testing.T, w *fleetWorld, box *fakeBox) {
	t.Helper()
	sites := w.kv.sites(t)
	if _, ok := sites["site-a"]; ok {
		t.Errorf("the site list still holds site-a")
	}
	b, ok := sites["site-b"]
	if !ok {
		t.Fatalf("the site list has no site-b: %v", sites)
	}
	if b.Serial != renameSerial || b.RenamingTo != "" || b.RenamedFrom != "" ||
		!reflect.DeepEqual(b.Tunnels, []fleetTunnel{{Gen: 1, fleetPlace: placeA}}) {
		t.Errorf("site-b = %+v, want the old entry with no rename fields", b)
	}
	if b.StoreID != "site-a" {
		t.Errorf("site-b store_id = %q, want site-a: the backup store keeps the id the Site was added with", b.StoreID)
	}
	if !strings.Contains(w.stdout.String(), "site-a: renamed to site-b; https://"+renameHost+" answers") {
		t.Errorf("stdout = %q", w.stdout.String())
	}
	// The Box: first the new names with the old repo kept, last without it.
	first := fleetRenameInput{Slug: "site-b", Hostname: renameHost,
		SiteRepoSSH:     "ssh://git@git.example.test/ha-fleet/site-site-b.git",
		SiteRepoSSHPrev: "ssh://git@git.example.test/ha-fleet/site-site-a.git"}
	last := first
	last.SiteRepoSSHPrev = ""
	if len(box.renames) < 2 || box.renames[0] != first || box.renames[len(box.renames)-1] != last {
		t.Errorf("fleet-ops rename inputs = %+v, want %+v first and %+v last", box.renames, first, last)
	}
	// The tailnet node.
	for _, n := range w.apis.nodes {
		if n.Name == "fleet-site-a" || n.GivenName == "fleet-site-a" {
			t.Errorf("a node is still named fleet-site-a: %+v", n)
		}
	}
	if n, ok := siteNode(nodesOf(w), "site-b", ""); !ok || n.ID != "21" || n.GivenName != "fleet-site-b" {
		t.Errorf("site-b's node = %+v, %v; want node 21 named fleet-site-b", n, ok)
	}
	// The state moved; nothing was destroyed and made anew.
	if want := fakeStateFor(sites); !reflect.DeepEqual(w.hl.state, want) {
		t.Errorf("state = %v\nwant %v", w.hl.state, want)
	}
	if len(w.hl.destroyed) > 0 {
		t.Errorf("an apply destroyed %v", w.hl.destroyed)
	}
	// Secrets and the Recovery key.
	if _, _, err := w.kv.Get(fleetVaultPrefix + "site-a"); !errors.Is(err, errFleetNotFound) {
		t.Errorf("%ssite-a still exists", fleetVaultPrefix)
	}
	if d, _, err := w.kv.Get(fleetVaultPrefix + "site-b"); err != nil || d["hostname"] != renameHost {
		t.Errorf("%ssite-b = %v, %v", fleetVaultPrefix, d, err)
	}
	if _, _, err := w.kv.Get(fleetRecoveryPrefix + "site-a"); !errors.Is(err, errFleetNotFound) {
		t.Errorf("the old Recovery key path still exists")
	}
	if d, _, err := w.kv.Get(fleetRecoveryPrefix + "site-b"); err != nil || !fleetRecoveryKeyRe().MatchString(d[renameSerial]) {
		t.Errorf("the new Recovery key path holds no key for %s: %v", renameSerial, err)
	}
	// The boot server entry, with its state kept.
	if e := w.apis.entries[renameSerial]; e["slug"] != "site-b" || e["state"] != "ready" {
		t.Errorf("boot entry = %v, want slug site-b in state ready", e)
	}
	if len(w.apis.puts) != 1 {
		t.Errorf("the rename re-armed the Box: %d PUTs", len(w.apis.puts))
	}
	if !contains(w.served, renameHost) {
		t.Errorf("the new address was never checked: %v", w.served)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func nodesOf(w *fleetWorld) []headscaleNode {
	var out []headscaleNode
	for _, n := range w.apis.nodes {
		out = append(out, headscaleNode{ID: headscaleID(n.ID), Name: n.Name, GivenName: n.GivenName, Online: n.Online,
			Tags: n.Tags, IPAddresses: n.IPAddresses, LastSeen: n.LastSeen, CreatedAt: n.CreatedAt})
	}
	return out
}

func TestFleetRenameFull(t *testing.T) {
	t.Run("rename.box-names: a rename moves the Box, node, state, list, secrets and boot entry to the new slug", func(t *testing.T) {
		w, box := renameWorld(t)
		// A node an earlier install left behind.
		stale := boxNode("7", "site-a", "100.64.0.7", false)
		w.apis.nodes = append(w.apis.nodes, stale)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("rename: %v\nstdout:\n%s\nstderr:\n%s", err, w.stdout, w.stderr)
		}
		assertRenamed(t, w, box)
		if !contains(w.apis.nodeDels, "7") {
			t.Errorf("the offline fleet-site-a node was not deleted: %v", w.apis.nodeDels)
		}
		if got := w.apis.nodeRenames; !reflect.DeepEqual(got, []string{"21 fleet-site-b"}) {
			t.Errorf("node renames = %v", got)
		}
		if applies(w.hl.calls) != 1 {
			t.Errorf("applies = %d, want 1", applies(w.hl.calls))
		}
		// The claim comes before the first state move, the release after the apply.
		claim, mv, apply, release := -1, -1, -1, -1
		for i, c := range w.hl.calls {
			switch {
			case c[0] == "claim" && claim < 0:
				claim = i
			case len(c) > 4 && c[1] == "state" && c[3] == "mv" && mv < 0:
				mv = i
			case c[0] == "tf" && c[1] == "apply":
				apply = i
			case c[0] == "release":
				release = i
			}
		}
		if claim < 0 || claim > mv || mv > apply || apply > release {
			t.Errorf("claim %d, first state mv %d, apply %d, release %d: want them in that order", claim, mv, apply, release)
		}
		if homelabCalls(w.hl.calls, "tf", "state", fleetStack, "rm") != 1 {
			t.Errorf("want one state rm, for site.yml's file: %v", w.hl.calls)
		}
	})

	t.Run("rename.resume: a rerun of a finished rename exits 0 and changes nothing", func(t *testing.T) {
		w, box := renameWorld(t)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatal(err)
		}
		_, ver, _ := w.kv.Get(fleetSitesPath)
		w.reset()
		box.verbs = nil
		patches := len(w.apis.patches)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("rerun: %v\nstdout:\n%s", err, w.stdout)
		}
		if want := "site-a: already renamed to site-b; every step is done\n"; w.stdout.String() != want {
			t.Errorf("stdout = %q, want %q", w.stdout.String(), want)
		}
		if _, now, _ := w.kv.Get(fleetSitesPath); now != ver {
			t.Errorf("the rerun wrote the site list")
		}
		if len(w.hl.calls) != 0 || len(box.verbs) != 0 || len(w.apis.patches) != patches {
			t.Errorf("the rerun changed something: homelab %v, fleet-ops %v, patches %v", w.hl.calls, box.verbs, w.apis.patches)
		}
	})

	t.Run("rename.pair-checked: after a finished rename, a rerun with another old slug is refused", func(t *testing.T) {
		w, _ := renameWorld(t)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatal(err)
		}
		w.reset()
		err := fleetRename(w.env, "site-x", "site-b")
		if err == nil || !strings.Contains(err.Error(), "does not record it as renamed from site-x") || !strings.Contains(err.Error(), "nothing changed") {
			t.Errorf("err = %v", err)
		}
	})

	t.Run("rename.pair-checked: a Site the boot server never saw renamed is refused, not reported as renamed", func(t *testing.T) {
		w, _ := renameWorld(t)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatal(err)
		}
		w.apis.bootEvents[renameSerial] = nil
		w.reset()
		err := fleetRename(w.env, "site-a", "site-b")
		if err == nil || !strings.Contains(err.Error(), "does not record it as renamed from site-a") || !strings.Contains(err.Error(), "nothing changed") {
			t.Errorf("err = %v", err)
		}
	})

	t.Run("rename.pair-checked: a rename renamed back since is not reported as renamed", func(t *testing.T) {
		w, _ := renameWorld(t)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatal(err)
		}
		w.reset()
		if err := fleetRename(w.env, "site-b", "site-c"); err != nil {
			t.Fatalf("second rename: %v\nstdout:\n%s", err, w.stdout)
		}
		w.reset()
		err := fleetRename(w.env, "site-a", "site-c")
		if err == nil || !strings.Contains(err.Error(), "does not record it as renamed from site-a") {
			t.Errorf("err = %v", err)
		}
	})
}

// renameStop is one way a rename stops in step n, and how it is fixed.
type renameStop struct {
	n     int
	name  string
	stop  func(w *fleetWorld, box *fakeBox)
	fix   func(w *fleetWorld, box *fakeBox)
	check func(t *testing.T, w *fleetWorld)
}

func TestFleetRenameStoreID(t *testing.T) {
	t.Run("rename.ha-untouched: a Site added before store_id gets its old slug as store_id", func(t *testing.T) {
		w, box := renameWorld(t)
		sites, ver, err := readFleetSites(w.kv)
		if err != nil {
			t.Fatal(err)
		}
		a := sites["site-a"]
		a.StoreID = ""
		sites["site-a"] = a
		if err := putFleetSites(w.kv, sites, ver); err != nil {
			t.Fatal(err)
		}
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("rename: %v\nstderr:\n%s", err, w.stderr)
		}
		assertRenamed(t, w, box)
	})
}

func TestFleetRenameResume(t *testing.T) {
	fail := errors.New("injected failure")
	marked := func(t *testing.T, w *fleetWorld) {
		t.Helper()
		if got := w.kv.sites(t)["site-a"].RenamingTo; got != "site-b" {
			t.Errorf("site-a renaming_to = %q, want site-b", got)
		}
	}
	stops := []renameStop{
		{1, "find the Box",
			func(w *fleetWorld, b *fakeBox) {
				b.err = errors.New("ssh: connect to host port 22: Connection timed out")
			},
			func(w *fleetWorld, b *fakeBox) { b.err = nil },
			func(t *testing.T, w *fleetWorld) {
				if got := w.kv.sites(t)["site-a"]; got.RenamingTo != "" {
					t.Errorf("a Box that does not answer left a mark: %+v", got)
				}
				if !strings.Contains(w.stdout.String(), "the Box could not be reached") {
					t.Errorf("stdout = %q", w.stdout.String())
				}
			}},
		{2, "mark the rename",
			func(w *fleetWorld, b *fakeBox) {
				w.kv.failPut = func(path string, _ map[string]string) error {
					if path == fleetRecoveryPrefix+"site-b" {
						return fail
					}
					return nil
				}
			},
			func(w *fleetWorld, b *fakeBox) { w.kv.failPut = nil },
			marked},
		{3, "rename the Box",
			func(w *fleetWorld, b *fakeBox) { b.renameErr = fail },
			func(w *fleetWorld, b *fakeBox) { b.renameErr = nil },
			marked},
		{4, "rename the tailnet node",
			func(w *fleetWorld, b *fakeBox) { w.apis.failNodeRename = true },
			func(w *fleetWorld, b *fakeBox) { w.apis.failNodeRename = false },
			func(t *testing.T, w *fleetWorld) {
				marked(t, w)
				// The Box answers to fleet-site-b now; status still finds it.
				rows, err := fleetStatusRows(w.env, nil)
				if err != nil || len(rows) != 1 || rows[0].Slug != "site-a" || !rows[0].Online || rows[0].Error != nil {
					t.Errorf("status during the rename = %+v, %v", rows, err)
				}
			}},
		{5, "move the Terraform state",
			func(w *fleetWorld, b *fakeBox) { w.hl.stateErr = fail },
			func(w *fleetWorld, b *fakeBox) { w.hl.stateErr = nil },
			marked},
		{6, "write the site list",
			func(w *fleetWorld, b *fakeBox) {
				w.kv.failPut = func(path string, d map[string]string) error {
					if path == fleetSitesPath && strings.Contains(d["sites"], "renamed_from") {
						return fail
					}
					return nil
				}
			},
			func(w *fleetWorld, b *fakeBox) { w.kv.failPut = nil },
			func(t *testing.T, w *fleetWorld) {
				marked(t, w)
				// The state is at the new key and the list at the old one:
				// only the mark keeps an apply from destroying the Site.
				if err := w.env.applyFleet("x"); err == nil {
					t.Errorf("an apply ran between the state move and the site list write")
				}
				if len(w.hl.destroyed) > 0 {
					t.Errorf("destroyed %v", w.hl.destroyed)
				}
			}},
		{7, "apply ha-fleet",
			func(w *fleetWorld, b *fakeBox) { w.hl.applyErr = fail },
			func(w *fleetWorld, b *fakeBox) { w.hl.applyErr = nil },
			nil},
		{8, "rename the boot server entry",
			func(w *fleetWorld, b *fakeBox) { w.apis.failPatch = true },
			func(w *fleetWorld, b *fakeBox) { w.apis.failPatch = false },
			nil},
		{9, "wait for the new address",
			func(w *fleetWorld, b *fakeBox) { w.public[renameHost] = []int{530} },
			func(w *fleetWorld, b *fakeBox) { delete(w.public, renameHost) },
			func(t *testing.T, w *fleetWorld) {
				if !strings.Contains(w.stdout.String(), "does not answer 200, or 502 from the Box while its Home Assistant is down, after 3m0s: it answers 530") {
					t.Errorf("stdout = %q", w.stdout.String())
				}
			}},
		{10, "clear the Box's previous repo",
			func(w *fleetWorld, b *fakeBox) { w.apis.forgejoDown = true },
			func(w *fleetWorld, b *fakeBox) { w.apis.forgejoDown = false },
			nil},
		{11, "remove the old copies",
			func(w *fleetWorld, b *fakeBox) {
				w.kv.failDestroy = func(path string) error {
					if path == fleetRecoveryPrefix+"site-a" {
						return fail
					}
					return nil
				}
			},
			func(w *fleetWorld, b *fakeBox) { w.kv.failDestroy = nil },
			func(t *testing.T, w *fleetWorld) {
				if got := w.kv.sites(t)["site-b"].RenamedFrom; got != "site-a" {
					t.Errorf("site-b renamed_from = %q, want site-a until the last step", got)
				}
			}},
	}
	for _, s := range stops {
		t.Run(fmt.Sprintf("rename.resume: a stop in step %d (%s) is finished by the same command", s.n, s.name), func(t *testing.T) {
			w, box := renameWorld(t)
			s.stop(w, box)
			err := fleetRename(w.env, "site-a", "site-b")
			if err == nil {
				t.Fatalf("the rename did not stop at step %d\nstderr:\n%s", s.n, w.stderr)
			}
			// rename.reports-step
			want := fmt.Sprintf("site-a: failed at step %d (%s): ", s.n, s.name)
			if !strings.HasPrefix(w.stdout.String(), want) || !strings.HasSuffix(w.stdout.String(), "\nrun the same command again to finish\n") {
				t.Errorf("stdout = %q, want it to start with %q and say to run it again", w.stdout.String(), want)
			}
			if s.check != nil {
				s.check(t, w)
			}
			if len(w.hl.destroyed) > 0 {
				t.Errorf("the stopped rename destroyed %v", w.hl.destroyed)
			}
			if released := homelabCalls(w.hl.calls, "release", "stack:"+fleetStack); homelabCalls(w.hl.calls, "claim") != released {
				t.Errorf("the presence claim was not released: %v", w.hl.calls)
			}
			s.fix(w, box)
			prev := renamesWithPrev(box)
			w.reset()
			if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
				t.Fatalf("rerun: %v\nstdout:\n%s\nstderr:\n%s", err, w.stdout, w.stderr)
			}
			assertRenamed(t, w, box)
			if s.n >= 7 {
				// Steps 2 to 6 count as done once the list holds site-b.
				if renamesWithPrev(box) != prev || homelabCalls(w.hl.calls, "tf", "state") != 0 || len(w.apis.nodeRenames) != 1 {
					t.Errorf("the rerun repeated steps 2 to 6: renames %+v, homelab %v, node renames %v", box.renames, w.hl.calls, w.apis.nodeRenames)
				}
			}
			if s.n >= 8 && applies(w.hl.calls) != 1 {
				t.Errorf("the rerun applied %d times, want once", applies(w.hl.calls))
			}
		})
	}
}

func TestFleetRenameRefusals(t *testing.T) {
	// Each case changes the world, then expects a refusal naming want.
	cases := []struct {
		name      string
		old, next string
		setup     func(t *testing.T, w *fleetWorld)
		want      string
	}{
		{"rename.slug-rules: a new slug that breaks the pattern", "site-a", "Bad_Name", nil, `the new slug "Bad_Name" must match`},
		{"rename.slug-free: the new slug is the current one", "site-a", "site-a", nil, "the new slug is the current one"},
		{"rename.slug-free: the new slug is another Site's", "site-a", "site-c", func(t *testing.T, w *fleetWorld) {
			o := addOpts("site-c", "XYZ9876", "wyse-5070")
			o.NoVaultwarden = true
			if err := fleetAdd(w.env, o); err != nil {
				t.Fatal(err)
			}
		}, "site site-c is already in the site list"},
		{"rename.slug-free: neither slug is in the site list", "site-x", "site-y", nil, "site site-x is not in the site list"},
		{"rename.pair-checked: the new slug was not renamed from the old one", "site-x", "site-a", func(t *testing.T, w *fleetWorld) {
			setSite(t, w, "site-a", func(s *fleetSite) { s.RenamedFrom = "site-z" })
		}, "does not record it as renamed from site-x"},
		{"rename.pair-checked: the old slug is being renamed to another slug", "site-a", "site-b", func(t *testing.T, w *fleetWorld) {
			setSite(t, w, "site-a", func(s *fleetSite) { s.RenamingTo = "site-c" })
		}, "a rename of site-a to site-c is unfinished; finish it with homelab fleet rename site-a site-c"},
		{"rename.one-at-a-time: another Site is being renamed", "site-a", "site-b", func(t *testing.T, w *fleetWorld) {
			o := addOpts("site-c", "XYZ9876", "wyse-5070")
			o.NoVaultwarden = true
			if err := fleetAdd(w.env, o); err != nil {
				t.Fatal(err)
			}
			setSite(t, w, "site-c", func(s *fleetSite) { s.RenamingTo = "site-d" })
		}, "a rename of site-c to site-d is unfinished"},
		{"rename.slug-free: the new slug is one another Site was renamed from, before that rename finishes", "site-a", "site-z", func(t *testing.T, w *fleetWorld) {
			o := addOpts("site-c", "XYZ9876", "wyse-5070")
			o.NoVaultwarden = true
			if err := fleetAdd(w.env, o); err != nil {
				t.Fatal(err)
			}
			setSite(t, w, "site-c", func(s *fleetSite) { s.RenamedFrom = "site-z" })
		}, "a rename of site-z to site-c is unfinished; finish it with homelab fleet rename site-z site-c first"},
		{"rename.pair-checked: a Site renamed from another slug is not renamed again before that rename finishes", "site-a", "site-b", func(t *testing.T, w *fleetWorld) {
			setSite(t, w, "site-a", func(s *fleetSite) { s.RenamedFrom = "site-z" })
		}, "a rename of site-z to site-a is unfinished; finish it with homelab fleet rename site-z site-a first"},
		{"rename.single-tunnel: a Site with an unfinished domain move", "site-a", "site-b", func(t *testing.T, w *fleetWorld) {
			setSite(t, w, "site-a", func(s *fleetSite) {
				s.Tunnels = append(s.Tunnels, fleetTunnel{Gen: 2, fleetPlace: placeC})
			})
		}, "the Site has 2 tunnels, so a domain move is unfinished"},
		{"rename.box-first: the fleet's credentials cannot be read", "site-a", "site-b", func(t *testing.T, w *fleetWorld) {
			delete(w.kv.data, fleetVaultPrefix+"_provisioner")
		}, "_provisioner"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			w, box := renameWorld(t)
			if c.setup != nil {
				c.setup(t, w)
			}
			_, ver, _ := w.kv.Get(fleetSitesPath)
			w.reset()
			box.verbs = nil
			err := fleetRename(w.env, c.old, c.next)
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "nothing changed") {
				t.Fatalf("err = %v, want a refusal with %q", err, c.want)
			}
			if _, now, _ := w.kv.Get(fleetSitesPath); now != ver {
				t.Errorf("the refusal wrote the site list")
			}
			if len(w.hl.calls) != 0 || len(box.verbs) != 0 {
				t.Errorf("the refusal ran homelab %v and fleet-ops %v", w.hl.calls, box.verbs)
			}
		})
	}

	t.Run("rename.box-first: a Box that is offline stops the rename before any change", func(t *testing.T) {
		w, _ := renameWorld(t)
		w.apis.nodes[0].Online = false
		_, ver, _ := w.kv.Get(fleetSitesPath)
		err := fleetRename(w.env, "site-a", "site-b")
		if err == nil || !strings.Contains(w.stdout.String(), "site-a: failed at step 1 (find the Box): the Box could not be reached: its node fleet-site-a is offline") {
			t.Fatalf("err = %v, stdout = %q", err, w.stdout.String())
		}
		if _, now, _ := w.kv.Get(fleetSitesPath); now != ver {
			t.Errorf("the site list changed")
		}
		if len(w.hl.calls) != 0 {
			t.Errorf("homelab calls = %v", w.hl.calls)
		}
	})
}

func TestFleetRenameBoxRelease(t *testing.T) {
	t.Run("rename.box-first: a Box on a Release without fleet-ops rename stops the rename before the mark", func(t *testing.T) {
		w, box := renameWorld(t)
		box.noRename = true
		_, ver, _ := w.kv.Get(fleetSitesPath)
		err := fleetRename(w.env, "site-a", "site-b")
		want := "site-a: failed at step 1 (find the Box): the Box runs a Release without fleet-ops rename ("
		if err == nil || !strings.HasPrefix(w.stdout.String(), want) ||
			!strings.Contains(w.stdout.String(), "wait for its next good apply config, then run the same command again") {
			t.Fatalf("err = %v, stdout = %q", err, w.stdout.String())
		}
		if _, now, _ := w.kv.Get(fleetSitesPath); now != ver {
			t.Errorf("the site list changed: %+v", w.kv.sites(t)["site-a"])
		}
		if len(w.hl.calls) != 0 || len(box.renames) != 0 || len(w.apis.nodeRenames) != 0 {
			t.Errorf("the refusal changed something: homelab %v, renames %v, node renames %v", w.hl.calls, box.renames, w.apis.nodeRenames)
		}
		// The Box takes the Release; the same command finishes the rename.
		box.noRename = false
		w.reset()
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("rerun: %v\nstdout:\n%s", err, w.stdout)
		}
		assertRenamed(t, w, box)
	})
}

func TestFleetRenameHADown(t *testing.T) {
	t.Run("rename.ha-untouched: a Box whose Home Assistant is down is renamed, and the new address answers 502 from it", func(t *testing.T) {
		w, box := renameWorld(t)
		// 404 from the Box's catch-all until the ingress has the new name.
		w.public[renameHost] = []int{404, 502}
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("%v\nstdout:\n%s", err, w.stdout)
		}
		if want := "site-a: renamed to site-b; https://" + renameHost + " reaches the Box, but its Home Assistant does not answer (502), as before the rename"; !strings.Contains(w.stdout.String(), want) {
			t.Errorf("stdout = %q, want %q", w.stdout.String(), want)
		}
		if got := w.kv.sites(t)["site-b"]; got.RenamedFrom != "" || len(box.renames) < 2 || box.renames[len(box.renames)-1].SiteRepoSSHPrev != "" {
			t.Errorf("steps 10 and 11 did not run: %+v, renames %+v", got, box.renames)
		}
	})
}

// setSite changes one entry of the site list in place.
func setSite(t *testing.T, w *fleetWorld, slug string, change func(*fleetSite)) {
	t.Helper()
	sites, ver, err := readFleetSites(w.kv)
	if err != nil {
		t.Fatal(err)
	}
	s := sites[slug]
	change(&s)
	sites[slug] = s
	if err := putFleetSites(w.kv, sites, ver); err != nil {
		t.Fatal(err)
	}
}

func TestFleetRenameBlocksApplies(t *testing.T) {
	const msg = "a rename of site-a to site-b is unfinished; finish it with homelab fleet rename site-a site-b"
	verbs := []struct {
		name string
		run  func(w *fleetWorld) error
	}{
		{"exempt", func(w *fleetWorld) error {
			return fleetExempt(w.env, fleetExemptOpts{Slug: "site-a", Addr: "192.168.1.20"})
		}},
		{"tunnel rotate", func(w *fleetWorld) error { return fleetTunnelRotate(w.env, "site-a") }},
		{"add of another Site", func(w *fleetWorld) error {
			o := addOpts("site-c", "XYZ9876", "wyse-5070")
			o.NoVaultwarden = true
			return fleetAdd(w.env, o)
		}},
		{"re-arm of the Site", func(w *fleetWorld) error {
			o := addOpts("site-a", renameSerial, "wyse-5070")
			o.NoVaultwarden = true
			return fleetAdd(w.env, o)
		}},
		{"remove", func(w *fleetWorld) error { return fleetRemove(w.env, "site-a") }},
		{"domain set", func(w *fleetWorld) error {
			return fleetDomainSet(w.env, fleetSetOpts{Slug: "site-a", Pick: fleetPick{Domain: "client.test"}})
		}},
	}
	for _, v := range verbs {
		t.Run("rename.blocks-applies: "+v.name+" is refused while a rename is unfinished", func(t *testing.T) {
			w, box := renameWorld(t)
			setSite(t, w, "site-a", func(s *fleetSite) { s.RenamingTo = "site-b" })
			_, ver, _ := w.kv.Get(fleetSitesPath)
			w.reset()
			box.verbs = nil
			err := v.run(w)
			if err == nil || err.Error() != msg {
				t.Fatalf("err = %v, want %q", err, msg)
			}
			if _, now, _ := w.kv.Get(fleetSitesPath); now != ver {
				t.Errorf("the site list was written")
			}
			if applies(w.hl.calls) != 0 || len(box.verbs) != 0 || len(w.apis.nodeDels) != 0 || len(w.apis.deletes) != 0 {
				t.Errorf("something ran: homelab %v, fleet-ops %v, node deletes %v, boot deletes %v",
					w.hl.calls, box.verbs, w.apis.nodeDels, w.apis.deletes)
			}
		})
	}

	t.Run("rename.blocks-applies: the old slug cannot be added again before the rename's last step", func(t *testing.T) {
		w, box := renameWorld(t)
		// The rename stops at step 9: the site list holds site-b with renamed_from.
		w.public[renameHost] = []int{530}
		if err := fleetRename(w.env, "site-a", "site-b"); err == nil {
			t.Fatal("the rename did not stop")
		}
		_, ver, _ := w.kv.Get(fleetSitesPath)
		w.reset()
		box.verbs = nil
		o := addOpts("site-a", "XYZ9876", "wyse-5070")
		o.NoVaultwarden = true
		err := fleetAdd(w.env, o)
		want := "site site-a was renamed to site-b and that rename is unfinished; finish it with homelab fleet rename site-a site-b before you use the slug site-a again"
		if err == nil || err.Error() != want {
			t.Fatalf("err = %v, want %q", err, want)
		}
		if _, now, _ := w.kv.Get(fleetSitesPath); now != ver || applies(w.hl.calls) != 0 {
			t.Errorf("the refused add wrote the site list or applied: %v", w.hl.calls)
		}
		// Other changes run after step 6.
		o = addOpts("site-c", "XYZ9876", "wyse-5070")
		o.NoVaultwarden = true
		if err := fleetAdd(w.env, o); err != nil {
			t.Errorf("an add of another Site after step 6: %v", err)
		}
	})

	t.Run("rename.blocks-applies: applyFleet refuses with the rename's command", func(t *testing.T) {
		w, _ := renameWorld(t)
		setSite(t, w, "site-a", func(s *fleetSite) { s.RenamingTo = "site-b" })
		w.reset()
		if err := w.env.applyFleet("hint"); err == nil || err.Error() != msg {
			t.Fatalf("err = %v, want %q", err, msg)
		}
		if len(w.hl.calls) != 0 {
			t.Errorf("homelab calls = %v", w.hl.calls)
		}
	})
}

func TestFleetRenameSiteList(t *testing.T) {
	t.Run("rename.resume: renaming_to and renamed_from survive a read, an upsert and a write", func(t *testing.T) {
		w, _ := renameWorld(t)
		setSite(t, w, "site-a", func(s *fleetSite) { s.RenamedFrom = "site-z" })
		raw := w.kv.data[fleetSitesPath]["sites"]
		if !strings.Contains(raw, `"renamed_from":"site-z"`) || strings.Contains(raw, "renaming_to") {
			t.Errorf("site list JSON = %s, want renamed_from and no empty renaming_to", raw)
		}
		sites, _, err := readFleetSites(w.kv)
		if err != nil {
			t.Fatal(err)
		}
		got, changed, err := upsertFleetSite(sites, addOpts("site-a", renameSerial, "wyse-5070"))
		if err != nil || changed || got.RenamedFrom != "site-z" {
			t.Errorf("upsert = %+v, changed %v, %v; want renamed_from kept and no change", got, changed, err)
		}
		other := sites["site-a"]
		other.RenamedFrom = ""
		if other.equal(sites["site-a"]) {
			t.Errorf("equal ignores renamed_from")
		}
		other.RenamedFrom, other.RenamingTo = "site-z", "site-b"
		if other.equal(sites["site-a"]) {
			t.Errorf("equal ignores renaming_to")
		}
	})

	t.Run("rename.history-kept: status --json names renaming_to and renamed_from while they are set", func(t *testing.T) {
		w, _ := renameWorld(t)
		row := func() string {
			rows, err := fleetStatusRows(w.env, nil)
			if err != nil || len(rows) != 1 {
				t.Fatalf("status = %+v, %v", rows, err)
			}
			raw, err := json.Marshal(rows[0])
			if err != nil {
				t.Fatal(err)
			}
			return string(raw)
		}
		if got := row(); strings.Contains(got, "renaming_to") || strings.Contains(got, "renamed_from") {
			t.Errorf("a Site with no rename: %s", got)
		}
		setSite(t, w, "site-a", func(s *fleetSite) { s.RenamingTo = "site-b" })
		if got := row(); !strings.Contains(got, `"renaming_to":"site-b"`) || strings.Contains(got, "renamed_from") {
			t.Errorf("during steps 2 to 6: %s", got)
		}
		setSite(t, w, "site-a", func(s *fleetSite) { s.RenamingTo, s.RenamedFrom = "", "site-z" })
		if got := row(); !strings.Contains(got, `"renamed_from":"site-z"`) || strings.Contains(got, "renaming_to") {
			t.Errorf("during steps 7 to 11: %s", got)
		}
	})

	t.Run("rename.slug-rules: a site list with a renaming_to that is not a slug is refused", func(t *testing.T) {
		raw := `{"site-a":{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia","tunnels":` + fakeTunnelsJSON + `,"renaming_to":"Bad_Name"}}`
		if _, err := parseFleetSites(raw); err == nil || !strings.Contains(err.Error(), "renaming_to") {
			t.Errorf("err = %v", err)
		}
		raw = strings.Replace(raw, "Bad_Name", "site-a", 1)
		if _, err := parseFleetSites(raw); err == nil {
			t.Errorf("a site renaming to itself was accepted")
		}
	})

	t.Run("rename.slug-rules: the slug message names the rule and not the client", func(t *testing.T) {
		err := validateFleetSlug("Bad_Name")
		if err == nil || strings.Contains(err.Error(), "client") || !strings.Contains(err.Error(), "2 to 31") {
			t.Errorf("err = %v", err)
		}
	})
}

func TestFleetRenameNodes(t *testing.T) {
	nodes := []headscaleNode{
		{ID: "1", Name: "fleet-site-a", GivenName: "fleet-site-a", Tags: []string{fleetTag}},
		{ID: "2", Name: "fleet-site-b", GivenName: "fleet-site-b", Tags: []string{fleetTag}, Online: true, IPAddresses: []string{"100.64.0.2"}},
		{ID: "3", Name: "fleet-site-b", GivenName: "fleet-site-b", Tags: []string{"tag:other"}},
		{ID: "4", Name: "fleet-site-c", GivenName: "fleet-site-c", Tags: []string{fleetTag}},
	}
	ids := func(ns []headscaleNode) []headscaleID {
		var out []headscaleID
		for _, n := range ns {
			out = append(out, n.ID)
		}
		return out
	}
	t.Run("rename.recoverable: siteNodes matches fleet-<renaming_to> while the mark is set", func(t *testing.T) {
		if got := ids(siteNodes(nodes, "site-a", "site-b")); !reflect.DeepEqual(got, []headscaleID{"1", "2"}) {
			t.Errorf("nodes = %v, want 1 and 2", got)
		}
		if n, ok := siteNode(nodes, "site-a", "site-b"); !ok || n.ID != "2" {
			t.Errorf("siteNode = %v, %v; want the online node 2", n.ID, ok)
		}
	})
	t.Run("rename.recoverable: siteNodes matches only fleet-<slug> without the mark", func(t *testing.T) {
		if got := ids(siteNodes(nodes, "site-a", "")); !reflect.DeepEqual(got, []headscaleID{"1"}) {
			t.Errorf("nodes = %v, want 1", got)
		}
	})
}

func TestFleetRenameStateMoves(t *testing.T) {
	t.Run("rename.repo: the state moves every address keyed by the old slug and removes site.yml's file", func(t *testing.T) {
		addrs := []string{
			"forgejo_organization.ha_fleet",
			"module.sites.data.external.field",
			`forgejo_repository.site["site-a"]`,
			`forgejo_repository.site["site-ab"]`,
			`gitea_repository_file.site_settings["site-a"]`,
			`cloudflare_dns_record.site["site-a/2"]`,
			`cloudflare_dns_record.site["site-a/x"]`,
			`data.cloudflare_zero_trust_tunnel_cloudflared_token.site["site-a/2"]`,
			`cloudflare_ruleset.login_ratelimit["11111111111111111111111111111111"]`,
			"",
		}
		want := [][2]string{
			{`forgejo_repository.site["site-a"]`, `forgejo_repository.site["site-b"]`},
			{`gitea_repository_file.site_settings["site-a"]`, ""},
			{`cloudflare_dns_record.site["site-a/2"]`, `cloudflare_dns_record.site["site-b/2"]`},
			{`data.cloudflare_zero_trust_tunnel_cloudflared_token.site["site-a/2"]`, `data.cloudflare_zero_trust_tunnel_cloudflared_token.site["site-b/2"]`},
		}
		if got := fleetStateMoves(addrs, "site-a", "site-b"); !reflect.DeepEqual(got, want) {
			t.Errorf("moves = %v\nwant %v", got, want)
		}
	})
	t.Run("rename.repo: the repo URL keeps its host and takes the new slug", func(t *testing.T) {
		got, err := fleetRepoFor("ssh://git@git.example.org/ha-fleet/site-site-a.git", "site-a", "site-b")
		if err != nil || got != "ssh://git@git.example.org/ha-fleet/site-site-b.git" {
			t.Errorf("repo = %q, %v", got, err)
		}
		if _, err := fleetRepoFor("https://git.example.org/ha-fleet/site-site-a.git", "site-a", "site-b"); err == nil {
			t.Errorf("an https URL was accepted")
		}
	})
}

func TestFleetRenameArgs(t *testing.T) {
	t.Run("rename.request: the verb takes the old and the new slug", func(t *testing.T) {
		old, next, err := parseFleetRenameArgs([]string{"site-a", "site-b"})
		if err != nil || old != "site-a" || next != "site-b" {
			t.Errorf("= %q %q %v", old, next, err)
		}
		for _, bad := range [][]string{{"site-a"}, {"site-a", "site-b", "site-c"}, {"site-a", "--yes"}} {
			if _, _, err := parseFleetRenameArgs(bad); err == nil {
				t.Errorf("%v was accepted", bad)
			}
		}
	})
}

func TestFleetRenameCrossing(t *testing.T) {
	t.Run("rename.slug-free: a Site is not renamed to the old slug of a rename that stopped after step 6", func(t *testing.T) {
		w, box := renameWorld(t)
		w.public[renameHost] = []int{530}
		if err := fleetRename(w.env, "site-a", "site-b"); err == nil {
			t.Fatal("the rename did not stop at step 9")
		}
		delete(w.public, renameHost)
		runningSite(t, w, "site-c", "XYZ9876", "100.64.0.22", "22")
		recovery := w.kv.data[fleetRecoveryPrefix+"site-a"]
		_, ver, _ := w.kv.Get(fleetSitesPath)
		w.reset()
		err := fleetRename(w.env, "site-c", "site-a")
		want := "cannot rename site-c to site-a: a rename of site-a to site-b is unfinished; finish it with homelab fleet rename site-a site-b first; nothing changed"
		if err == nil || err.Error() != want {
			t.Fatalf("err = %v, want %q", err, want)
		}
		if _, now, _ := w.kv.Get(fleetSitesPath); now != ver || len(w.hl.calls) != 0 {
			t.Errorf("the refusal wrote the site list or ran homelab %v", w.hl.calls)
		}
		if got := w.kv.data[fleetRecoveryPrefix+"site-a"]; !reflect.DeepEqual(got, recovery) {
			t.Errorf("the refusal changed the Recovery keys of site-a: %v, want %v", got, recovery)
		}
		// The first rename finishes; then the slug is free.
		w.reset()
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("finishing site-a -> site-b: %v\nstdout:\n%s", err, w.stdout)
		}
		if b := w.kv.sites(t)["site-b"]; b.RenamedFrom != "" || len(box.renames) < 2 {
			t.Errorf("site-a -> site-b did not finish: %+v", b)
		}
		w.reset()
		if err := fleetRename(w.env, "site-c", "site-a"); err != nil {
			t.Fatalf("site-c -> site-a after the first rename finished: %v\nstdout:\n%s", err, w.stdout)
		}
	})
}

func TestFleetRenameArmedEntry(t *testing.T) {
	t.Run("rename.boot-entry: an armed entry gets a bundle that names the new slug, hostname and repo", func(t *testing.T) {
		w, _ := renameWorld(t)
		// The running Box was re-armed and has not claimed the bundle.
		w.apis.entries[renameSerial]["state"] = fleetEntryArmed
		puts := len(w.apis.puts)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatalf("rename: %v\nstdout:\n%s", err, w.stdout)
		}
		if len(w.apis.puts) != puts+1 {
			t.Fatalf("PUTs = %d, want one new bundle", len(w.apis.puts)-puts)
		}
		put := w.apis.puts[len(w.apis.puts)-1]
		b := put["bundle"].(map[string]any)
		if put["slug"] != "site-b" || b["slug"] != "site-b" || b["hostname"] != renameHost ||
			b["site_repo_ssh"] != "ssh://git@git.example.test/ha-fleet/site-site-b.git" {
			t.Errorf("new bundle: slug %v, bundle slug %v, hostname %v, repo %v", put["slug"], b["slug"], b["hostname"], b["site_repo_ssh"])
		}
		if _, prev := b["site_repo_ssh_prev"]; prev {
			t.Errorf("the new bundle keeps the old repo URL")
		}
		if e := w.apis.entries[renameSerial]; e["slug"] != "site-b" || e["state"] != fleetEntryArmed {
			t.Errorf("boot entry = %v, want slug site-b, still armed", e)
		}
	})

	t.Run("rename.boot-entry: an entry the Box claimed keeps its bundle", func(t *testing.T) {
		w, box := renameWorld(t)
		if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
			t.Fatal(err)
		}
		// assertRenamed checks the rename made no PUT.
		assertRenamed(t, w, box)
	})
}

func TestFleetRenameBoxAway(t *testing.T) {
	t.Run("rename.box-first: a rename that has not started still stops at step 1 when the Box is offline", func(t *testing.T) {
		w, _ := renameWorld(t)
		w.apis.nodes[0].Online = false
		if err := fleetRename(w.env, "site-a", "site-b"); err == nil || !strings.Contains(w.stdout.String(), "failed at step 1 (find the Box)") {
			t.Fatalf("err = %v, stdout = %q", err, w.stdout.String())
		}
		if got := w.kv.sites(t)["site-a"]; got.RenamingTo != "" {
			t.Errorf("a Box that is offline left a mark: %+v", got)
		}
	})
	t.Run("rename.recoverable: a rename that started stops at step 1 too and renames no repo while the Box is offline", func(t *testing.T) {
		w, _ := renameWorld(t)
		sites, ver, err := readFleetSites(w.kv)
		if err != nil {
			t.Fatal(err)
		}
		a := sites["site-a"]
		a.RenamingTo = "site-b"
		sites["site-a"] = a
		if err := putFleetSites(w.kv, sites, ver); err != nil {
			t.Fatal(err)
		}
		w.apis.nodes[0].Online = false
		if err := fleetRename(w.env, "site-a", "site-b"); err == nil || !strings.Contains(w.stdout.String(), "failed at step 1 (find the Box)") {
			t.Fatalf("err = %v, stdout = %q", err, w.stdout.String())
		}
		if applies(w.hl.calls) != 0 || homelabCalls(w.hl.calls, "tf", "state") != 0 {
			t.Errorf("an offline Box let the run move state or apply: %v", w.hl.calls)
		}
		if got := w.kv.sites(t)["site-a"]; got.RenamingTo != "site-b" {
			t.Errorf("the mark = %q, want it kept for the next run", got.RenamingTo)
		}
	})
}
