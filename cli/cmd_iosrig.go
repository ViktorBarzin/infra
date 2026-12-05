package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// ios verbs drive the iPhone test rig: sideload a build with a free Apple ID,
// tap it, screenshot it. See docs/runbooks/ios-test-rig.md.
//
// NOT named cmd_ios.go: Go reads a trailing _<GOOS> in a file name as an
// implicit build constraint, and `ios` is a real GOOS, so that name excluded
// this file from every build here while compiling cleanly on its own. The
// symptom is `undefined: iosCommands` with no error in the file itself.
//
// This is the only iOS instrument here. The Android emulator cannot stand in
// for it, and Playwright WebKit on Linux is not Safari.

func iosCommands() []Command {
	return []Command{
		{Path: []string{"ios"}, Tier: TierRead,
			Summary: "drive the iPhone test rig (run `ios --help`)", Run: iosTopHelp},
		{Path: []string{"ios", "doctor"}, Tier: TierRead,
			Summary: "check every link: Wi-Fi path, charger, WebDriverAgent, then the Mac side", Run: iosDoctor},
		{Path: []string{"ios", "shot"}, Tier: TierWrite,
			Summary: "screenshot the phone, optionally driving it first: ios shot <out.png> [--url U] [--tap X,Y] [--app BUNDLE]", Run: iosShot},
		{Path: []string{"ios", "install"}, Tier: TierWrite,
			Summary: "install a signed .ipa over Wi-Fi, or build an Xcode project on the Mac and install it: ios install <app.ipa | dir> [--scheme S] [--bundle-id B] [--no-launch]", Run: iosInstall},
		{Path: []string{"ios", "safari"}, Tier: TierWrite,
			Summary: "open a URL in real Safari over Wi-Fi and report title, URL and an optional JS result: ios safari <url> [--js SCRIPT] [--settle S]", Run: iosSafari},
		{Path: []string{"ios", "launch"}, Tier: TierWrite,
			Summary: "launch an installed app over Wi-Fi: ios launch <bundle-id> [args...]", Run: iosLaunch},
		{Path: []string{"ios", "location"}, Tier: TierWrite,
			Summary: "simulate the phone's GPS position over Wi-Fi: ios location <LAT,LON | clear>", Run: iosLocation},
		{Path: []string{"ios", "apps"}, Tier: TierRead,
			Summary: "list sideloaded apps (the free tier allows 3, WebDriverAgent holds one)", Run: iosApps},
		{Path: []string{"ios", "wda-url"}, Tier: TierRead,
			Summary: "print where WebDriverAgent is listening right now", Run: iosWdaURL},
		{Path: []string{"ios", "bootstrap"}, Tier: TierWrite,
			Summary: "provision the Mac agents and the devvm units; idempotent, safe to re-run", Run: iosBootstrap},
		{Path: []string{"ios", "tunnel-fg"}, Tier: TierRead,
			Summary: "hold the Appium SSH forward to the Mac in the foreground until interrupted (ios shot opens its own when it needs the Mac)", Run: iosTunnelFg},
		{Path: []string{"ios", "wifi-fg"}, Tier: TierRead,
			Summary: "run the Wi-Fi service in the foreground (ios-rig-wifi.service runs this; verbs start it on demand)", Run: iosWifiFg},
	}
}

func iosTopHelp(args []string) error { fmt.Print(iosHelp()); return nil }

func iosHelp() string {
	return `homelab ios — drive the iPhone test rig

The phone sits on a charger in London and is driven over Wi-Fi from this box
(ios-rig-wifi.service). Nothing runs until a verb needs the phone: the verb
starts the service (the first call takes about 20s to open the tunnel) and
the service stops after 10 minutes without a request. The Mac is only needed
to build Xcode projects; the service re-signs WebDriverAgent (7-day free-team
signature) on this box.

  ios doctor                       check every link in the chain
  ios shot <out.png> [flags]       screenshot, optionally driving the phone first
        --url <url>                open it in real Safari first
        --tap <X,Y>                tap at those screen coordinates (needs WDA)
        --app <bundle-id>          launch that app first
  ios safari <url> [flags]         open a URL in Safari and print title and URL
                                   (pauses WDA for ~30s; shot --url does not)
        --js <script>              also run this JavaScript and print its result
        --settle <seconds>         wait after load before reading (default 2)
  ios launch <bundle-id> [args]    launch an installed app
  ios location <LAT,LON | clear>   simulate the GPS position
  ios install <app.ipa>            install a signed .ipa over Wi-Fi
  ios install <dir> [flags]        build an Xcode project on the Mac and install it
        --scheme <name>            xcodebuild scheme (default: directory name)
        --bundle-id <id>           sign as this (default: me.viktorbarzin.<dir>)
        --no-launch                install without launching
  ios apps                         what is installed, against the 3-app cap
  ios wda-url                      where WebDriverAgent is listening
  ios bootstrap [--dry-run]        provision the Mac and this box
        --units-only               rewrite this box's systemd units only,
                                   which needs no Mac and repairs the services

What the rig cannot do for itself:
  - the phone must stay UNLOCKED. Set Auto-Lock to Never. A locked phone can be
    screenshotted and nothing else, and WebDriverAgent cannot unlock it.
  - Safari driving needs Settings > Apps > Safari > Advanced > Web Inspector
    and Remote Automation switched on, once.
  - a Mac reboot needs a human, because FileVault holds the disk until someone
    types the password. Only building and re-signing wait on that.

Free Apple ID limits: certificates last 7 days, 3 apps installed at once
(WebDriverAgent permanently holds one), 10 new App IDs per week. Reusing a
bundle id costs nothing.
`
}

