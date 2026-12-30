package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/golang/glog"
	"github.com/nightlyone/lockfile"
)

// idracCredentials carries the iDRAC base URL ("https://<host>") plus basic-auth
// creds. idrac_utils.go derives the Redfish system + reset-action URLs from url.
type idracCredentials = struct {
	url      string
	username string
	password string
}

// config is the fully-resolved runtime configuration (flag defaults, then env
// override — env wins so secrets can be sourced out-of-band, e.g. from Vault).
type config struct {
	idrac                idracCredentials
	snmpTarget           string
	snmpCommunity        string
	pushgatewayURL       string
	stateFile            string
	sysBlock             string // sysfs block devices, for the NAS disks' spin state
	cacheDir             string // RAM copies of the state and issue files (quiet_store.go)
	disableFile          string
	shutdownMinMinutes   int   // shut down when UPS minutes-remaining < this while on battery
	powerOnMinChargePct  int   // only power on when UPS charge% >= this
	mainsStableDwellSecs int64 // and mains has been continuously on-line >= this
	dryRun               bool  // -dryRun: act on nothing, as with the disable file

	// The boot watchdog (specs/008-host-boot, boot_*.go). It runs only when
	// its ssh key exists, so a NAS without the key keeps the power logic alone.
	boot         bootConfig
	pveHost      string
	sshKey       string
	knownHosts   string
	slackToken   string
	forgejoURL   string
	forgejoRepo  string
	forgejoToken string
}

// watchdogState persists between the 5-minute runs (the process is stateless
// otherwise). It backs both the mains-stability dwell timer and the latched
// "last actuation attempt + outcome" observability signals.
type watchdogState struct {
	MainsOnlineSince    int64 `json:"mains_online_since"`    // unix s; 0 = on battery / unknown
	LastShutdownAttempt int64 `json:"last_shutdown_attempt"` // unix s; 0 = never
	LastShutdownError   bool  `json:"last_shutdown_error"`
	LastPowerOnAttempt  int64 `json:"last_power_on_attempt"` // unix s; 0 = never
	LastPowerOnError    bool  `json:"last_power_on_error"`

	Boot bootState `json:"boot"` // the boot watchdog's window and report
}

// metrics is the snapshot pushed to the Prometheus Pushgateway at the end of
// every run (best-effort; a failed push never fails the run).
type metrics struct {
	up                int // 1 iff iDRAC power-state AND UPS SNMP were both read OK
	actuationDisabled int
	haveServer        bool
	serverOn          int
	haveUPS           bool
	onMains           int
	chargePct         int64
	minutesRemaining  int64
	secondsOnBattery  int64
	batteryStatus     int64
	mainsStableSecs   int64

	// the boot watchdog, when it ran with the host On
	haveBoot          bool
	bootWrapperUp     int
	bootWindowOpen    int
	bootLCMarkAge     int64
	bootPendingPosts  int64
	bootPendingIssues int64

	// latched from state; always pushed so the alerts survive across runs
	lastShutdownAttempt int64
	lastShutdownError   int
	lastPowerOnAttempt  int64
	lastPowerOnError    int
}

func main() {
	cfg := loadConfig()

	// watchdog.one-action: a run that finds another still going exits
	// without acting (a hand-started drill and the DSM task can overlap).
	lock, err := tryGetLock()
	if err != nil {
		glog.Warningf("another watchdog run holds the lock (%v); exiting without acting", err)
		glog.Flush()
		return
	}
	defer lock.Unlock()

	m := &metrics{}
	runErr := run(cfg, m)
	if runErr != nil {
		glog.Errorf("watchdog run error: %v", runErr)
	}
	pushMetrics(cfg, m) // best-effort; must run even after a run error
	glog.Flush()
	if runErr != nil {
		os.Exit(1)
	}
}

