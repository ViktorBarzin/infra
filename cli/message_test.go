package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseMessageArgs(t *testing.T) {
	t.Run("send with flags and text", func(t *testing.T) {
		o, err := parseMessageArgs("send", []string{"--to", "Anca Milea", "running", "10", "late"})
		if err != nil {
			t.Fatal(err)
		}
		if o.to != "Anca Milea" {
			t.Errorf("to = %q", o.to)
		}
		if o.text != "running 10 late" {
			t.Errorf("text = %q", o.text)
		}
		if o.via != "wa" {
			t.Errorf("default via = %q, want wa", o.via)
		}
	})
	t.Run("flags with equals and dry-run/yes", func(t *testing.T) {
		o, err := parseMessageArgs("send", []string{"--to=Bob", "--dry-run", "--yes", "hi"})
		if err != nil {
			t.Fatal(err)
		}
		if o.to != "Bob" || !o.dryRun || !o.yes || o.text != "hi" {
			t.Errorf("%+v", o)
		}
	})
	t.Run("read limit default and override", func(t *testing.T) {
		o, _ := parseMessageArgs("read", []string{"--to", "X"})
		if o.limit != 20 {
			t.Errorf("default limit = %d, want 20", o.limit)
		}
		o, _ = parseMessageArgs("read", []string{"--to", "X", "--limit", "5"})
		if o.limit != 5 {
			t.Errorf("limit = %d, want 5", o.limit)
		}
	})
	// sleep.wake-on-call, link.shows-qr: viber and the link verb parse like
	// the other platforms and verbs.
	t.Run("viber link and read", func(t *testing.T) {
		o, err := parseMessageArgs("link", []string{"--via", "viber"})
		if err != nil || o.verb != "link" || canonicalVia(o.via) != "viber" {
			t.Errorf("link: %+v, %v", o, err)
		}
		o, err = parseMessageArgs("read", []string{"--via=viber", "--to", "Notes", "--limit", "500"})
		if err != nil || o.to != "Notes" || o.limit != 500 || canonicalVia(o.via) != "viber" {
			t.Errorf("read: %+v, %v", o, err)
		}
	})
	t.Run("unknown flag errors", func(t *testing.T) {
		if _, err := parseMessageArgs("send", []string{"--nope"}); err == nil {
			t.Error("expected error for --nope")
		}
	})
	t.Run("bad limit errors", func(t *testing.T) {
		if _, err := parseMessageArgs("read", []string{"--limit", "abc"}); err == nil {
			t.Error("expected error for non-int limit")
		}
	})
}

func TestBuildAuditRecord(t *testing.T) {
	r := buildAuditRecord("2026-07-20T19:00:00Z", "wa", "send", "Anca Milea", "hello there", "", "sent")
	if r.Chars != 11 {
		t.Errorf("chars = %d, want 11", r.Chars)
	}
	if len(r.SHA8) != 8 {
		t.Errorf("sha8 = %q", r.SHA8)
	}
	if r.Preview != "hello there" {
		t.Errorf("preview = %q", r.Preview)
	}
	// determinism of the hash
	r2 := buildAuditRecord("later", "wa", "send", "X", "hello there", "", "sent")
	if r.SHA8 != r2.SHA8 {
		t.Errorf("sha8 not deterministic on text: %q vs %q", r.SHA8, r2.SHA8)
	}
	// long preview truncates with ellipsis
	long := strings.Repeat("x", 100)
	rl := buildAuditRecord("t", "wa", "send", "X", long, "", "sent")
	if !strings.HasSuffix(rl.Preview, "…") || len([]rune(rl.Preview)) != 61 {
		t.Errorf("preview truncation wrong: %d runes", len([]rune(rl.Preview)))
	}
	// serializes to one JSON line
	ln, err := r.line()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(ln, "\n") {
		t.Error("audit line must be single-line")
	}
	var back auditRecord
	if err := json.Unmarshal([]byte(ln), &back); err != nil {
		t.Fatalf("round-trip: %v", err)
	}
	if back.To != "Anca Milea" {
		t.Errorf("round-trip to = %q", back.To)
	}
}

// A delegation is a multi-line message, and Enter alone sends in WhatsApp
// Web, so the automation must type newlines as Shift+Enter.
func TestMessageWATypesNewlineAsShiftEnter(t *testing.T) {
	if !strings.Contains(messageWAJS, `if (ch === '\n') await page.keyboard.press('Shift+Enter');`) {
		t.Error("message_wa.js typeHuman no longer types a newline as Shift+Enter")
	}
}

// A bot contact (Muse) sends "rich_response" messages with no
// span.copyable-text; read must not filter rows on it (infra#219).
func TestMessageWAReadKeepsRowsWithoutCopyableText(t *testing.T) {
	if strings.Contains(messageWAJS, `.filter((e) => e.querySelector('span.copyable-text'))`) {
		t.Error("message_wa.js read filters rows on span.copyable-text again; bot replies would vanish")
	}
	if !strings.Contains(messageWAJS, "WAWebCollections") {
		t.Error("message_wa.js read no longer takes direction from the WhatsApp store")
	}
}