func iosHelpWanted(args []string) bool {
	for _, a := range args {
		if a == "-h" || a == "--help" {
			return true
		}
	}
	return false
}

// --- doctor -----------------------------------------------------------------

type iosCheck struct {
	name   string
	detail string
	level  int // 0 ok, 1 warn, 2 fail
}

func iosDoctor(args []string) error {
	if iosHelpWanted(args) {
		fmt.Print(iosHelp())
		return nil
	}
	c := iosDefaults()
	var checks []iosCheck
	add := func(level int, name, detail string) {
		checks = append(checks, iosCheck{name: name, detail: detail, level: level})
	}

	// The configured name is a Technitium record pinned to a Flint
	// reservation, and macOS rotates the private Wi-Fi address both key on.
	// Resolving first means a rotated address reads as "found it elsewhere"
	// rather than as the laptop being away.
	configured := c.MacHost
	if host, err := c.resolveMacHost(c.iosDiscoverMac); err == nil {
		c.MacHost = host
	}

	fmt.Printf("iOS rig, %s\n\n", time.Now().UTC().Format(time.RFC3339))

	wifiOK := iosWifiChecks(add)

	// With the Wi-Fi path up, the Mac is only needed for building apps and
	// re-signing WebDriverAgent, so its failures are warnings, not outages.
	base := add
	add = func(level int, name, detail string) {
		if wifiOK && level == 2 {
			level = 1
			detail += " (Mac path only)"
		}
		base(level, name, detail)
	}

	if _, err := c.onMac("true"); err != nil {
		if wifiOK {
			add(1, "mac", fmt.Sprintf("%s is away (%v). Building Xcode projects waits for it; "+
				"everything else works over Wi-Fi", c.target(), err))
		} else {
			add(2, "ssh", fmt.Sprintf("cannot reach %s: %v", c.target(), err))
		}
		return iosReport(checks)
	}
	add(0, "ssh", c.target())

	if c.MacHost != configured {
		add(1, "mac-address", fmt.Sprintf("%s does not answer; found the Mac at %s by hardware address %s. "+
			"The Wi-Fi private address rotated again: set Private Wi-Fi Address to Off for this SSID, "+
			"or move the reservation", configured, c.MacHost, c.MacHWAddr))
	}

	if out, _ := c.onMac(c.DeveloperDir + "/usr/bin/xcodebuild -showsdks 2>&1 | head -3"); iosXcodeLicensePending(out) {
		dir, _ := c.resolvedDeveloperDir()
		add(2, "xcode", "the license of the newest Xcode is not accepted, so building and re-signing fail "+
			"and devicectl lists no apps. On the Mac: sudo "+dir+"/usr/bin/xcodebuild -license accept")
	} else {
		dir, _ := c.resolvedDeveloperDir()
		add(0, "xcode", dir)
	}

	details, err := c.deviceDetails()
	if err != nil && !strings.Contains(details, "bootState") {
		add(2, "device", "devicectl could not read the device: "+firstLine(details))
		return iosReport(checks)
	}
	has := func(s string) bool { return strings.Contains(details, s) }

	if has("bootState: booted") {
		add(0, "device", c.UDID+" booted")
	} else {
		add(2, "device", "not connected or not booted; check the cable")
	}
	if has("pairingState: paired") {
		add(0, "pairing-coredevice", "paired")
	} else {
		add(2, "pairing-coredevice", "unpaired; run `devicectl manage pair` on the Mac and tap Trust")
	}
	if has("developerModeStatus: enabled") {
		add(0, "developer-mode", "enabled")
	} else {
		add(2, "developer-mode", "off; Settings, Privacy and Security, Developer Mode")
	}
	if has("ddiServicesAvailable: true") {
		add(0, "ddi-services", "available")
	} else {
		add(2, "ddi-services", "developer disk image services unavailable")
	}
	if v := afterKey(details, "osVersionNumber: "); v != "" {
		// The phone tracks iOS updates by choice, so a bump is expected and is
		// the likeliest cause of a sudden break.
		add(1, "ios-version", v)
	}

	// The lockdown pairing is blocked by Stolen Device Protection and stays
	// that way. It costs device logs and ideviceinstaller, not device control,
	// so it is a standing warning rather than a failure.
	if out, _ := c.onMac("idevicepair -u " + c.UDID + " validate"); strings.Contains(strings.ToUpper(out), "SUCCESS") {
		add(0, "pairing-lockdown", "trusted")
	} else {
		add(1, "pairing-lockdown", "unavailable (Stolen Device Protection); costs device logs, not control")
	}

	if c.phoneLocked() {
		add(2, "phone-unlocked", "LOCKED; WebDriverAgent cannot drive or unlock it. Set Auto-Lock to Never")
	} else {
		add(0, "phone-unlocked", "unlocked")
	}

	if out, _ := c.onMac("pmset -g assertions"); strings.Contains(out, "caffeinate") {
		add(0, "mac-awake", "caffeinate holding sleep off")
	} else {
		add(1, "mac-awake", "nothing holding sleep off; the rig stops ~11min after the laptop idles")
	}

	if out, _ := c.onMac("curl -s -m 8 http://127.0.0.1:" + c.AppiumPort + "/status"); strings.Contains(out, `"ready":true`) {
		add(0, "appium", "ready on the Mac's 127.0.0.1:"+c.AppiumPort)
	} else {
		add(2, "appium", "not answering; launchctl kickstart gui/$(id -u)/me.viktorbarzin.appium")
	}

	// Appium binds the Mac's loopback, so the check above says nothing about
	// whether THIS box can reach it. `ios shot` opens an SSH forward to our own
	// 127.0.0.1 for the length of the verb; this opens one the same way. The
	// two are worth testing apart: between 2026-09-12 and 2026-09-19 the
	// forward failed while doctor reported every check green.
	if stop, err := iosAppiumForward(c); err == nil {
		add(0, "appium-forward", "reachable from this box through an SSH forward on 127.0.0.1:"+c.AppiumPort)
		stop()
	} else {
		add(2, "appium-forward", err.Error())
	}

	if out, _ := c.onMac(fmt.Sprintf("%s/usr/bin/devicectl device info apps --device %s 2>/dev/null", c.DeveloperDir, c.UDID)); strings.Contains(out, c.WDABundleID) {
		add(0, "wda-installed", c.WDABundleID)
	} else {
		add(2, "wda-installed", "not installed; launchctl kickstart gui/$(id -u)/me.viktorbarzin.wda-resign")
	}

	// wdaURL restarts the Mac's WDA runner and waits up to 3 minutes. With the
	// Wi-Fi path up, wda-wifi above already answers whether WDA is usable.
	if !wifiOK {
		if u, err := c.wdaURL(); err == nil {
			add(0, "wda-reachable", u)
		} else {
			add(2, "wda-reachable", err.Error())
		}
	}

	if st, _ := c.onMac("cat ~/.ios-rig-status.json 2>/dev/null"); st != "" {
		if strings.Contains(st, `"ok":true`) {
			add(0, "last-resign", st)
		} else {
			add(2, "last-resign", st)
		}
	} else {
		add(1, "last-resign", "never run")
	}

	return iosReport(checks)
}

