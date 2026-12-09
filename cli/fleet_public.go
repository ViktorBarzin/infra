package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"time"
)

// The fleet hostnames exist only in Cloudflare: inside the home networks and
// the cluster the internal viktorbarzin.me zone answers NXDOMAIN or the
// wildcard for them (docs/architecture/ha-fleet.md). A public check therefore
// resolves the name through public DNS-over-HTTPS and dials the edge address
// it gets, as a client at a site would.

const fleetPublicDoH = "https://1.1.1.1/dns-query"

// Cloudflare's browser integrity check refuses Go's default user agent.
const fleetPublicUA = "Mozilla/5.0 (compatible; homelab-fleet)"

type fleetPublicCheck struct {
	doh   string         // DNS-over-HTTPS JSON endpoint
	port  string         // the edge port, 443
	roots *x509.CertPool // nil: the system roots
}

func realFleetServing(host string) error {
	return fleetPublicCheck{doh: fleetPublicDoH, port: "443"}.serving(host)
}

// serving answers nil when https://host/manifest.json answers 200.
func (c fleetPublicCheck) serving(host string) error {
	ip, err := c.resolve(host)
	if err != nil {
		return err
	}
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	client := &http.Client{
		Timeout: 20 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return dialer.DialContext(ctx, network, net.JoinHostPort(ip, c.port))
			},
			TLSClientConfig: &tls.Config{ServerName: host, RootCAs: c.roots, MinVersion: tls.VersionTLS12},
		},
	}
	req, err := http.NewRequest(http.MethodGet, "https://"+host+"/manifest.json", nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", fleetPublicUA)
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("%s via %s: %w", host, ip, err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s via %s answered %d", host, ip, resp.StatusCode)
	}
	return nil
}

// resolve returns the first public A record of host.
func (c fleetPublicCheck) resolve(host string) (string, error) {
	req, err := http.NewRequest(http.MethodGet, c.doh+"?type=A&name="+url.QueryEscape(host), nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Accept", "application/dns-json")
	client := &http.Client{Timeout: 10 * time.Second}
	if c.roots != nil {
		client.Transport = &http.Transport{TLSClientConfig: &tls.Config{RootCAs: c.roots, MinVersion: tls.VersionTLS12}}
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("resolving %s: %w", host, err)
	}
	defer resp.Body.Close()
	var out struct {
		Answer []struct {
			Type int    `json:"type"`
			Data string `json:"data"`
		} `json:"Answer"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return "", fmt.Errorf("resolving %s: %w", host, err)
	}
	for _, a := range out.Answer {
		if a.Type == 1 && net.ParseIP(a.Data) != nil {
			return a.Data, nil
		}
	}
	return "", fmt.Errorf("%s has no public A record", host)
}