func loadConfig() config {
	idracUsername := flag.String("idracUsername", "root", "iDRAC username (env IDRAC_USERNAME)")
	idracPassword := flag.String("idracPassword", "", "iDRAC password (env IDRAC_PASSWORD; set in powercheck.env on the NAS)")
	idracHost := flag.String("idracHost", "192.168.1.4", "iDRAC host (env IDRAC_HOST)")
	snmpTarget := flag.String("snmpTarget", "192.168.1.5", "UPS SNMP target (env SNMP_TARGET)")
	snmpCommunity := flag.String("snmpCommunity", "Public0", "UPS SNMP community (env SNMP_COMMUNITY)")
	pushgateway := flag.String("pushgateway", "http://10.0.20.100:30091", "Prometheus Pushgateway base URL; empty disables (env PUSHGATEWAY_URL)")
	stateFile := flag.String("stateFile", "powercheck-state.json", "watchdog state file (env STATE_FILE)")
	cacheDir := flag.String("cacheDir", "/tmp/powercheck", "RAM (tmpfs) directory for the state and issue files' working copies (env CACHE_DIR)")
	disableFile := flag.String("disableFile", "powercheck.disable", "if this file exists, run in DRY-RUN: log decisions, issue no iDRAC reset (env DISABLE_FILE)")
	shutdownMinMinutes := flag.Int("shutdownMinMinutes", 20, "shut down when UPS minutes-remaining drops below this while on battery (env SHUTDOWN_MIN_MINUTES)")
	powerOnMinChargePct := flag.Int("powerOnMinChargePct", 50, "only power on when UPS charge percentage is at least this (env POWERON_MIN_CHARGE_PCT)")
	mainsStableDwellMinutes := flag.Int("mainsStableDwellMinutes", 10, "only power on after mains has been continuously on-line for this many minutes (env MAINS_STABLE_DWELL_MINUTES)")
	pveURL := flag.String("pveURL", "https://192.168.1.127:8006/", "Proxmox web UI the boot watchdog checks (env PVE_URL)")
	drill := flag.Bool("drill", false, "open a boot watchdog drill window now")
	drillAge := flag.Duration("drillAge", 0, "backdate the drill window by this much, e.g. 16m")
	dryRun := flag.Bool("dryRun", false, "act on nothing: log and report what the run would do")
	flag.Parse()

	host := envStr("IDRAC_HOST", *idracHost)
	return config{
		idrac: idracCredentials{
			url:      "https://" + host,
			username: envStr("IDRAC_USERNAME", *idracUsername),
			password: envStr("IDRAC_PASSWORD", *idracPassword),
		},
		snmpTarget:           envStr("SNMP_TARGET", *snmpTarget),
		snmpCommunity:        envStr("SNMP_COMMUNITY", *snmpCommunity),
		pushgatewayURL:       envStr("PUSHGATEWAY_URL", *pushgateway),
		stateFile:            envStr("STATE_FILE", *stateFile),
		cacheDir:             envStr("CACHE_DIR", *cacheDir),
		sysBlock:             envStr("SYS_BLOCK", "/sys/block"),
		disableFile:          envStr("DISABLE_FILE", *disableFile),
		shutdownMinMinutes:   int(envInt("SHUTDOWN_MIN_MINUTES", int64(*shutdownMinMinutes))),
		powerOnMinChargePct:  int(envInt("POWERON_MIN_CHARGE_PCT", int64(*powerOnMinChargePct))),
		mainsStableDwellSecs: envInt("MAINS_STABLE_DWELL_MINUTES", int64(*mainsStableDwellMinutes)) * 60,
		dryRun:               *dryRun,
		boot: bootConfig{
			pveURL:       envStr("PVE_URL", *pveURL),
			markerURL:    envStr("MAINTENANCE_MARKER_URL", "https://test-failover.viktorbarzin.me/.well-known/maintenance-window"),
			disableFile:  envStr("DISABLE_FILE", *disableFile),
			issuesFile:   envStr("BOOT_ISSUES_FILE", "boot-issues.json"),
			cacheDir:     envStr("CACHE_DIR", *cacheDir),
			slackChannel: envStr("SLACK_CHANNEL", "alerts"),
			drill:        *drill,
			drillAge:     *drillAge,
			dryRun:       *dryRun,
		},
		pveHost:      envStr("PVE_HOST", "192.168.1.127"),
		sshKey:       envStr("BOOT_SSH_KEY", "boot-watchdog.key"),
		knownHosts:   envStr("BOOT_KNOWN_HOSTS", "known_hosts"),
		slackToken:   envStr("SLACK_BOT_TOKEN", ""),
		forgejoURL:   envStr("FORGEJO_URL", "https://forgejo.viktorbarzin.me/api/v1"),
		forgejoRepo:  envStr("FORGEJO_REPO", "viktor/infra"),
		forgejoToken: envStr("FORGEJO_TOKEN", ""),
	}
}