func iosReport(checks []iosCheck) error {
	okCount, failCount := 0, 0
	for _, c := range checks {
		switch c.level {
		case 0:
			fmt.Printf("  \033[32mok\033[0m    %-20s %s\n", c.name, c.detail)
			okCount++
		case 1:
			fmt.Printf("  \033[33mwarn\033[0m  %-20s %s\n", c.name, c.detail)
		default:
			fmt.Printf("  \033[31mFAIL\033[0m  %-20s %s\n", c.name, c.detail)
			failCount++
		}
	}
	fmt.Printf("\n%d ok, %d failing\n", okCount, failCount)
	if failCount > 0 {
		return fmt.Errorf("%d checks failing", failCount)
	}
	return nil
}

// iosXcodeLicensePending spots xcodebuild refusing to run until someone
// accepts a new Xcode's license with sudo.
func iosXcodeLicensePending(out string) bool {
	return strings.Contains(out, "not agreed to the Xcode license")
}

func afterKey(s, key string) string {
	i := strings.Index(s, key)
	if i < 0 {
		return ""
	}
	return firstLine(strings.TrimSpace(s[i+len(key):]))
}

// --- shot -------------------------------------------------------------------

func iosShot(args []string) error {
	if iosHelpWanted(args) || len(args) == 0 {
		fmt.Print(iosHelp())
		if len(args) == 0 {
			return fmt.Errorf("ios shot needs an output path")
		}
		return nil
	}
	out := args[0]
	var url, tap, bundle string
	rest := args[1:]
	for i := 0; i < len(rest); i++ {
		switch rest[i] {
		case "--url":
			if i+1 < len(rest) {
				url = rest[i+1]
				i++
			}
		case "--tap":
			if i+1 < len(rest) {
				tap = rest[i+1]
				i++
			}
		case "--app":
			if i+1 < len(rest) {
				bundle = rest[i+1]
				i++
			}
		default:
			return fmt.Errorf("unknown flag %q", rest[i])
		}
	}

	st := iosWifiStatusOrNil()
	if tap != "" && st != nil && st.Connected {
		st = iosWaitForWDA(st, func() (*iosWifiStatus, error) { return iosWifiGetStatus(iosWifiURL()) },
			90*time.Second, 3*time.Second)
	}
	if iosShotTransport(st, tap) == "wifi" {
		return iosWifiShot(st, out, url, tap, bundle)
	}
	c, err := iosResolved()
	if err != nil {
		return err
	}
	wda, err := c.wdaURL()
	if err != nil {
		return err
	}
	stopForward, err := iosAppiumForward(c)
	if err != nil {
		return err
	}
	defer stopForward()
	base := "http://127.0.0.1:" + c.AppiumPort

	// webDriverAgentUrl is what makes this work at all: it tells the driver to
	// proxy to a WebDriverAgent already running on the device rather than
	// attaching over usbmux, which Stolen Device Protection blocks here.
	caps := map[string]interface{}{"capabilities": map[string]interface{}{
		"alwaysMatch": map[string]interface{}{
			"platformName":             "iOS",
			"appium:automationName":    "XCUITest",
			"appium:udid":              c.UDID,
			"appium:webDriverAgentUrl": wda,
			"appium:newCommandTimeout": 120,
		},
		"firstMatch": []interface{}{map[string]interface{}{}},
	}}
	if bundle != "" {
		caps["capabilities"].(map[string]interface{})["alwaysMatch"].(map[string]interface{})["appium:bundleId"] = bundle
	}

	resp, err := postJSON(base+"/session", caps, 5*time.Minute)
	if err != nil {
		return err
	}
	sid, _ := resp["value"].(map[string]interface{})["sessionId"].(string)
	if sid == "" {
		return fmt.Errorf("appium returned no session id")
	}
	defer doJSON("DELETE", base+"/session/"+sid, nil, time.Minute)
	fmt.Fprintf(os.Stderr, "session %s\n", sid)

	if url != "" {
		if _, err := postJSON(base+"/session/"+sid+"/execute/sync", map[string]interface{}{
			"script": "mobile: deepLink",
			// Naming Safari explicitly matters: the phone's default browser is
			// Chrome, so an unqualified deepLink opens the wrong app.
			"args": []interface{}{map[string]interface{}{"url": url, "bundleId": "com.apple.mobilesafari"}},
		}, 2*time.Minute); err != nil {
			return err
		}
		waitForFront(base, sid, "com.apple.mobilesafari")
	}
	if tap != "" {
		x, y, err := parseXY(tap)
		if err != nil {
			return err
		}
		if _, err := postJSON(base+"/session/"+sid+"/actions", map[string]interface{}{
			"actions": []interface{}{map[string]interface{}{
				"type": "pointer", "id": "finger1",
				"parameters": map[string]interface{}{"pointerType": "touch"},
				"actions": []interface{}{
					map[string]interface{}{"type": "pointerMove", "duration": 0, "x": x, "y": y},
					map[string]interface{}{"type": "pointerDown", "button": 0},
					map[string]interface{}{"type": "pause", "duration": 120},
					map[string]interface{}{"type": "pointerUp", "button": 0},
				},
			}},
		}, time.Minute); err != nil {
			return err
		}
		fmt.Fprintf(os.Stderr, "tapped %d,%d\n", x, y)
	}

	shot, err := getJSON(base+"/session/"+sid+"/screenshot", 2*time.Minute)
	if err != nil {
		return err
	}
	b64, _ := shot["value"].(string)
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return fmt.Errorf("screenshot was not valid base64: %w", err)
	}
	if err := os.WriteFile(out, raw, 0o644); err != nil {
		return err
	}
	fmt.Printf("%s (%d bytes)\n", out, len(raw))
	return nil
}

