// Command cold-start-controller brings the cluster back in order after a
// Cold start (spec 014, ADR-0068): it detects that every Kubernetes VM
// restarted, holds the user-facing and nice-to-have groups with
// GoKubeDownscaler's annotations, and releases them along the dependency
// graph at the pace the disk allows.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
)

func getenv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	if err := run(log); err != nil {
		log.Error("exit", "err", err)
		os.Exit(1)
	}
}

func run(log *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	token := os.Getenv("PVE_TOKEN")
	if token == "" {
		return errors.New("PVE_TOKEN is empty")
	}
	cfg, err := rest.InClusterConfig()
	if err != nil {
		return err
	}
	// A Hold writes a few hundred objects; client-go's default 5 QPS would
	// take minutes, and the Hold must land within 60 s (detect.cold-start).
	cfg.QPS, cfg.Burst, cfg.Timeout = 50, 100, 20*time.Second
	kube, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		return err
	}
	httpc := &http.Client{Timeout: 10 * time.Second}
	host, err := newHostReader(getenv("HOST_NODE_EXPORTER_URL", "http://192.168.1.127:9100/metrics"), httpc)
	if err != nil {
		return err
	}
	m := newMetrics(func() int64 { return time.Now().Unix() })
	c := &Controller{
		kube:      kube,
		pve:       newProxmoxClient(getenv("PVE_URL", "https://192.168.1.127:8006"), token),
		etcd:      &promReader{url: getenv("ETCD_METRICS_URL", "http://127.0.0.1:2381/metrics"), metric: metricFsync, client: httpc},
		host:      host,
		graphSrc:  &graphClient{url: getenv("SERVICE_GRAPH_URL", "http://goldmane-edge-aggregator.goldmane-edge-aggregator.svc.cluster.local:8080/v1/graph"), client: httpc},
		namespace: getenv("NAMESPACE", "cold-start-controller"),
		now:       func() time.Time { return time.Now().UTC() },
		log:       log,
		metrics:   m,
	}

	h := &health{now: time.Now}
	mux := http.NewServeMux()
	mux.Handle("/metrics", promhttp.HandlerFor(m.reg, promhttp.HandlerOpts{}))
	mux.HandleFunc("/healthz", h.live)
	mux.HandleFunc("/readyz", h.ready)
	srv := &http.Server{Addr: getenv("METRICS_ADDR", ":9464"), Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("metrics server", "err", err)
			stop()
		}
	}()
	defer func() { _ = srv.Shutdown(context.Background()) }()

	// The API server may still be coming up after a boot: keep trying.
	for {
		if err := c.Init(ctx); err == nil {
			break
		} else {
			log.Warn("init, trying again", "err", err)
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(5 * time.Second):
		}
	}
	log.Info("started", "phase", c.state.Phase, "coldStartKey", c.state.ColdStartKey)

	ticker := time.NewTicker(tickEvery)
	defer ticker.Stop()
	for {
		c.Tick(ctx)
		h.ticked()
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
		}
	}
}

// health answers the probes from the time of the last tick.
type health struct {
	now      func() time.Time
	lastTick atomic.Int64 // Unix seconds, 0 before the first tick
}

func (h *health) ticked() { h.lastTick.Store(h.now().Unix()) }

// live fails after 5 min without a tick. Before the first tick it passes:
// Init waits for the API server after a boot.
func (h *health) live(w http.ResponseWriter, _ *http.Request) {
	if t := h.lastTick.Load(); t != 0 && h.now().Sub(time.Unix(t, 0)) > 5*time.Minute {
		http.Error(w, "no tick for 5 min", http.StatusServiceUnavailable)
		return
	}
	_, _ = w.Write([]byte("ok\n"))
}

// ready passes once the first tick has run.
func (h *health) ready(w http.ResponseWriter, _ *http.Request) {
	if h.lastTick.Load() == 0 {
		http.Error(w, "no tick yet", http.StatusServiceUnavailable)
		return
	}
	_, _ = w.Write([]byte("ok\n"))
}
