package main

import (
	"errors"
	"reflect"
	"testing"
)

func TestMtNodeArgv_QuotesEveryWord(t *testing.T) {
	got := mtNodeArgv("wizard@192.168.8.20", []string{"sh", "-c", "echo 'a b' > /x"})
	want := []string{
		"-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
		"wizard@192.168.8.20",
		"sudo", "-n", "'sh'", "'-c'", `'echo '\''a b'\'' > /x'`,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("argv\n got %q\nwant %q", got, want)
	}
}

func TestMtNodeArgv_SystemctlStop(t *testing.T) {
	got := mtNodeArgv("wizard@h", []string{"systemctl", "stop", "physical-node-tether.timer"})
	want := []string{
		"-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "wizard@h",
		"sudo", "-n", "'systemctl'", "'stop'", "'physical-node-tether.timer'",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("argv\n got %q\nwant %q", got, want)
	}
}

func TestMtSSHNode_UnreachableIsTyped(t *testing.T) {
	// ssh exits 255 when it cannot connect; BatchMode keeps it from asking.
	_, err := mtSSHNode{Target: "nobody@127.0.0.1 -p 1"}.Run(t.Context(), "true")
	var unreachable *mtNodeUnreachable
	if err == nil || !errors.As(err, &unreachable) {
		t.Fatalf("err = %v, want mtNodeUnreachable", err)
	}
}