// waitForFront polls until the target app is frontmost. A screenshot taken
// straight after a deepLink otherwise catches the iOS app-switch animation and
// comes back as a blurred frosted pane.
func waitForFront(base, sid, bundle string) {
	deadline := time.Now().Add(30 * time.Second)
	var last string
	for time.Now().Before(deadline) {
		r, err := postJSON(base+"/session/"+sid+"/execute/sync",
			map[string]interface{}{"script": "mobile: activeAppInfo", "args": []interface{}{}}, 30*time.Second)
		if err == nil {
			if v, ok := r["value"].(map[string]interface{}); ok {
				last, _ = v["bundleId"].(string)
			}
		}
		if last == bundle {
			time.Sleep(1500 * time.Millisecond) // frontmost is not finished animating
			fmt.Fprintf(os.Stderr, "%s frontmost\n", bundle)
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	fmt.Fprintf(os.Stderr, "warning: %s never came to the front (saw %q)\n", bundle, last)
}

func parseXY(s string) (int, int, error) {
	parts := strings.SplitN(s, ",", 2)
	if len(parts) != 2 {
		return 0, 0, fmt.Errorf("--tap wants X,Y, got %q", s)
	}
	x, err1 := strconv.Atoi(strings.TrimSpace(parts[0]))
	y, err2 := strconv.Atoi(strings.TrimSpace(parts[1]))
	if err1 != nil || err2 != nil {
		return 0, 0, fmt.Errorf("--tap wants two integers, got %q", s)
	}
	return x, y, nil
}

// --- install ----------------------------------------------------------------

func iosInstall(args []string) error {
	if iosHelpWanted(args) || len(args) == 0 {
		fmt.Print(iosHelp())
		if len(args) == 0 {
			return fmt.Errorf("ios install needs a project directory")
		}
		return nil
	}
	src := args[0]
	if strings.HasSuffix(strings.ToLower(src), ".ipa") {
		return iosWifiInstall(src)
	}
	c, err := iosResolved()
	if err != nil {
		return err
	}
	scheme, bundle := "", ""
	launch := "1"
	for i := 1; i < len(args); i++ {
		switch args[i] {
		case "--scheme":
			if i+1 < len(args) {
				scheme = args[i+1]
				i++
			}
		case "--bundle-id":
			if i+1 < len(args) {
				bundle = args[i+1]
				i++
			}
		case "--no-launch":
			launch = "0"
		default:
			return fmt.Errorf("unknown flag %q", args[i])
		}
	}
	abs, err := filepath.Abs(src)
	if err != nil {
		return err
	}
	if fi, err := os.Stat(abs); err != nil || !fi.IsDir() {
		return fmt.Errorf("%s is not a directory", src)
	}
	name := filepath.Base(abs)
	if scheme == "" {
		scheme = name
	}
	if bundle == "" {
		bundle = "me.viktorbarzin." + strings.ToLower(name)
	}
	remote := "ios-rig-builds/" + name

	fmt.Printf("copying %s to %s:%s\n", src, c.target(), remote)
	c.onMac("mkdir -p $HOME/" + remote)
	// --delete so a source file removed locally does not linger and get built.
	rsyncArgs := []string{"-az", "--delete", "-e", "ssh " + strings.Join(iosSSHOpts, " "),
		abs + "/", c.target() + ":" + remote + "/"}
	if err := runStreaming("rsync", rsyncArgs...); err != nil {
		return fmt.Errorf("rsync to the Mac failed: %w", err)
	}

	env := fmt.Sprintf("RIG_BUILD_DIR=$HOME/%s\nRIG_BUILD_SCHEME=%s\nRIG_BUILD_BUNDLE=%s\nRIG_BUILD_LAUNCH=%s\n",
		remote, scheme, bundle, launch)
	if _, err := c.onMac("cat > $HOME/.ios-rig-build.env <<'RIGEOF'\n" + env + "RIGEOF"); err != nil {
		return err
	}
	c.onMac("rm -f ~/.ios-rig-build-status.json")

	// The build runs in the Aqua session because codesign cannot reach the
	// login keychain over SSH; it fails with errSecInternalComponent there.
	fmt.Printf("building %s as %s\n", scheme, bundle)
	if _, err := c.onMac("launchctl kickstart gui/$(id -u)/me.viktorbarzin.ios-rig-build"); err != nil {
		return fmt.Errorf("could not start the build agent: %w", err)
	}

	deadline := time.Now().Add(15 * time.Minute)
	for time.Now().Before(deadline) {
		st, _ := c.onMac("cat ~/.ios-rig-build-status.json 2>/dev/null")
		if st != "" {
			fmt.Println(st)
			if strings.Contains(st, `"ok":true`) {
				return nil
			}
			log, _ := c.onMac("tail -25 /tmp/ios-rig-build.log")
			fmt.Fprintln(os.Stderr, log)
			return fmt.Errorf("build failed")
		}
		time.Sleep(5 * time.Second)
	}
	log, _ := c.onMac("tail -20 /tmp/ios-rig-build.log")
	fmt.Fprintln(os.Stderr, log)
	return fmt.Errorf("build did not finish within 15 minutes")
}

func iosApps(args []string) error {
	if iosHelpWanted(args) {
		fmt.Print(iosHelp())
		return nil
	}
	if st := iosWifiStatusOrNil(); st != nil && st.Connected {
		return iosWifiApps(st)
	}
	c, err := iosResolved()
	if err != nil {
		return err
	}
	out, err := c.onMac(fmt.Sprintf("%s/usr/bin/devicectl device info apps --device %s 2>/dev/null", c.DeveloperDir, c.UDID))
	if err != nil {
		return err
	}
	for _, line := range strings.Split(out, "\n") {
		// devicectl prefixes progress lines with a wall-clock timestamp.
		if len(line) > 8 && line[2] == ':' && line[5] == ':' {
			continue
		}
		fmt.Println(line)
	}
	return nil
}

func iosWdaURL(args []string) error {
	if iosHelpWanted(args) {
		fmt.Print(iosHelp())
		return nil
	}
	c, err := iosResolved()
	if err != nil {
		return err
	}
	u, err := c.wdaURL()
	if err != nil {
		return err
	}
	fmt.Println(u)
	return nil
}

// --- bootstrap --------------------------------------------------------------

func iosBootstrap(args []string) error {
	if iosHelpWanted(args) {
		fmt.Print(iosHelp())
		return nil
	}
	dry, unitsOnly := false, false
	for _, a := range args {
		switch a {
		case "--dry-run":
			dry = true
		case "--units-only":
			unitsOnly = true
		default:
			return fmt.Errorf("unknown flag %q", a)
		}
	}
	c := iosDefaults()

	// The devvm units are ours alone and the Mac has no part in writing them.
	// Tying them to the ssh precheck below meant that when the units broke
	// while the laptop was away, the one side that could be repaired was the
	// one side bootstrap refused to touch.
	if unitsOnly {
		fmt.Println("==> devvm units")
		if err := iosInstallUnits(dry); err != nil {
			return err
		}
		fmt.Println("\nDone. Next: homelab ios doctor")
		return nil
	}

	if host, rerr := c.resolveMacHost(c.iosDiscoverMac); rerr == nil {
		c.MacHost = host
	}
	if _, err := c.onMac("true"); err != nil {
		return fmt.Errorf("cannot ssh to %s. Your key needs to be in its authorized_keys; "+
			"that is the one step this cannot do for you. To repair just this box: "+
			"homelab ios bootstrap --units-only: %w", c.target(), err)
	}
	fmt.Printf("==> %s reachable\n", c.target())

	step := func(label, script string) error {
		fmt.Printf("==> %s\n", label)
		if dry {
			fmt.Printf("    would run: %s\n", firstLine(script))
			return nil
		}
		out, err := c.onMac(script)
		if out != "" {
			fmt.Println("   ", strings.ReplaceAll(out, "\n", "\n    "))
		}
		return err
	}

	if err := step("Homebrew formulae", `export PATH=/opt/homebrew/bin:$PATH HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1
for f in libimobiledevice ideviceinstaller socat xcodegen; do
  brew list --formula "$f" >/dev/null 2>&1 || brew install "$f"
done
brew list --versions libimobiledevice ideviceinstaller socat xcodegen`); err != nil {
		return err
	}

	if err := step("Node and Appium", `export PATH="$HOME/.npm-global/bin:/opt/homebrew/bin:$PATH"
command -v node >/dev/null || brew install node
command -v appium >/dev/null || npm install -g appium
appium driver list --installed 2>&1 | grep -q xcuitest || appium driver install xcuitest
echo "appium $(appium --version)"`); err != nil {
		return err
	}

	for _, s := range []struct{ asset, dest string }{
		{"ios_assets/resign-wda.sh", "bin/ios-rig-resign-wda.sh"},
		{"ios_assets/run-wda.sh", "bin/ios-rig-run-wda.sh"},
		{"ios_assets/build-install.sh", "bin/ios-rig-build-install.sh"},
	} {
		if err := c.putAsset(s.asset, s.dest, "0755", dry); err != nil {
			return err
		}
	}

	agents := []string{
		"me.viktorbarzin.appium",
		"me.viktorbarzin.ios-rig-awake",
		"me.viktorbarzin.wda-run",
		"me.viktorbarzin.wda-resign",
		"me.viktorbarzin.ios-rig-build",
	}
	devDir := c.DeveloperDir
	if !dry {
		var err error
		if devDir, err = c.resolvedDeveloperDir(); err != nil {
			return err
		}
	}
	for _, label := range agents {
		tmpl, err := iosAssets.ReadFile("ios_assets/launchagents/" + label + ".plist.tmpl")
		if err != nil {
			return err
		}
		rendered := strings.NewReplacer(
			"@DEVELOPER_DIR@", devDir,
			"@APPIUM_PORT@", c.AppiumPort,
		).Replace(string(tmpl))
		fmt.Printf("==> %s\n", label)
		if dry {
			continue
		}
		if _, err := c.onMac("mkdir -p $HOME/Library/LaunchAgents && cat > $HOME/Library/LaunchAgents/" +
			label + ".plist <<'PLISTEOF'\n" + rendered + "\nPLISTEOF"); err != nil {
			return err
		}
		if _, err := c.onMac("plutil -lint $HOME/Library/LaunchAgents/" + label + ".plist"); err != nil {
			return fmt.Errorf("%s rendered an invalid plist", label)
		}
		// bootout is asynchronous: bootstrapping before the old job finishes
		// unloading fails with "Input/output error" and leaves NOTHING loaded,
		// which is how a re-run once took Appium down.
		out, err := c.onMac(`L=` + label + `
launchctl bootout gui/$(id -u)/$L 2>/dev/null || true
for _ in $(seq 1 20); do launchctl list | grep -qF $L || break; sleep 0.5; done
for _ in 1 2 3 4 5; do launchctl bootstrap gui/$(id -u) $HOME/Library/LaunchAgents/$L.plist 2>/dev/null && break; sleep 1; done
launchctl list | grep -F $L || { echo "FAILED to load $L"; exit 1; }`)
		fmt.Println("   ", firstLine(out))
		if err != nil {
			return fmt.Errorf("%s did not load", label)
		}
	}

	fmt.Println("==> devvm units")
	if err := iosInstallUnits(dry); err != nil {
		return err
	}

	fmt.Println("\nDone. Next: homelab ios doctor")
	return nil
}

func (c iosConfig) putAsset(asset, dest, mode string, dry bool) error {
	body, err := iosAssets.ReadFile(asset)
	if err != nil {
		return err
	}
	fmt.Printf("==> %s\n", dest)
	if dry {
		return nil
	}
	_, err = c.onMac("mkdir -p $(dirname $HOME/" + dest + ") && cat > $HOME/" + dest +
		" <<'ASSETEOF'\n" + string(body) + "\nASSETEOF\nchmod " + mode + " $HOME/" + dest)
	return err
}

// iosRetiredUnits ran all the time until 2026-12-05: the Appium tunnel
// (Restart=always, sweeping the London LAN for an absent Mac every 5 minutes)
// and the 6-hourly doctor timer. Bootstrap stops and deletes them.
var iosRetiredUnits = []string{"ios-rig-tunnel.service", "ios-rig-doctor.timer", "ios-rig-doctor.service"}

// iosInstallUnits writes the devvm-side systemd user unit. It is a user unit
// rather than a system one because it runs as whoever holds the pairing
// records and the Vault token.
func iosInstallUnits(dry bool) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	dir := filepath.Join(home, ".config", "systemd", "user")
	if dry {
		fmt.Printf("    would write ios-rig-wifi.service into %s and remove %v\n", dir, iosRetiredUnits)
		return nil
	}
	wrote, err := iosRestorePairRecords(filepath.Join(home, ".pymobiledevice3"), iosDefaults().UDID, iosVaultField)
	for _, w := range wrote {
		fmt.Printf("    restored %s from Vault\n", w)
	}
	if err != nil {
		fmt.Printf("    warning: %v; the Wi-Fi path needs the pairing (runbook: re-pair over the cable)\n", err)
	}
	return iosInstallUnitFiles(dir, iosSystemctl)
}

// iosInstallUnitFiles retires the always-on units and writes the on-demand
// Wi-Fi unit into dir. Nothing is enabled: verbs start the service.
func iosInstallUnitFiles(dir string, systemctl func(args ...string) error) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	// Errors are expected here on a box that never had these units.
	_ = systemctl(append([]string{"disable", "--now"}, iosRetiredUnits...)...)
	// Removes the boot-time link the old unit's [Install] section created.
	// Done before the new file lands, which has no [Install] section.
	_ = systemctl("disable", "ios-rig-wifi.service")
	for _, u := range iosRetiredUnits {
		if err := os.Remove(filepath.Join(dir, u)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	body, err := iosAssets.ReadFile("ios_assets/ios-rig-wifi.service")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "ios-rig-wifi.service"), body, 0o644); err != nil {
		return err
	}
	if err := systemctl("daemon-reload"); err != nil {
		return err
	}
	// A running copy keeps the old script until it restarts; one that is
	// stopped stays stopped.
	return systemctl("try-restart", "ios-rig-wifi.service")
}

