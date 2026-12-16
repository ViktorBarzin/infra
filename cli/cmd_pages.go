package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"
)

// Limits the server enforces (stacks/pages-publish/app/bundles.py), checked
// here first so a 1 GB directory fails before it is read into a request.
const (
	pagesMaxFileBytes    = 25 << 20
	pagesMaxPublishBytes = 150 << 20
	pagesMaxFiles        = 2000
	// An owner secret is at most 16 KiB of UTF-8 text (bundles.MAX_OWNER_SECRET_BYTES).
	pagesMaxOwnerSecretBytes = 16 << 10
)

func pagesCommands() []Command {
	return []Command{
		{Path: []string{"pages", "publish"}, Tier: TierWrite,
			Summary: "publish a page: pages publish <doc.md | page.html | dir/> [--shared] [--public] [--expires 30d|90d|never] [--status draft|approved|executing|done] [--owner-secret FILE] [--state]; a dir is a Bundle (index.html or index.md plus its images, data, scripts); --public also prints a no-login link; new pages expire after 90 days unless --expires says otherwise; --owner-secret stores FILE's text (UTF-8, up to 16 KiB) with a Bundle, and the page shell hands it only to you, signed in, on the Bundle's public link (a publish without it removes it); --state lets a Bundle's public links keep up to 4 KiB of text the page saves through the shell (pages:state), and a publish without it turns that off but keeps the value", Run: pagesPublish},
		{Path: []string{"pages", "share"}, Tier: TierWrite,
			Summary: "make a public link (no login) to one of your pages: pages share <page URL | name> [--shared] [--expires 30d|90d|never]; it lives until it expires (90 days by default) or pages unshare", Run: pagesShare},
		{Path: []string{"pages", "unshare"}, Tier: TierWrite,
			Summary: "revoke the public links of a page, or one link: pages unshare <page URL | name | public link> [--shared]", Run: pagesUnshare},
		{Path: []string{"pages", "unpublish"}, Tier: TierWrite,
			Summary: "delete one of your pages or Bundles, with its public links: pages unpublish <page URL | name> [--shared]; git history keeps a copy", Run: pagesUnpublish},
		{Path: []string{"pages", "state"}, Tier: TierWrite,
			Summary: "show the value a Bundle published with --state saved for its public links: pages state <page URL | name | public link> [--shared] [--clear]; --clear deletes it", Run: pagesState},
		{Path: []string{"pages", "preview"}, Tier: TierRead,
			Summary: "render a doc to local files you can open and screenshot, without publishing: pages preview <path/to/doc.md> [--status ...] [--out DIR]", Run: pagesPreview},
	}
}

const pagesPublishUsage = "usage: homelab pages publish <doc.md | page.html | dir/> [--shared] [--public] [--expires 30d|90d|never] [--status draft|approved|executing|done] [--owner-secret FILE] [--state]"

func pagesPublish(args []string) error {
	req := pagesPublishReq{Status: "draft"}
	var path, ownerSecretFile string
	var state bool
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--state":
			state = true
		case a == "--owner-secret":
			if i+1 >= len(args) || strings.HasPrefix(args[i+1], "-") {
				return fmt.Errorf("--owner-secret needs a file: %s", pagesPublishUsage)
			}
			ownerSecretFile = args[i+1]
			i++
		case a == "--shared":
			req.Shared = true
		case a == "--public":
			req.Public = true
		case a == "--expires":
			if i+1 < len(args) {
				req.Expires = args[i+1]
				i++
			}
		case a == "--status":
			if i+1 < len(args) {
				req.Status = args[i+1]
				i++
			}
		case !strings.HasPrefix(a, "-") && path == "":
			path = a
		}
	}
	if path == "" {
		return fmt.Errorf("%s", pagesPublishUsage)
	}
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("cannot read %s: %w", path, err)
	}
	if state && !info.IsDir() {
		return fmt.Errorf("--state belongs to a Bundle: publish a directory, not %s", path)
	}
	var ownerSecret *string
	if ownerSecretFile != "" {
		if !info.IsDir() {
			return fmt.Errorf("--owner-secret belongs to a Bundle: publish a directory, not %s", path)
		}
		if ownerSecret, err = readOwnerSecret(ownerSecretFile); err != nil {
			return err
		}
	}
	if info.IsDir() || !strings.HasSuffix(strings.ToLower(path), ".md") {
		return pagesPublishBundle(path, info.IsDir(), req, ownerSecret, state)
	}
	content, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("cannot read %s: %w", path, err)
	}
	req.Content = string(content)
	req.Filename = filepath.Base(path)
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	// A publish right after the pod starts waits for its first clone of
	// viktor/pages, and --public adds a second commit: 30s was not enough
	// on 2026-11-12, and the page landed after the CLI had given up.
	c.http.Timeout = 3 * time.Minute
	raw, err := c.do("POST", "/publish", req)
	if err != nil {
		return err
	}
	return printPublished(raw)
}

