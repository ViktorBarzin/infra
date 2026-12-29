package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	dto "github.com/prometheus/client_model/go"
	"github.com/prometheus/common/expfmt"
	"github.com/prometheus/common/model"
)

const maxBody = 32 << 20

func get(ctx context.Context, client *http.Client, url string, header http.Header) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	for k, v := range header {
		req.Header[k] = v
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBody))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET %s: %s", url, resp.Status)
	}
	return body, nil
}

// proxmoxClient reads the VM list with the controller's read-only token
// (detect.proxmox). /cluster/resources needs no node name and lists the VMs
// the token may audit. PVE's certificate is self-signed, so TLS is not
// verified, as in every bpg stack (insecure = true).
type proxmoxClient struct {
	url    string // https://192.168.1.127:8006
	token  string // cold-start@pve!controller=<uuid>
	client *http.Client
}

func newProxmoxClient(url, token string) *proxmoxClient {
	return &proxmoxClient{
		url:   strings.TrimRight(url, "/"),
		token: token,
		client: &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, //nolint:gosec // PVE self-signed certificate
		}},
	}
}

func (p *proxmoxClient) VMs(ctx context.Context) ([]VM, error) {
	body, err := get(ctx, p.client, p.url+"/api2/json/cluster/resources?type=vm",
		http.Header{"Authorization": {"PVEAPIToken=" + p.token}})
	if err != nil {
		return nil, err
	}
	return parseProxmoxResources(body)
}

func parseProxmoxResources(body []byte) ([]VM, error) {
	var resp struct {
		Data []struct {
			Name     string `json:"name"`
			Type     string `json:"type"`
			Status   string `json:"status"`
			Uptime   int64  `json:"uptime"`
			Template int    `json:"template"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return nil, fmt.Errorf("proxmox resources: %w", err)
	}
	var out []VM
	for _, r := range resp.Data {
		if r.Type != "qemu" || r.Template != 0 {
			continue
		}
		out = append(out, VM{Name: r.Name, Status: r.Status, Uptime: time.Duration(r.Uptime) * time.Second})
	}
	return out, nil
}

// promReader reads a Prometheus text endpoint.
type promReader struct {
	url    string
	client *http.Client
}

func (p *promReader) Read(ctx context.Context) (map[string]*dto.MetricFamily, error) {
	body, err := get(ctx, p.client, p.url, nil)
	if err != nil {
		return nil, err
	}
	return parseMetrics(string(body))
}

func parseMetrics(text string) (map[string]*dto.MetricFamily, error) {
	parser := expfmt.NewTextParser(model.UTF8Validation)
	return parser.TextToMetricFamilies(strings.NewReader(text))
}

// graphClient reads the service graph's GET /v1/graph (graph.cache).
type graphClient struct {
	url    string
	client *http.Client
}

func (g *graphClient) Fetch(ctx context.Context) (*SourceGraph, error) {
	body, err := get(ctx, g.client, g.url, nil)
	if err != nil {
		return nil, err
	}
	var sg SourceGraph
	if err := json.Unmarshal(body, &sg); err != nil {
		return nil, fmt.Errorf("service graph: %w", err)
	}
	return &sg, nil
}
