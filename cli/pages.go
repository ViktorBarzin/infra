package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// defaultPagesURL is the pages-publish service (renders a markdown doc to a
// styled HTML page served at pages.viktorbarzin.me). Overridable via
// PAGES_API_URL for tests / alternate deployments.
const defaultPagesURL = "https://pages-publish.viktorbarzin.me"

type pagesClient struct {
	base string
	key  string
	http *http.Client
}

func resolvePagesBase() string {
	if b, _ := agentEnv("PAGES_API_URL"); b != "" {
		return strings.TrimRight(b, "/")
	}
	return defaultPagesURL
}

// newPagesClient talks straight to the pages-publish HTTP API. The API key is
// mandatory (the service is owner-only); base is env-overridable for tests.
func newPagesClient() (*pagesClient, error) {
	key, err := agentEnv("PAGES_API_KEY")
	if err != nil {
		return nil, err
	}
	if key == "" {
		return nil, fmt.Errorf("no pages API key — set PAGES_API_KEY, or add it to %s", agentKeysPath())
	}
	return &pagesClient{base: resolvePagesBase(), key: key, http: &http.Client{Timeout: 30 * time.Second}}, nil
}

func (c *pagesClient) do(method, path string, body interface{}) ([]byte, error) {
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, c.base+path, r)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	out, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return nil, fmt.Errorf("pages API %s %s -> %d: %s", method, path, resp.StatusCode, strings.TrimSpace(string(out)))
	}
	return out, nil
}

// pagesPublishReq is the POST /publish body. All four fields are always sent
// (status defaults to "draft", shared to false) so the server never has to
// guess an omitted value.
type pagesPublishReq struct {
	Content  string `json:"content"`
	Filename string `json:"filename"`
	Status   string `json:"status"`
	Shared   bool   `json:"shared"`
	Public   bool   `json:"public"`
	// Expires is "<N>d" or "never"; left out, the server applies its rule
	// (new pages 90 days, existing pages keep their own lifetime).
	Expires string `json:"expires,omitempty"`
}

// pagesBundleFile is one file of a POST /publish-bundle body; binary files go
// as base64.
type pagesBundleFile struct {
	Path     string `json:"path"`
	Content  string `json:"content"`
	Encoding string `json:"encoding"`
}

// pagesBundleReq is the POST /publish-bundle body sent with a user's API key:
// one .html file (a page) or a directory's files (a Bundle). Name is the file
// or directory name, which identifies the page across publishes.
type pagesBundleReq struct {
	Name    string            `json:"name"`
	Files   []pagesBundleFile `json:"files"`
	Status  string            `json:"status"`
	Shared  bool              `json:"shared"`
	Public  bool              `json:"public"`
	Expires string            `json:"expires,omitempty"`
	// OwnerSecret is a Bundle's owner secret (--owner-secret); left out, the
	// server removes any secret stored before.
	OwnerSecret *string `json:"owner_secret,omitempty"`
	// State turns on per-link saved state (--state); left out, the server
	// turns it off and keeps any value saved before.
	State bool `json:"state,omitempty"`
}

// pagesStateReq is the POST /state body: show, or clear, the saved values of
// a Bundle's public links.
type pagesStateReq struct {
	Page   string `json:"page"`
	Shared bool   `json:"shared"`
	Clear  bool   `json:"clear"`
}

// pagesStateResp is the POST /state answer. Value is null when nothing is saved.
type pagesStateResp struct {
	Page  string `json:"page"`
	State bool   `json:"state"`
	Links []struct {
		URL   string  `json:"url"`
		Value *string `json:"value"`
	} `json:"links"`
}

// pagesShareReq is the POST /share and /unshare body.
type pagesShareReq struct {
	Page    string `json:"page"`
	Shared  bool   `json:"shared"`
	Expires string `json:"expires,omitempty"`
}

// pagesPublishResp is the POST /publish response: the served page URL and its
// path within the pages site.
type pagesPublishResp struct {
	URL       string   `json:"url"`
	Path      string   `json:"path"`
	PublicURL string   `json:"public_url"`
	Expires   string   `json:"expires"`
	Warnings  []string `json:"warnings"`
}

// pagesPreviewReq is the POST /preview body. Same shape as publish so a caller
// can preview with the flags it is about to publish with.
type pagesPreviewReq struct {
	Content  string `json:"content"`
	Filename string `json:"filename"`
	Status   string `json:"status"`
	Shared   bool   `json:"shared"`
}

// pagesPreviewResp is the POST /preview response: one rendered page plus the
// /assets/* files it links, keyed by the path the page references them at.
type pagesPreviewResp struct {
	Filename string            `json:"filename"`
	HTML     string            `json:"html"`
	Assets   map[string]string `json:"assets"`
}