// bootRunnerFor wires the boot watchdog to the real world, or returns nil
// when its ssh key is missing.
func bootRunnerFor(cfg config) *bootRunner {
	if !fileExists(cfg.sshKey) {
		glog.Warningf("boot watchdog off: no ssh key at %s", cfg.sshKey)
		return nil
	}
	b := &bootRunner{
		cfg:   cfg.boot,
		now:   time.Now,
		host:  sshWrapper{host: cfg.pveHost, key: cfg.sshKey, knownHosts: cfg.knownHosts, timeout: 20 * time.Second},
		probe: netProber{},
		idrac: idracClient{cred: cfg.idrac},
	}
	if cfg.slackToken != "" {
		b.slack = slackClient{base: "https://slack.com/api", token: cfg.slackToken, http: &http.Client{Timeout: 10 * time.Second}}
	}
	if cfg.forgejoToken != "" {
		b.forgejo = forgejoClient{base: cfg.forgejoURL, repo: cfg.forgejoRepo, token: cfg.forgejoToken, http: &http.Client{Timeout: 10 * time.Second}}
	}
	return b
}

// runBoot runs the boot logic after the power logic. gate is the power-on
// gate the host heal needs; it is closed when the UPS could not be read.
func runBoot(cfg config, m *metrics, st *watchdogState, powerState string, gate upsGate, powerActed bool) {
	// A fault in the boot logic must not cost the power logic its state save
	// or its metrics push (watchdog.mode).
	defer func() {
		if r := recover(); r != nil {
			glog.Errorf("boot watchdog panic: %v", r)
		}
	}()
	b := bootRunnerFor(cfg)
	if b == nil {
		if powerState == "On" {
			// A missing key is a blind watchdog: PowercheckBootWatchdogBlind
			// needs the gauges to see it.
			m.haveBoot = true
		}
		return
	}
	b.save = func() error { return saveState(cfg.state(), *st) }
	b.cfg.kernelAddr = net.JoinHostPort(cfg.pveHost, "22")
	s := b.run(&st.Boot, powerState, gate, powerActed)
	if powerState == "On" {
		m.haveBoot = true
		m.bootWrapperUp, m.bootWindowOpen = b2i(s.wrapperUp), b2i(s.windowOpen)
		m.bootLCMarkAge = s.lcMarkAge
		m.bootPendingPosts, m.bootPendingIssues = int64(s.pendingPosts), int64(s.pendingIssues)
	}
}

