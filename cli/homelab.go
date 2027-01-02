package main

import (
	"fmt"
	"os"
	"strings"
)

// version is stamped at build time via -ldflags "-X main.version=vX.Y.Z".
var version = "dev"

// buildRegistry returns every homelab verb. New verb-groups append here.
func buildRegistry() []Command {
	var reg []Command
	reg = append(reg, claimCommands()...)
	reg = append(reg, tfCommands()...)
	reg = append(reg, workCommands()...)
	reg = append(reg, k8sCommands()...)
	reg = append(reg, memoryCommands()...)
	reg = append(reg, pagesCommands()...)
	reg = append(reg, printCommands()...)
	reg = append(reg, ciCommands()...)
	reg = append(reg, deployCommands()...)
	reg = append(reg, netCommands()...)
	reg = append(reg, smsCommands()...)
	reg = append(reg, obsCommands()...)
	reg = append(reg, edgesCommands()...)
	reg = append(reg, usageCommands()...)
	reg = append(reg, claudeUsageCommands()...)
	reg = append(reg, claudeSessionsCommands()...)
	reg = append(reg, netsecCommands()...)
	reg = append(reg, haCommands()...)
	reg = append(reg, yikoCommands()...)
	reg = append(reg, haWhoCommands()...)
	reg = append(reg, yikoDriveCommands()...)
	reg = append(reg, browserCommands()...)
	reg = append(reg, messageCommands()...)
	reg = append(reg, inboxCommands()...)
	reg = append(reg, delegateCommands()...)
	reg = append(reg, vaultCommands()...)
	reg = append(reg, inviteCommands()...)
	reg = append(reg, servicesCommands()...)
	reg = append(reg, reflectCommands()...)
	reg = append(reg, qualityCommands()...)
	reg = append(reg, shareCommands()...)
	reg = append(reg, mapCommands()...)
	reg = append(reg, dealsCommands()...)
	reg = append(reg, videoCommands()...)
	reg = append(reg, pasteCommands()...)
	reg = append(reg, crowdsecCommands()...)
	reg = append(reg, iosCommands()...)
	reg = append(reg, cameraCommands()...)
	reg = append(reg, vm300Commands()...)
	reg = append(reg, fleetCommands()...)
	reg = append(reg, codexBudgetCommands()...)
	reg = append(reg, maintenanceCommands()...)
	reg = append(reg, precisionCommands()...)
	reg = append(reg, restartCommands()...)
	reg = append(reg, nodeCommands()...)
	reg = append(reg, routerCommands()...)
	reg = append(reg, etcdCommands()...)
	return reg
}

// dispatchTop handles the homelab verb surface. handled=false means the args are
// not a homelab verb, so main() falls back to the legacy -use-case path.
func dispatchTop(args []string) (handled bool, err error) {
	if len(args) == 0 {
		fmt.Print(usage())
		return true, nil
	}
	switch args[0] {
	case "help", "-h", "--help":
		fmt.Print(usage())
		return true, nil
	case "version", "--version":
		fmt.Println("homelab " + version)
		return true, nil
	case "hook":
		// The agent hooks' fast path (hook.go): no registry, no telemetry.
		os.Exit(hookMain(args[1:], os.Stdin, os.Stdout))
	case usagePushVerb:
		usagePushMain(args[1:])
		return true, nil
	case "manifest":
		reg := buildRegistry()
		if containsArg(args[1:], "--json") {
			out, err := manifestJSON(reg)
			if err != nil {
				return true, err
			}
			fmt.Println(out)
			return true, nil
		}
		fmt.Print(manifestText(reg))
		return true, nil
	}
	if strings.HasPrefix(args[0], "-") {
		return false, nil
	}
	reg := buildRegistry()
	if !isCommandGroup(reg, args[0]) {
		return false, nil
	}
	return true, dispatch(reg, args)
}

func isCommandGroup(reg []Command, group string) bool {
	for _, c := range reg {
		if len(c.Path) > 0 && c.Path[0] == group {
			return true
		}
	}
	return false
}

// flagToken splits one argv token into a dash-insensitive flag name and its
// inline value: "--field=x" and "-field=x" both give ("field", "x", true), and
// "--burn" gives ("burn", "", false).
//
// Accepting either dash count is deliberate. The tools these verbs wrap (`vault`,
// `bw`, `kubectl`) disagree on the convention, so muscle memory produces both —
// and a flag we fail to recognise must be an ERROR, never a token dropped on the
// floor. A parser that silently ignores an unmatched flag falls through to its
// DEFAULT, which is how `vault kv get -field=K` printed a whole secret and
// `vault get item -field=username` returned the password (both 2026-09-10).
// Reach for this in any hand-rolled arg loop, and end the switch with a
// `default:` that errors.
func flagToken(a string) (name, value string, hasValue bool) {
	return strings.Cut(strings.TrimLeft(a, "-"), "=")
}

func containsArg(args []string, want string) bool {
	for _, a := range args {
		if a == want {
			return true
		}
	}
	return false
}

func usage() string {
	var b strings.Builder
	fmt.Fprintf(&b, "homelab %s — unified homelab operations CLI\n\n", version)
	b.WriteString("Usage:\n  homelab <command> [args]\n\nCommands:\n")
	for _, line := range strings.Split(strings.TrimRight(manifestText(buildRegistry()), "\n"), "\n") {
		if line != "" {
			b.WriteString("  " + line + "\n")
		}
	}
	b.WriteString("\n  manifest [--json]   list all commands (machine-readable with --json)\n")
	b.WriteString("  version             print version\n")
	b.WriteString("\nLegacy webhook use-cases remain available via -use-case=<name>.\n")
	return b.String()
}
