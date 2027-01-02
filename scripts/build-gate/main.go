// Command build-gate limits heavy agent build and test work on the devvm to
// 3 jobs at once (specs/010-build-gate/spec.md).
//
//	build-gate run [--pin-dir D] [--socket S] [--roots comm,comm:needle]
//	build-gate release-all [--pin-dir D]
//	build-gate detach [--pin-dir D]
//	build-gate status [--socket S]
//	build-gate would-wait [--socket S] <command text>
//	build-gate classify [--comm C] <argv...>
package main

import (
	"flag"
	"fmt"
	"os"
	"strings"
)

const (
	defaultPinDir = "/sys/fs/bpf/build-gate"
	defaultSocket = "/run/build-gate/sock"
)

func usage() {
	fmt.Fprintln(os.Stderr, "usage: build-gate run|release-all|detach|status|would-wait|classify [flags] [args]")
	os.Exit(2)
}

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	cmd := os.Args[1]
	fs := flag.NewFlagSet(cmd, flag.ExitOnError)
	pinDir := fs.String("pin-dir", defaultPinDir, "bpffs directory for the pinned links and maps")
	socket := fs.String("socket", defaultSocket, "unix socket path")
	roots := fs.String("roots", DefaultRoots, "agent roots: comm or comm:needle, comma-separated")
	comm := fs.String("comm", "", "classify: the kernel comm (default: argv[0]'s basename)")
	offload := fs.String("offload-users", "", "run: OS users who may use the Precision, comma-separated; their wait notice suggests it")
	_ = fs.Parse(os.Args[2:])
	logStdout := func(line string) { fmt.Println(line) }

	var err error
	switch cmd {
	case "run":
		var users []string
		for _, u := range strings.Split(*offload, ",") {
			if u = strings.TrimSpace(u); u != "" {
				users = append(users, u)
			}
		}
		err = run(Options{PinDir: *pinDir, Socket: *socket, Roots: *roots, OffloadUsers: users})
	case "release-all":
		err = releaseAll(*pinDir, logStdout)
	case "detach":
		err = detach(*pinDir, logStdout)
	case "status":
		var out string
		if out, err = ask(*socket, "status"); err == nil {
			fmt.Println(out)
		}
	case "would-wait":
		var out string
		if out, err = ask(*socket, "would-wait "+strings.Join(fs.Args(), " ")); err == nil {
			fmt.Println(out)
		}
	case "classify":
		args := fs.Args()
		if len(args) == 0 {
			usage()
		}
		c := *comm
		if c == "" {
			c = commOf(args[0])
		}
		if v := Classify(c, args); v.Heavy {
			fmt.Println("heavy", v.Rule)
		} else {
			fmt.Println("light")
		}
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "build-gate:", err)
		os.Exit(1)
	}
}
