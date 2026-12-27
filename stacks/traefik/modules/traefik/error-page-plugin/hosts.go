package error_page_plugin

import (
	"fmt"
	"strings"
)

// hostMatcher matches host names against exact names and "*.suffix" patterns.
// The same rules as analytics-inject-plugin; a plugin cannot import another.
type hostMatcher struct {
	exact    map[string]bool
	suffixes []string // ".example.com" for "*.example.com"
}

// newHostMatcher validates and compiles patterns. A pattern is a host name
// (letters, digits, '-', '_', '.') or "*." followed by one. "*.example.com"
// matches subdomains of example.com, not example.com itself.
func newHostMatcher(patterns []string) (*hostMatcher, error) {
	m := &hostMatcher{exact: map[string]bool{}}
	for _, raw := range patterns {
		p := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(raw)), ".")
		if strings.HasPrefix(p, "*.") {
			rest := p[2:]
			if !validHostName(rest) {
				return nil, fmt.Errorf("invalid host pattern %q", raw)
			}
			m.suffixes = append(m.suffixes, "."+rest)
			continue
		}
		if !validHostName(p) {
			return nil, fmt.Errorf("invalid host pattern %q", raw)
		}
		m.exact[p] = true
	}
	return m, nil
}

func validHostName(s string) bool {
	if s == "" || s[0] == '.' || s[len(s)-1] == '.' || strings.Contains(s, "..") {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' && c != '_' && c != '.' {
			return false
		}
	}
	return true
}

func (m *hostMatcher) empty() bool {
	return len(m.exact) == 0 && len(m.suffixes) == 0
}

// match takes a host already passed through normalizeHost.
func (m *hostMatcher) match(host string) bool {
	if host == "" {
		return false
	}
	if m.exact[host] {
		return true
	}
	for _, s := range m.suffixes {
		if len(host) > len(s) && strings.HasSuffix(host, s) {
			return true
		}
	}
	return false
}

// stripPort drops a port and IPv6 brackets from a Host header value and
// keeps the rest as the client typed it.
func stripPort(h string) string {
	h = strings.TrimSpace(h)
	if strings.HasPrefix(h, "[") {
		if end := strings.IndexByte(h, ']'); end > 0 {
			return h[1:end]
		}
		return h
	}
	if strings.Count(h, ":") == 1 {
		return h[:strings.IndexByte(h, ':')]
	}
	return h
}

// normalizeHost is the form hosts are compared in: no port, lower case, no
// trailing dot.
func normalizeHost(h string) string {
	return strings.TrimSuffix(strings.ToLower(stripPort(h)), ".")
}