func run(cfg config, m *metrics) error {
	st := loadState(cfg.state())
	syncMetricsFromState(m, st) // so latched signals are pushed even on early return

	glog.Info("Checking server power state via iDRAC Redfish")
	powerState, err := checkPowerState(cfg.idrac)
	if err != nil {
		return fmt.Errorf("check power state: %w", err)
	}
	m.haveServer = true
	if powerState == "On" {
		m.serverOn = 1
	}
	glog.Infof("Server power state: %s", powerState)

	glog.Info("Checking UPS state via SNMP")
	snmp := getSNMPClient(cfg.snmpTarget, cfg.snmpCommunity)
	if err := snmp.Connect(); err != nil {
		st.MainsOnlineSince = 0 // unknown mains -> restart the dwell (fail-safe)
		saveState(cfg.state(), st)
		upsErr := fmt.Errorf("connect UPS SNMP %s: %w", cfg.snmpTarget, err)
		runBoot(cfg, m, &st, powerState, upsGate{why: upsErr.Error()}, false)
		saveState(cfg.state(), st)
		return upsErr
	}
	defer snmp.Conn.Close()

	ups, err := getPowerState(snmp)
	if err != nil {
		st.MainsOnlineSince = 0
		saveState(cfg.state(), st)
		upsErr := fmt.Errorf("read UPS SNMP: %w", err)
		runBoot(cfg, m, &st, powerState, upsGate{why: upsErr.Error()}, false)
		saveState(cfg.state(), st)
		return upsErr
	}
	m.haveUPS = true
	m.chargePct = int64(ups.chargePercent)
	m.minutesRemaining = int64(ups.minutesRemaining)
	m.secondsOnBattery = ups.secondsOnBattery
	m.batteryStatus = int64(ups.batteryStatus)

	// On mains iff line voltage present AND the UPS reports zero elapsed time on
	// battery. Both together avoid acting during the transfer transient.
	onMains := ups.inputVoltage > 0 && ups.secondsOnBattery == 0
	if onMains {
		m.onMains = 1
	}

	// Mains-stability dwell tracking (persisted; the process itself is stateless).
	now := time.Now().Unix()
	if onMains {
		if st.MainsOnlineSince == 0 {
			st.MainsOnlineSince = now // first observation of mains back
		}
	} else {
		st.MainsOnlineSince = 0 // on battery -> reset the dwell
	}
	var mainsStableSecs int64
	if onMains && st.MainsOnlineSince > 0 && now >= st.MainsOnlineSince {
		mainsStableSecs = now - st.MainsOnlineSince
	}
	m.mainsStableSecs = mainsStableSecs
	m.up = 1

	dryRun := fileExists(cfg.disableFile) || cfg.dryRun
	if dryRun {
		m.actuationDisabled = 1
		glog.Warningf("Actuation DISABLED (%s present or -dryRun) — decisions logged as [DRY-RUN], no iDRAC reset will be issued.", cfg.disableFile)
	}

	var acted bool
	switch powerState {
	case "On":
		acted = handleWhenServerOn(cfg, ups, onMains, dryRun, &st)
	case "Off":
		acted = handleWhenServerOff(cfg, ups, onMains, mainsStableSecs, dryRun, &st)
	default:
		saveState(cfg.state(), st)
		return fmt.Errorf("unknown server power state %q", powerState)
	}

	// The host heal uses the same gate as power-on (watchdog.host-heal).
	gate := upsGate{ok: decideWhenOff(ups, onMains, mainsStableSecs, cfg.powerOnMinChargePct, cfg.mainsStableDwellSecs) == actPowerOn}
	if !gate.ok {
		gate.why = fmt.Sprintf("on mains %v, charge %d%% (needs %d%%), mains stable %ds (needs %ds)",
			onMains, ups.chargePercent, cfg.powerOnMinChargePct, mainsStableSecs, cfg.mainsStableDwellSecs)
	}
	runBoot(cfg, m, &st, powerState, gate, acted)

	saveState(cfg.state(), st)
	syncMetricsFromState(m, st)
	return nil
}

// powerAction is the decision the watchdog algorithm reaches for a given
// (server power state, UPS state). Extracted as pure functions (decideWhenOn /
// decideWhenOff) so the algorithm is unit-testable — a power outage can be
// SIMULATED with fabricated UPS inputs without touching the real iDRAC/UPS/host.
type powerAction int

const (
	actNone              powerAction = iota // server On, on mains — nothing to do
	actWaitOnBattery                        // server On, on battery, runtime still above threshold
	actShutdown                             // server On, on battery, runtime below threshold — shut down
	actHoldOnBattery                        // server Off, still on battery — do NOT power on
	actHoldLowCharge                        // server Off, on mains, charge below threshold — hold
	actHoldMainsUnstable                    // server Off, on mains, charge OK, mains not stable long enough — hold
	actPowerOn                              // server Off, on mains, charge OK, mains stable — power on
)

// decideWhenOn is the shutdown-side algorithm (server power state == On).
func decideWhenOn(ups UPSPowerState, onMains bool, shutdownMinMinutes int) powerAction {
	if onMains {
		return actNone
	}
	if ups.minutesRemaining >= shutdownMinMinutes {
		return actWaitOnBattery
	}
	return actShutdown
}

