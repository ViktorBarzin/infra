package main

// The BPF object and its Go bindings are committed, so the devvm builds the
// daemon without clang. CI (.github/workflows/build-gate.yml) runs this again
// with clang 18 on Ubuntu 24.04 and fails on any difference.
//go:generate go run github.com/cilium/ebpf/cmd/bpf2go@v0.17.3 -target bpfel -type event gate bpf/gate.bpf.c -- -I./bpf -Wall -Werror