// readOwnerSecret reads the text a Bundle's owner secret is made of, held to
// the server's rules: UTF-8, not empty, at most 16 KiB.
func readOwnerSecret(file string) (*string, error) {
	data, err := os.ReadFile(file)
	if err != nil {
		return nil, fmt.Errorf("cannot read the owner secret: %w", err)
	}
	switch {
	case len(data) == 0:
		return nil, fmt.Errorf("the owner secret %s is empty", file)
	case len(data) > pagesMaxOwnerSecretBytes:
		return nil, fmt.Errorf("the owner secret %s is %d bytes; it may be at most %d KiB", file, len(data), pagesMaxOwnerSecretBytes>>10)
	case !utf8.Valid(data):
		return nil, fmt.Errorf("the owner secret %s is not UTF-8 text", file)
	}
	text := string(data)
	return &text, nil
}

// printPublished prints the page URL, its path in the site, and the public
// link when one was asked for.
func printPublished(raw []byte) error {
	var resp pagesPublishResp
	if err := json.Unmarshal(raw, &resp); err != nil || resp.URL == "" {
		// 2xx but not the expected {url,path} shape — show it raw rather than
		// swallow whatever the server actually said.
		fmt.Println(strings.TrimSpace(string(raw)))
		return nil
	}
	fmt.Println(resp.URL)
	if resp.Path != "" {
		fmt.Println(resp.Path)
	}
	if resp.PublicURL != "" {
		fmt.Println("public: " + resp.PublicURL)
	}
	if resp.Expires != "" {
		fmt.Println("expires: " + resp.Expires)
	}
	for _, w := range resp.Warnings {
		fmt.Fprintln(os.Stderr, "warning: "+w)
	}
	return nil
}

// pagesPublishBundle sends one HTML file, or every file under a directory, to
// /publish-bundle. The name sent is the file or directory name: it is the
// page's identity, so publishing the same name again updates the same page.
// Dotfiles and dot-directories (.git, .DS_Store) are skipped; the server
// refuses paths that start with a dot.
func pagesPublishBundle(path string, isDir bool, base pagesPublishReq, ownerSecret *string, state bool) error {
	req := pagesBundleReq{Status: base.Status, Shared: base.Shared, Public: base.Public, Expires: base.Expires, OwnerSecret: ownerSecret, State: state}
	var total int64
	add := func(rel string, data []byte) error {
		if int64(len(data)) > pagesMaxFileBytes {
			return fmt.Errorf("%s is %d bytes; one file may be at most %d MiB", rel, len(data), pagesMaxFileBytes>>20)
		}
		total += int64(len(data))
		if total > pagesMaxPublishBytes {
			return fmt.Errorf("the files add up to more than %d MiB, the limit for one publish", pagesMaxPublishBytes>>20)
		}
		if len(req.Files) >= pagesMaxFiles {
			return fmt.Errorf("a Bundle holds at most %d files", pagesMaxFiles)
		}
		f := pagesBundleFile{Path: rel, Content: string(data), Encoding: "utf-8"}
		if !utf8.Valid(data) {
			f.Content = base64.StdEncoding.EncodeToString(data)
			f.Encoding = "base64"
		}
		req.Files = append(req.Files, f)
		return nil
	}
	clean := filepath.Clean(path)
	req.Name = filepath.Base(clean)
	if !isDir {
		data, err := os.ReadFile(clean)
		if err != nil {
			return fmt.Errorf("cannot read %s: %w", path, err)
		}
		if err := add(req.Name, data); err != nil {
			return err
		}
	} else {
		err := filepath.WalkDir(clean, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if p == clean {
				return nil
			}
			if strings.HasPrefix(d.Name(), ".") {
				if d.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if d.IsDir() || !d.Type().IsRegular() {
				return nil
			}
			rel, err := filepath.Rel(clean, p)
			if err != nil {
				return err
			}
			data, err := os.ReadFile(p)
			if err != nil {
				return err
			}
			return add(filepath.ToSlash(rel), data)
		})
		if err != nil {
			return err
		}
		if len(req.Files) == 0 {
			return fmt.Errorf("%s has no files to publish", path)
		}
	}
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	c.http.Timeout = 0 // a 150 MiB upload on a slow link outlives the 30s default
	raw, err := c.do("POST", "/publish-bundle", req)
	if err != nil {
		return err
	}
	return printPublished(raw)
}