// iosSystemctl runs `systemctl --user`. A shell without a login session (an
// agent, cron, runuser) often lacks the bus variables, which makes systemctl
// fail with "Failed to connect to bus", so they are filled in when missing.
func iosSystemctl(args ...string) error {
	cmd := exec.Command("systemctl", append([]string{"--user"}, args...)...)
	cmd.Env = os.Environ()
	runtimeDir := os.Getenv("XDG_RUNTIME_DIR")
	if runtimeDir == "" {
		runtimeDir = fmt.Sprintf("/run/user/%d", os.Getuid())
		cmd.Env = append(cmd.Env, "XDG_RUNTIME_DIR="+runtimeDir)
	}
	if os.Getenv("DBUS_SESSION_BUS_ADDRESS") == "" {
		cmd.Env = append(cmd.Env, "DBUS_SESSION_BUS_ADDRESS=unix:path="+runtimeDir+"/bus")
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl --user %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return nil
}

// iosTunnelArgs builds the ssh invocation. It is separate from iosTunnelFg so
// the flags that matter can be asserted without opening a connection.
//
// Only Appium is forwarded. The usbmuxd socket forward the first version
// carried was dropped on 2026-09-12: Stolen Device Protection blocks the
// lockdown pair record it would need, and WebDriverAgent is reached straight
// over Wi-Fi instead.
func iosTunnelArgs(c iosConfig) []string {
	port := c.AppiumPort
	return []string{
		"-N",
		// A forward that cannot bind must kill the process. Without this ssh
		// stays connected with no tunnel, systemd sees a healthy service, and
		// every `ios shot` fails against a port nobody is watching.
		"-o", "ExitOnForwardFailure=yes",
		// The Mac is a roaming laptop, so the link dies without a FIN more
		// often than it closes cleanly. Keepalives turn that into an exit the
		// unit can restart from, instead of a socket that hangs.
		"-o", "ServerAliveInterval=20",
		"-o", "ServerAliveCountMax=3",
		"-o", "ConnectTimeout=10",
		"-o", "BatchMode=yes",
		"-o", "StrictHostKeyChecking=accept-new",
		"-L", port + ":127.0.0.1:" + port,
		c.target(),
	}
}

// iosAppiumForward makes 127.0.0.1:<AppiumPort> reach the Mac's Appium for
// the length of one verb and returns the function that closes it. Until
// 2026-12-05 an always-on unit held this forward, and while the Mac was away
// it swept the London LAN for it every 5 minutes. A forward someone already
// holds (`ios tunnel-fg`) is used as it is.
func iosAppiumForward(c iosConfig) (func(), error) {
	status := "http://127.0.0.1:" + c.AppiumPort + "/status"
	if httpOK(status, 3*time.Second) {
		return func() {}, nil
	}
	var stderr strings.Builder
	cmd := exec.Command("ssh", iosTunnelArgs(c)...)
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("could not start the SSH forward to %s: %w", c.target(), err)
	}
	exited := make(chan struct{})
	go func() { cmd.Wait(); close(exited) }()
	stop := func() {
		cmd.Process.Kill()
		<-exited
	}
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-exited:
			return nil, fmt.Errorf("the SSH forward to %s exited: %s", c.target(), strings.TrimSpace(stderr.String()))
		default:
		}
		if httpOK(status, 3*time.Second) {
			return stop, nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	stop()
	return nil, fmt.Errorf("Appium did not answer through the SSH forward to %s within 20s; "+
		"on the Mac: launchctl kickstart gui/$(id -u)/me.viktorbarzin.appium", c.target())
}

