package main

import (
	"crypto/tls"
	"crypto/x509"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
)

// The roots every HTTPS client in the CLI trusts.
//
// Go's own loader (crypto/x509, root_unix.go) reads the system bundle and then
// parses every file in /etc/ssl/certs. On Debian, Ubuntu and Alpine that
// directory holds the bundle itself and one link per bundled certificate, both
// made by update-ca-certificates from the same sources, so a fresh process
// parses each root two or three times: 18.6 ms against 4.6 ms for the bundle
// alone on the devvm. Every homelab call is a fresh process.
//
// trustRoots builds the same set of roots with one parse each: the bundle, then
// any file in the directories that update-ca-certificates did not make, such as
// a certificate copied in by hand. It returns nil, which means Go's own loader,
// when SSL_CERT_FILE or SSL_CERT_DIR is set, off Linux, or without the bundle.

const systemCertBundle = "/etc/ssl/certs/ca-certificates.crt"

// The directories Go reads on Linux (crypto/x509, root_linux.go).
var systemCertDirs = []string{"/etc/ssl/certs", "/etc/pki/tls/certs"}

// update-ca-certificates builds the bundle and links the directory entries from
// these trees, so a link into them holds a certificate the bundle already has.
var bundledCertSources = []string{"/usr/share/ca-certificates/", "/usr/local/share/ca-certificates/"}

var trustRoots = sync.OnceValue(func() *x509.CertPool { return systemTrustRoots(os.Getenv) })

func systemTrustRoots(getenv func(string) string) *x509.CertPool {
	if runtime.GOOS != "linux" || getenv("SSL_CERT_FILE") != "" || getenv("SSL_CERT_DIR") != "" {
		return nil
	}
	return loadTrustRoots(systemCertBundle, systemCertDirs)
}

// loadTrustRoots returns the roots in bundle and in the files of dirs that are
// not bundled already, or nil when bundle holds no certificate.
func loadTrustRoots(bundle string, dirs []string) *x509.CertPool {
	data, err := os.ReadFile(bundle)
	if err != nil {
		return nil
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(data) {
		return nil
	}
	for _, dir := range dirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			path := filepath.Join(dir, e.Name())
			if path == bundle || bundledOrDuplicate(path, e) {
				continue
			}
			if data, err := os.ReadFile(path); err == nil {
				pool.AppendCertsFromPEM(data)
			}
		}
	}
	return pool
}

// bundledOrDuplicate reports whether a directory entry is a link into the
// bundle's sources, or a hash link to a file in the same directory (Go skips
// those too: the file is read under its own name).
func bundledOrDuplicate(path string, e fs.DirEntry) bool {
	if e.Type()&fs.ModeSymlink == 0 {
		return false
	}
	target, err := os.Readlink(path)
	if err != nil {
		return false
	}
	if !strings.Contains(target, "/") {
		return true
	}
	for _, src := range bundledCertSources {
		if strings.HasPrefix(target, src) {
			return true
		}
	}
	return false
}

// trustTLSConfig is the TLS config for a transport the CLI builds itself.
func trustTLSConfig() *tls.Config { return &tls.Config{RootCAs: trustRoots()} }

// stdTransport is net/http's default transport, taken before init replaces it.
var stdTransport = http.DefaultTransport.(*http.Transport)

// defaultTransport is net/http's default transport with the CLI's roots.
var defaultTransport = sync.OnceValue(func() *http.Transport {
	t := stdTransport.Clone()
	t.TLSClientConfig = trustTLSConfig()
	return t
})

// lazyDefaultTransport builds defaultTransport on the first request, so a verb
// that makes none never loads the roots.
type lazyDefaultTransport struct{}

func (lazyDefaultTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	return defaultTransport().RoundTrip(r)
}

func (lazyDefaultTransport) CloseIdleConnections() { defaultTransport().CloseIdleConnections() }

// Every client with no Transport of its own (http.DefaultClient,
// &http.Client{Timeout: ...}) uses http.DefaultTransport. Code that needs a
// copy to change calls defaultTransport().Clone() instead of asserting
// http.DefaultTransport's type.
func init() { http.DefaultTransport = lazyDefaultTransport{} }
