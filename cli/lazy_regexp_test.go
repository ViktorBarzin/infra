package main

import (
	"regexp"
	"testing"
)

func TestLazyRegexpsCompile(t *testing.T) {
	if len(lazyRegexps) == 0 {
		t.Fatal("no lazy regexps registered")
	}
	for _, p := range lazyRegexps {
		if _, err := regexp.Compile(p); err != nil {
			t.Errorf("%q: %v", p, err)
		}
	}
}