// iosTunnelFg carries Appium from the Mac's loopback to ours and stays in the
// foreground until interrupted, for a person who wants the forward held open
// across several commands. `ios shot` opens its own forward when it needs one.
// It is a verb rather than a raw ssh line so that the IOS_RIG_* overrides
// reach it: a second rig changes MAC_HOST and APPIUM_PORT and nothing else.
func iosTunnelFg(args []string) error {
	if iosHelpWanted(args) {
		fmt.Print(iosHelp())
		return nil
	}
	if len(args) > 0 {
		return fmt.Errorf("unknown flag %q", args[0])
	}
	c, err := iosResolved()
	if err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "forwarding Appium %s from %s\n", c.AppiumPort, c.target())
	ssh, err := exec.LookPath("ssh")
	if err != nil {
		return err
	}
	// exec rather than run, so a dropped link ends the verb with ssh's status.
	return syscall.Exec(ssh, append([]string{"ssh"}, iosTunnelArgs(c)...), os.Environ())
}

// iosTestAppTo writes the embedded proof-of-life app into dir, so
// `homelab ios install` has something to verify the whole path against.
func iosTestAppTo(dir string) error {
	for _, f := range []string{"project.yml", "Sources/RigTestApp.swift"} {
		body, err := iosAssets.ReadFile("ios_assets/testapp/" + f)
		if err != nil {
			return err
		}
		dest := filepath.Join(dir, f)
		if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(dest, body, 0o644); err != nil {
			return err
		}
	}
	return nil
}

var _ = json.Marshal // keep encoding/json imported for future structured output