// decideWhenOff is the UPS-safe-gated power-on algorithm (server power state ==
// Off). Power-on requires BOTH a recharged battery (>= minChargePct) AND stable
// mains for a dwell period — the two gates that prevent a power-cycle loop
// across repeated short outages that never let the UPS recharge.
func decideWhenOff(ups UPSPowerState, onMains bool, mainsStableSecs int64, minChargePct int, dwellSecs int64) powerAction {
	if !onMains {
		return actHoldOnBattery
	}
	if ups.chargePercent < minChargePct {
		return actHoldLowCharge
	}
	if mainsStableSecs < dwellSecs {
		return actHoldMainsUnstable
	}
	return actPowerOn
}

// handleWhenServerOn returns true when it sent an iDRAC reset.
func handleWhenServerOn(cfg config, ups UPSPowerState, onMains, dryRun bool, st *watchdogState) bool {
	switch decideWhenOn(ups, onMains, cfg.shutdownMinMinutes) {
	case actNone:
		glog.Infof("Server On, UPS on mains (input %dV, charge %d%%). Nothing to do.", ups.inputVoltage, ups.chargePercent)
	case actWaitOnBattery:
		glog.Warningf("Server On, UPS on BATTERY (%ds, charge %d%%, ~%d min remaining) — %d min >= threshold %d, not shutting down yet.",
			ups.secondsOnBattery, ups.chargePercent, ups.minutesRemaining, ups.minutesRemaining, cfg.shutdownMinMinutes)
	case actShutdown:
		if dryRun {
			glog.Warningf("[DRY-RUN] Server On, on BATTERY, minutes %d < %d — WOULD issue GracefulShutdown.", ups.minutesRemaining, cfg.shutdownMinMinutes)
			return false
		}
		glog.Warningf("Server On, on BATTERY, minutes %d < threshold %d. Issuing iDRAC GracefulShutdown.", ups.minutesRemaining, cfg.shutdownMinMinutes)
		st.LastShutdownAttempt = time.Now().Unix()
		if err := performGracefulShutdown(cfg.idrac); err != nil {
			st.LastShutdownError = true
			glog.Errorf("GRACEFUL SHUTDOWN FAILED: %v", err)
			return true
		}
		st.LastShutdownError = false
		glog.Warning("Graceful shutdown request accepted by iDRAC.")
		return true
	}
	return false
}

// handleWhenServerOff returns true when it sent an iDRAC reset.
func handleWhenServerOff(cfg config, ups UPSPowerState, onMains bool, mainsStableSecs int64, dryRun bool, st *watchdogState) bool {
	// UPS-safe power-on gate: power on ONLY when the battery has recharged AND
	// mains has been stable for a dwell — else we risk a power-cycle loop that
	// drains a UPS which never recharges (Viktor 2026-07-19).
	switch decideWhenOff(ups, onMains, mainsStableSecs, cfg.powerOnMinChargePct, cfg.mainsStableDwellSecs) {
	case actHoldOnBattery:
		glog.Warningf("Server Off, UPS still on BATTERY (%ds, charge %d%%). Not powering on.", ups.secondsOnBattery, ups.chargePercent)
	case actHoldLowCharge:
		glog.Infof("Server Off, on mains but charge %d%% < %d%% threshold. Holding power-on until the battery recovers.",
			ups.chargePercent, cfg.powerOnMinChargePct)
	case actHoldMainsUnstable:
		glog.Infof("Server Off, on mains and charge %d%% OK, but mains only stable for %ds < %ds dwell. Waiting (anti power-cycle-loop).",
			ups.chargePercent, mainsStableSecs, cfg.mainsStableDwellSecs)
	case actPowerOn:
		if dryRun {
			glog.Warningf("[DRY-RUN] Server Off, mains stable %ds, charge %d%% >= %d%% — WOULD issue power ON.",
				mainsStableSecs, ups.chargePercent, cfg.powerOnMinChargePct)
			return false
		}
		glog.Warningf("Server Off, mains stable for %ds and charge %d%% >= %d%%. Issuing iDRAC power ON.",
			mainsStableSecs, ups.chargePercent, cfg.powerOnMinChargePct)
		st.LastPowerOnAttempt = time.Now().Unix()
		if err := performPowerOn(cfg.idrac); err != nil {
			st.LastPowerOnError = true
			glog.Errorf("POWER-ON FAILED: %v", err)
			return true
		}
		st.LastPowerOnError = false
		glog.Warning("Power-on request accepted by iDRAC.")
		return true
	}
	return false
}