func pagesLinkArgs(args []string, verb string) (pagesShareReq, error) {
	var req pagesShareReq
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--shared":
			req.Shared = true
		case a == "--expires" && verb == "share":
			if i+1 < len(args) {
				req.Expires = args[i+1]
				i++
			}
		case !strings.HasPrefix(a, "-") && req.Page == "":
			req.Page = a
		}
	}
	if req.Page == "" {
		return req, fmt.Errorf("usage: homelab pages %s <page URL | name> [--shared]", verb)
	}
	return req, nil
}

// pagesShare makes a public link: pages.viktorbarzin.me/p/<random>/ opens the
// page with no login until it is revoked. The page stays in its Space.
func pagesShare(args []string) error {
	req, err := pagesLinkArgs(args, "share")
	if err != nil {
		return err
	}
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	raw, err := c.do("POST", "/share", req)
	if err != nil {
		return err
	}
	var resp struct {
		URL     string `json:"url"`
		Expires string `json:"expires"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil || resp.URL == "" {
		return fmt.Errorf("pages API returned no link: %s", strings.TrimSpace(string(raw)))
	}
	fmt.Println(resp.URL)
	if resp.Expires != "" {
		fmt.Println("expires: " + resp.Expires)
	}
	return nil
}

// pagesUnpublish deletes a page or Bundle from the caller's Space (or
// shared/), with its public links and Bundle URL. The pages repo's history
// keeps a copy, so a mistake can be restored.
func pagesUnpublish(args []string) error {
	req, err := pagesLinkArgs(args, "unpublish")
	if err != nil {
		return err
	}
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	raw, err := c.do("POST", "/unpublish", req)
	if err != nil {
		return err
	}
	var resp struct {
		Removed string `json:"removed"`
		Links   int    `json:"links"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil || resp.Removed == "" {
		return fmt.Errorf("pages API returned no result: %s", strings.TrimSpace(string(raw)))
	}
	fmt.Printf("removed %s and %d public link(s)\n", resp.Removed, resp.Links)
	return nil
}

// pagesState prints what a Bundle published with --state saved for its
// public link, or deletes it with --clear. With one link it prints the value
// alone, so a script can read it; with several, one "<link>\t<value>" line each.
func pagesState(args []string) error {
	var req pagesStateReq
	for _, a := range args {
		switch {
		case a == "--shared":
			req.Shared = true
		case a == "--clear":
			req.Clear = true
		case !strings.HasPrefix(a, "-") && req.Page == "":
			req.Page = a
		}
	}
	if req.Page == "" {
		return fmt.Errorf("usage: homelab pages state <page URL | name | public link> [--shared] [--clear]")
	}
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	raw, err := c.do("POST", "/state", req)
	if err != nil {
		return err
	}
	var resp pagesStateResp
	if err := json.Unmarshal(raw, &resp); err != nil || resp.Page == "" {
		return fmt.Errorf("pages API returned no result: %s", strings.TrimSpace(string(raw)))
	}
	if !resp.State {
		fmt.Fprintf(os.Stderr, "note: saved state is off for %s; publish it again with --state to turn it on\n", resp.Page)
	}
	switch {
	case len(resp.Links) == 0:
		fmt.Fprintf(os.Stderr, "%s has no public link, so nothing is saved\n", resp.Page)
	case req.Clear:
		fmt.Printf("cleared the saved state of %d public link(s) to %s\n", len(resp.Links), resp.Page)
	case len(resp.Links) == 1:
		if v := resp.Links[0].Value; v != nil {
			fmt.Println(*v)
		} else {
			fmt.Fprintln(os.Stderr, "nothing saved yet")
		}
	default:
		for _, l := range resp.Links {
			v := ""
			if l.Value != nil {
				v = *l.Value
			}
			fmt.Printf("%s\t%s\n", l.URL, v)
		}
	}
	return nil
}

func pagesUnshare(args []string) error {
	req, err := pagesLinkArgs(args, "unshare")
	if err != nil {
		return err
	}
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	raw, err := c.do("POST", "/unshare", req)
	if err != nil {
		return err
	}
	var resp struct {
		Removed int    `json:"removed"`
		Page    string `json:"page"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return fmt.Errorf("pages API returned a body this CLI cannot read: %w", err)
	}
	fmt.Printf("removed %d public link(s) to %s\n", resp.Removed, resp.Page)
	return nil
}

// pagesPreview renders a doc through the same service and writes the result to
// disk instead of publishing it. The point is verification: pages.viktorbarzin.me
// is owner-gated and 403s every automated client, and a user without a viktor/pages
// checkout has no renderer of their own, so this is the only way for them to
// SEE a page before it is on the site.
//
// The layout written is the site's own — assets at <dir>/assets/, page at
// <dir>/<file>.html — because the page links them as absolute /assets/... So
// serving <dir> as the document root reproduces the published page exactly,
// which a flat dump of one file would not.
func pagesPreview(args []string) error {
	req := pagesPreviewReq{Status: "draft"}
	var path, outDir string
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--shared":
			req.Shared = true
		case a == "--status":
			if i+1 < len(args) {
				req.Status = args[i+1]
				i++
			}
		case a == "--out":
			if i+1 < len(args) {
				outDir = args[i+1]
				i++
			}
		case !strings.HasPrefix(a, "-") && path == "":
			path = a
		}
	}
	if path == "" {
		return fmt.Errorf("usage: homelab pages preview <path/to/doc.md> [--shared] [--status draft|approved|executing|done] [--out DIR]")
	}
	content, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("cannot read %s: %w", path, err)
	}
	req.Content = string(content)
	req.Filename = filepath.Base(path)
	c, err := newPagesClient()
	if err != nil {
		return err
	}
	raw, err := c.do("POST", "/preview", req)
	if err != nil {
		return err
	}
	var resp pagesPreviewResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return fmt.Errorf("pages API returned a body this CLI cannot read: %w", err)
	}
	if resp.Filename == "" || resp.HTML == "" {
		return fmt.Errorf("pages API returned no rendered page")
	}
	if outDir == "" {
		outDir = defaultPreviewDir(strings.TrimSuffix(resp.Filename, ".html"))
	}
	pagePath, err := writePreview(outDir, resp)
	if err != nil {
		return err
	}
	fmt.Println(pagePath)
	fmt.Println(outDir)
	return nil
}

// defaultPreviewDir is where a preview lands when --out is not given: one
// directory per page, so re-previewing the same doc replaces the last render
// instead of leaving a trail.
//
// It must be PER USER. The devvm is shared, and a single /tmp/homelab-pages-preview
// owned by whoever ran the verb first is a directory every other user gets
// EACCES from — measured, not theorised: the first run as a second user failed
// exactly that way. The cache dir is per-user by construction; the uid-suffixed
// temp path is the fallback for an account with no HOME.
func defaultPreviewDir(slug string) string {
	if cache, err := os.UserCacheDir(); err == nil && cache != "" {
		return filepath.Join(cache, "homelab", "pages-preview", slug)
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("homelab-pages-preview-%d", os.Getuid()), slug)
}

// safeAssetPath accepts only a plain relative path, which is what the server
// sends ("assets/page.css"). Refusing the rest is deliberate: filepath.Clean
// would quietly rewrite "../../.ssh/id_rsa" into the output dir and write a
// file called id_rsa, and a silent rewrite is a worse answer than an error.
func safeAssetPath(name string) bool {
	if name == "" || filepath.IsAbs(name) || strings.ContainsRune(name, '\\') {
		return false
	}
	for _, seg := range strings.Split(name, "/") {
		if seg == "" || seg == "." || seg == ".." {
			return false
		}
	}
	return true
}

// writePreview lays the page and its assets out under dir and returns the page
// path. Asset keys come from the server; each one is re-checked here so a
// server that ever returned "../../.ssh/id_rsa" could not write through this
// client.
func writePreview(dir string, resp pagesPreviewResp) (string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", fmt.Errorf("cannot create %s: %w", dir, err)
	}
	root, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	for name, body := range resp.Assets {
		if !safeAssetPath(name) {
			return "", fmt.Errorf("refusing asset path outside %s: %q", root, name)
		}
		dest := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return "", fmt.Errorf("cannot create %s: %w", filepath.Dir(dest), err)
		}
		if err := os.WriteFile(dest, []byte(body), 0o644); err != nil {
			return "", fmt.Errorf("cannot write %s: %w", dest, err)
		}
	}
	page := filepath.Join(root, filepath.Base(resp.Filename))
	if err := os.WriteFile(page, []byte(resp.HTML), 0o644); err != nil {
		return "", fmt.Errorf("cannot write %s: %w", page, err)
	}
	return page, nil
}