// dismissPopupsSource returns the body of message_wa.js's dismissPopups.
func dismissPopupsSource(t *testing.T) string {
	t.Helper()
	start := strings.Index(messageWAJS, "async function dismissPopups()")
	if start < 0 {
		t.Fatal("message_wa.js has no dismissPopups()")
	}
	end := strings.Index(messageWAJS[start:], "\n}\n")
	if end < 0 {
		t.Fatal("dismissPopups() has no closing brace at column 0")
	}
	return messageWAJS[start : start+end]
}

// WhatsApp's newer announcement dialogs ("What's new on WhatsApp Web",
// "Manage your groups ...") sit in a data-wds-dialog-overlay that takes every
// click on the chat list, so read, contacts and send timed out after 30 s
// (infra#318). On 2026-12-22 getByRole found no button in them and only
// Escape closed them, so dismissPopups must look for these dialogs and fall
// back to Escape.
func TestMessageWADismissesOverlayDialogs(t *testing.T) {
	src := dismissPopupsSource(t)
	for _, want := range []string{
		`[data-testid="confirm-popup"]`,
		`[data-wds-dialog-overlay="true"]`,
		`[role="dialog"]`,
		`page.keyboard.press('Escape')`,
	} {
		if !strings.Contains(src, want) {
			t.Errorf("dismissPopups() no longer handles %s", want)
		}
	}
	if strings.Contains(src, "getByRole(") {
		t.Error("dismissPopups() finds buttons with getByRole, which saw no button in WhatsApp's overlay dialogs (infra#318)")
	}
}

// Only a button with a harmless label may be clicked: the dialogs sit over
// Viktor's real account, and a wrong click could leave a group or block a chat.
func TestMessageWADismissClicksOnlyHarmlessLabels(t *testing.T) {
	src := dismissPopupsSource(t)
	if !strings.Contains(src, `/^(continue|dismiss|ok|got it|close|not now)$/i`) {
		t.Error("dismissPopups() lost its harmless-label allowlist")
	}
}

// Right after a page load WhatsApp Web is still syncing and the chat renders
// no messages, so read must wait for the thread instead of a fixed sleep, or
// it reads 0 messages from every chat (infra#360).
func TestMessageWAReadWaitsForThread(t *testing.T) {
	start := strings.Index(messageWAJS, "async function doRead()")
	if start < 0 {
		t.Fatal("message_wa.js has no doRead()")
	}
	body := messageWAJS[start:]
	open := strings.Index(body, "await openFuzzy(TO);")
	wait := strings.Index(body, "await waitThread();")
	store := strings.Index(body, "WAWebCollections")
	if open < 0 || wait < 0 || wait < open {
		t.Fatal("doRead no longer waits for the thread (waitThread) after opening the chat")
	}
	if store < wait {
		t.Error("doRead reads the WhatsApp store before the thread has loaded")
	}
	if !strings.Contains(messageWAJS, "/Syncing messages/i") {
		t.Error("waitThread no longer holds the read while WhatsApp shows 'Syncing messages'")
	}
}

// send.file: WhatsApp takes --file like Viber. A bad file fails before the
// preview and before any browser work; a good one shows as [file] in it.
func TestMessageSendWAFile(t *testing.T) {
	t.Setenv("HOMELAB_MESSAGE_AUDIT", filepath.Join(t.TempDir(), "audit.jsonl"))
	dir := t.TempDir()
	missing := filepath.Join(dir, "nope.epub")
	for name, path := range map[string]string{"missing": missing, "directory": dir} {
		t.Run(name+" file fails first", func(t *testing.T) {
			// No --dry-run: if the check came after the preview, this would
			// go on to drive the browser.
			out, err := captureStdout(t, func() error {
				return messageSend([]string{"--via", "wa", "--to", "Viktor Barzin", "hi", "--file", path, "--yes"})
			})
			if err == nil || !strings.Contains(err.Error(), path) {
				t.Fatalf("err = %v, want one naming %s", err, path)
			}
			if strings.Contains(out, "WhatsApp") {
				t.Errorf("previewed a send with a bad file:\n%s", out)
			}
		})
	}
	t.Run("dry-run previews the file", func(t *testing.T) {
		book := filepath.Join(dir, "book.epub")
		if err := os.WriteFile(book, []byte("PK"), 0o600); err != nil {
			t.Fatal(err)
		}
		out, err := captureStdout(t, func() error {
			return messageSend([]string{"--via", "wa", "--to", "Viktor Barzin", "a book", "--file", book, "--dry-run"})
		})
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out, "[file] "+book) || !strings.Contains(out, "[dry-run]") {
			t.Errorf("preview = %q", out)
		}
	})
	t.Run("messenger still refuses --file", func(t *testing.T) {
		if err := messageSend([]string{"--via", "messenger", "--to", "X", "hi", "--file", missing}); err == nil {
			t.Error("messenger accepted --file")
		}
	})
}