// ---- state ----

func (c config) state() quietStore { return newQuietStore(c.stateFile, c.cacheDir) }

func loadState(store quietStore) watchdogState {
	var s watchdogState
	b, err := store.load()
	if err != nil {
		if !os.IsNotExist(err) {
			glog.Warningf("state read %s: %v (using empty state)", store.disk, err)
		}
		return s
	}
	if err := json.Unmarshal(b, &s); err != nil {
		glog.Warningf("state parse %s: %v (using empty state)", store.disk, err)
		return watchdogState{}
	}
	return s
}

// saveState writes the state to RAM every run, and to the NAS disk only when
// it changed beyond the lifecycle log mark's refresh. A healthy run moves the
// mark every 30 min (lcMarkEvery), which would keep the disks awake. After a
// NAS reboot the disk copy holds the mark from this host boot or an older one;
// the boot ID in it (LCMarkBootID) is durable, so a new boot always reaches
// disk, and an older mark within the same boot reads no reset that is not there.
func saveState(store quietStore, s watchdogState) error {
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		glog.Errorf("state marshal: %v", err)
		return err
	}
	k := s
	k.Boot.LCMark, k.Boot.LCMarkAt, k.Boot.LCChecked = 0, 0, 0
	key, err := json.Marshal(k)
	if err != nil {
		glog.Errorf("state marshal: %v", err)
		return err
	}
	if err := store.save(b, key); err != nil {
		glog.Errorf("state write %s: %v", store.disk, err)
		return err
	}
	return nil
}

func syncMetricsFromState(m *metrics, st watchdogState) {
	m.lastShutdownAttempt = st.LastShutdownAttempt
	m.lastShutdownError = b2i(st.LastShutdownError)
	m.lastPowerOnAttempt = st.LastPowerOnAttempt
	m.lastPowerOnError = b2i(st.LastPowerOnError)
}

// ---- metrics push (best-effort) ----

// writeDiskSpinDown samples whether each NAS disk is spun down, from DSM's
// sysfs flag, which reads no disk. One sample per run gives the hours a day
// the disks spin (NASDisksRarelySleep in alert_rules/nas-disks.yaml).
func writeDiskSpinDown(b *strings.Builder, sysBlock string) {
	paths, _ := filepath.Glob(filepath.Join(sysBlock, "sd*", "device", "syno_spindown"))
	if len(paths) == 0 {
		return
	}
	fmt.Fprintf(b, "# HELP nas_disk_spun_down 1 while DSM has the disk spun down (hibernation), 0 while it spins.\n# TYPE nas_disk_spun_down gauge\n")
	for _, p := range paths {
		v, err := os.ReadFile(p)
		if err != nil || !(strings.TrimSpace(string(v)) == "0" || strings.TrimSpace(string(v)) == "1") {
			continue
		}
		disk := filepath.Base(filepath.Dir(filepath.Dir(p)))
		fmt.Fprintf(b, "nas_disk_spun_down{disk=%q} %s\n", disk, strings.TrimSpace(string(v)))
	}
}

