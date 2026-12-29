package main

// would-wait's view of a shell command (contracts/protocol.md): split the
// text on ; & && || | and newlines, read each simple command's words as an
// argv and classify it with the same table as the daemon. Quotes, $(...),
// redirections and heredoc bodies are words or data, never commands.

import (
	"regexp"
	"strings"
)

// ClassifyShell classifies the text of a shell command; any heavy simple
// command makes the whole text heavy.
func ClassifyShell(text string) Verdict {
	for _, argv := range simpleCommands(text) {
		if v := ClassifyArgv(stripPrefix(argv)); v.Heavy {
			return v
		}
	}
	return light
}

var assignment = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=`)

var keywords = set("if", "then", "else", "elif", "fi", "do", "done", "while", "until",
	"case", "esac", "!", "{", "}", "function")

// wrappers run the rest of their argv; the map holds the flags that take a
// value, and positional says how many leading non-flag words belong to the
// wrapper (timeout's duration).
var wrappers = map[string]struct {
	valued     map[string]bool
	positional int
}{
	"exec":    {nil, 0},
	"command": {nil, 0},
	"builtin": {nil, 0},
	"nohup":   {nil, 0},
	"time":    {nil, 0},
	"nice":    {set("-n", "--adjustment"), 0},
	"ionice":  {set("-c", "-n", "-p", "--class", "--classdata"), 0},
	"stdbuf":  {set("-i", "-o", "-e"), 0},
	"sudo":    {set("-u", "-g", "-C", "-D", "-h", "-p", "-U"), 0},
	"timeout": {set("-k", "-s", "--kill-after", "--signal"), 1},
}

// stripPrefix drops shell keywords, NAME=value words and wrappers in front
// of the program.
func stripPrefix(argv []string) []string {
	for len(argv) > 0 {
		w := argv[0]
		if keywords[w] || assignment.MatchString(w) {
			argv = argv[1:]
			continue
		}
		wr, ok := wrappers[w]
		if !ok {
			return argv
		}
		argv = skipFlags(argv[1:], wr.valued)
		for i := 0; i < wr.positional && len(argv) > 0; i++ {
			argv = argv[1:]
		}
	}
	return argv
}

// simpleCommands tokenizes text the way a POSIX shell splits it into simple
// commands. It is a reader for classification, not a shell: anything it does
// not understand ends up as a word.
func simpleCommands(text string) [][]string {
	var (
		out      [][]string
		cur      []string
		word     strings.Builder
		inWord   bool
		dropNext bool     // the next word is a redirection target
		heredocs []string // delimiters whose bodies start at the next newline
		pendHere bool     // the next word is a heredoc delimiter
		r        = []rune(text)
	)
	endWord := func() {
		if !inWord {
			return
		}
		w := word.String()
		word.Reset()
		inWord = false
		switch {
		case pendHere:
			heredocs = append(heredocs, w)
			pendHere = false
		case dropNext:
			dropNext = false
		default:
			cur = append(cur, w)
		}
	}
	endCommand := func() {
		endWord()
		if len(cur) > 0 {
			out = append(out, cur)
		}
		cur = nil
	}
	for i := 0; i < len(r); i++ {
		c := r[i]
		switch {
		case c == '\\':
			if i+1 < len(r) {
				i++
				if r[i] != '\n' {
					word.WriteRune(r[i])
					inWord = true
				}
			}
		case c == '\'':
			inWord = true
			for i++; i < len(r) && r[i] != '\''; i++ {
				word.WriteRune(r[i])
			}
		case c == '"':
			inWord = true
			for i++; i < len(r) && r[i] != '"'; i++ {
				if r[i] == '\\' && i+1 < len(r) {
					i++
				}
				word.WriteRune(r[i])
			}
		case c == '$' && i+1 < len(r) && (r[i+1] == '(' || r[i+1] == '{'):
			inWord = true
			open, closing := r[i+1], map[rune]rune{'(': ')', '{': '}'}[r[i+1]]
			depth := 0
			for ; i < len(r); i++ {
				word.WriteRune(r[i])
				if r[i] == open {
					depth++
				} else if r[i] == closing {
					depth--
					if depth == 0 {
						break
					}
				}
			}
		case c == '`':
			inWord = true
			for i++; i < len(r) && r[i] != '`'; i++ {
				word.WriteRune(r[i])
			}
		case c == '#' && !inWord:
			for i+1 < len(r) && r[i+1] != '\n' {
				i++
			}
		case c == ' ' || c == '\t' || c == '\r':
			endWord()
		case c == '\n':
			endCommand()
			for _, delim := range heredocs {
				i = skipHeredoc(r, i, delim)
			}
			heredocs = nil
		case c == '<' || c == '>' || (c == '&' && i+1 < len(r) && r[i+1] == '>'):
			// An fd number glued to the operator (2>) is part of it.
			if inWord && isDigits(word.String()) {
				word.Reset()
				inWord = false
			}
			endWord()
			op := string(c)
			for i+1 < len(r) && strings.ContainsRune("<>&|-", r[i+1]) {
				i++
				op += string(r[i])
			}
			switch {
			case strings.HasPrefix(op, "<<<"):
				dropNext = true
			case strings.HasPrefix(op, "<<"):
				pendHere = true
			case strings.HasSuffix(op, "&") && i+1 < len(r) && (r[i+1] == '-' || isDigitRune(r[i+1])):
				// >&2, <&0: the target follows directly; drop it as a word.
				dropNext = true
			default:
				dropNext = true
			}
		case c == ';' || c == '&' || c == '|' || c == '(' || c == ')':
			endCommand()
			for i+1 < len(r) && strings.ContainsRune(";&|", r[i+1]) && c != '(' && c != ')' {
				i++
			}
		default:
			word.WriteRune(c)
			inWord = true
		}
	}
	endCommand()
	return out
}

// skipHeredoc returns the index of the newline that ends the heredoc body
// starting after r[nl], or the end of the text.
func skipHeredoc(r []rune, nl int, delim string) int {
	delim = strings.TrimSpace(delim)
	i := nl
	for i < len(r) {
		start := i + 1
		end := start
		for end < len(r) && r[end] != '\n' {
			end++
		}
		line := strings.TrimLeft(string(r[start:end]), "\t")
		i = end
		if line == delim || end >= len(r) {
			return i
		}
	}
	return i
}

func isDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if !isDigitRune(c) {
			return false
		}
	}
	return true
}

func isDigitRune(c rune) bool { return c >= '0' && c <= '9' }
