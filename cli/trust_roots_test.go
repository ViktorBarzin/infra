package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// selfSignedCA returns a CA certificate and its PEM encoding.
func selfSignedCA(t *testing.T, name string) (*x509.Certificate, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: name},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return cert, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
}

func trusts(pool *x509.CertPool, cert *x509.Certificate) bool {
	_, err := cert.Verify(x509.VerifyOptions{Roots: pool})
	return err == nil
}

// A root copied by hand into /etc/ssl/certs, without update-ca-certificates,
// is in no bundle. Go's own loader trusts it, so the CLI must too.
func TestLoadTrustRootsKeepsRootsOnlyInTheDirectory(t *testing.T) {
	dir := t.TempDir()
	bundleCA, bundlePEM := selfSignedCA(t, "in bundle")
	handCA, handPEM := selfSignedCA(t, "copied by hand")
	bundle := filepath.Join(dir, "ca-certificates.crt")
	if err := os.WriteFile(bundle, bundlePEM, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "corp-root.pem"), handPEM, 0o644); err != nil {
		t.Fatal(err)
	}
	// The links update-ca-certificates makes: one per bundled certificate and
	// a hash link beside it. The loader may skip them; they must not break it.
	if err := os.Symlink("/usr/share/ca-certificates/mozilla/Example.crt", filepath.Join(dir, "Example.pem")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("corp-root.pem", filepath.Join(dir, "1a2b3c4d.0")); err != nil {
		t.Fatal(err)
	}

	pool := loadTrustRoots(bundle, []string{dir, filepath.Join(dir, "missing")})
	if pool == nil {
		t.Fatal("loadTrustRoots returned nil with a bundle present")
	}
	if !trusts(pool, bundleCA) {
		t.Error("the bundle's root is not trusted")
	}
	if !trusts(pool, handCA) {
		t.Error("the root that is only in the directory is not trusted")
	}
}

// Without the bundle the CLI must fall back to Go's own loader (nil pool).
func TestLoadTrustRootsWithoutBundleFallsBack(t *testing.T) {
	dir := t.TempDir()
	if pool := loadTrustRoots(filepath.Join(dir, "ca-certificates.crt"), []string{dir}); pool != nil {
		t.Fatal("want nil (Go's system pool) when the bundle is missing")
	}
}

// SSL_CERT_FILE and SSL_CERT_DIR are honoured by Go's own loader; the CLI
// must leave the choice to it.
func TestSystemTrustRootsHonoursCertEnv(t *testing.T) {
	for _, name := range []string{"SSL_CERT_FILE", "SSL_CERT_DIR"} {
		getenv := func(k string) string {
			if k == name {
				return "/somewhere"
			}
			return ""
		}
		if pool := systemTrustRoots(getenv); pool != nil {
			t.Errorf("%s set: want nil (Go's system pool)", name)
		}
	}
}