func pushMetrics(cfg config, m *metrics) {
	if cfg.pushgatewayURL == "" {
		return
	}
	var b strings.Builder
	writeGauge(&b, "powercheck_last_run_timestamp_seconds", "Unix time of the last watchdog run that reached the push step.", time.Now().Unix())
	writeGauge(&b, "powercheck_up", "1 iff this run read iDRAC power-state AND UPS SNMP successfully.", int64(m.up))
	writeGauge(&b, "powercheck_actuation_disabled", "1 if the disable-file was present and actuation was skipped (dry-run).", int64(m.actuationDisabled))
	if m.haveServer {
		writeGauge(&b, "powercheck_server_power_on", "1 if iDRAC reports PowerState=On, 0 if Off.", int64(m.serverOn))
	}
	if m.haveUPS {
		writeGauge(&b, "powercheck_ups_on_mains", "1 if UPS is on utility/mains power, 0 on battery.", int64(m.onMains))
		writeGauge(&b, "powercheck_ups_charge_percent", "UPS estimated battery charge remaining (percent).", m.chargePct)
		writeGauge(&b, "powercheck_ups_minutes_remaining", "UPS estimated runtime remaining (minutes).", m.minutesRemaining)
		writeGauge(&b, "powercheck_ups_seconds_on_battery", "Elapsed seconds on battery (0 on mains).", m.secondsOnBattery)
		writeGauge(&b, "powercheck_ups_battery_status", "UPS battery status (2=normal, 3=low, 0=unknown).", m.batteryStatus)
		writeGauge(&b, "powercheck_mains_stable_seconds", "Seconds mains has been continuously on-line (0 on battery).", m.mainsStableSecs)
	}
	if m.haveBoot {
		writeGauge(&b, "powercheck_boot_wrapper_up", "1 if the boot watchdog read the host's boot ID through its ssh wrapper this run.", int64(m.bootWrapperUp))
		writeGauge(&b, "powercheck_boot_window_open", "1 while a boot window is open.", int64(m.bootWindowOpen))
		writeGauge(&b, "powercheck_boot_lc_mark_age_seconds", "Seconds since the boot watchdog last marked the iDRAC lifecycle log while the host answered.", m.bootLCMarkAge)
		writeGauge(&b, "powercheck_boot_pending_posts", "Boot report milestones waiting for Slack.", m.bootPendingPosts)
		writeGauge(&b, "powercheck_boot_pending_issues", "Boot watchdog issues waiting for Forgejo.", m.bootPendingIssues)
	}
	writeDiskSpinDown(&b, cfg.sysBlock)
	writeGauge(&b, "powercheck_last_shutdown_attempt_timestamp_seconds", "Unix time of the last GracefulShutdown POST attempt (0=never).", m.lastShutdownAttempt)
	writeGauge(&b, "powercheck_last_shutdown_error", "1 if the last shutdown POST failed, 0 if it succeeded.", int64(m.lastShutdownError))
	writeGauge(&b, "powercheck_last_poweron_attempt_timestamp_seconds", "Unix time of the last power-On POST attempt (0=never).", m.lastPowerOnAttempt)
	writeGauge(&b, "powercheck_last_poweron_error", "1 if the last power-on POST failed, 0 if it succeeded.", int64(m.lastPowerOnError))

	url := strings.TrimRight(cfg.pushgatewayURL, "/") + "/metrics/job/powercheck"
	req, err := http.NewRequest(http.MethodPut, url, strings.NewReader(b.String()))
	if err != nil {
		glog.Warningf("pushgateway build request: %v", err)
		return
	}
	req.Header.Set("Content-Type", "text/plain")
	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		glog.Warningf("pushgateway push failed (best-effort): %v", err)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		body, _ := io.ReadAll(resp.Body)
		glog.Warningf("pushgateway push HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
		return
	}
	glog.Infof("Pushed watchdog metrics to %s", url)
}

func writeGauge(b *strings.Builder, name, help string, value int64) {
	fmt.Fprintf(b, "# HELP %s %s\n# TYPE %s gauge\n%s %d\n", name, help, name, name, value)
}

// ---- small helpers ----

func envStr(key, def string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return def
}

func envInt(key string, def int64) int64 {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		if n, err := strconv.ParseInt(v, 10, 64); err == nil {
			return n
		}
		glog.Warningf("env %s=%q is not an integer; using default %d", key, v, def)
	}
	return def
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

// tryGetLock is the single-flight guard main takes before a run.
func tryGetLock() (*lockfile.Lockfile, error) {
	lock, err := lockfile.New("/tmp/server_safe_poweroff.pid")
	if err != nil {
		log.Fatalf("Failed to create lock file: %v", err)
	}
	if err := lock.TryLock(); err != nil {
		return nil, err
	}
	return &lock, nil
}
