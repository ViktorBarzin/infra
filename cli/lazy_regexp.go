package main

import (
	"regexp"
	"sync"
)

// lazyRegexps lists every pattern lazyRegexp holds, so a test can compile
// them all: a bad pattern fails `go test` instead of the first call that uses it.
var lazyRegexps []string

// lazyRegexp compiles pattern on first use. Every homelab call is a fresh
// process, and compiling the 70 package-level patterns at start took most of
// the main package's init time although each verb uses few of them.
func lazyRegexp(pattern string) func() *regexp.Regexp {
	lazyRegexps = append(lazyRegexps, pattern)
	return sync.OnceValue(func() *regexp.Regexp { return regexp.MustCompile(pattern) })
}
