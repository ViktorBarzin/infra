package main

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestParseTranscriptArgs(t *testing.T) {
	cases := []struct {
		name    string
		args    []string
		want    transcriptArgs
		wantErr string
	}{
		{name: "one url takes the defaults",
			args: []string{"https://youtu.be/abc"},
			want: transcriptArgs{url: "https://youtu.be/abc", model: "large-v3"}},
		{name: "lang, model and force",
			args: []string{"--lang", "bg", "--model=small", "--force", "https://youtu.be/abc"},
			want: transcriptArgs{url: "https://youtu.be/abc", lang: "bg", model: "small", force: true}},
		{name: "whisper skips the captions",
			args: []string{"https://youtu.be/abc", "--whisper"},
			want: transcriptArgs{url: "https://youtu.be/abc", model: "large-v3", whisper: true}},
		{name: "help needs no url", args: []string{"-h"},
			want: transcriptArgs{model: "large-v3", help: true}},
		{name: "no url", args: nil, wantErr: "usage"},
		{name: "two urls", args: []string{"https://a/1", "https://a/2"}, wantErr: "one link"},
		{name: "not a url", args: []string{"talk.mp4"}, wantErr: "not a URL"},
		{name: "unknown flag", args: []string{"--language", "en", "https://a/1"}, wantErr: "unknown flag"},
		{name: "valueless lang", args: []string{"https://a/1", "--lang"}, wantErr: "--lang"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, err := parseTranscriptArgs(c.args)
			if c.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), c.wantErr) {
					t.Fatalf("want error containing %q, got %v", c.wantErr, err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, c.want) {
				t.Fatalf("got %+v, want %+v", got, c.want)
			}
		})
	}
}

// YouTube auto captions repeat each line in the next cue while the next line
// scrolls in, and carry per-word timing tags.
const autoCaptionVTT = `WEBVTT
Kind: captions
Language: en

00:00:00.160 --> 00:00:02.869 align:start position:0%

so<00:00:00.480><c> today</c><00:00:00.880><c> we're</c>

00:00:02.869 --> 00:00:02.879 align:start position:0%
so today we're


00:00:02.879 --> 00:00:05.990 align:start position:0%
so today we're
talking<00:00:03.199><c> about</c><00:00:03.520><c> agents &amp; tools</c>

00:01:05.990 --> 00:01:08.000 align:start position:0%
talking about agents &amp; tools
which<c> matter</c>
`

func TestParseVTTDropsRollingRepeats(t *testing.T) {
	got := parseVTT(autoCaptionVTT)
	want := []speechLine{
		{start: 0.16, text: "so today we're"},
		{start: 2.879, text: "talking about agents & tools"},
		{start: 65.99, text: "which matter"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v\nwant %+v", got, want)
	}
}

func TestParseVTTManualCaptionsKeepEveryCue(t *testing.T) {
	vtt := "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.000\nHello there.\n\n2\n00:00:02.500 --> 00:00:04.000\nGeneral\nKenobi.\n"
	got := parseVTT(vtt)
	want := []speechLine{
		{start: 1, text: "Hello there."},
		{start: 2.5, text: "General"},
		{start: 2.5, text: "Kenobi."},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v\nwant %+v", got, want)
	}
}

func TestPickCaptionFile(t *testing.T) {
	dir := t.TempDir()
	for _, n := range []string{"abc.en-US.vtt", "abc.en.vtt", "abc.de.vtt", "notes.txt"} {
		if err := os.WriteFile(filepath.Join(dir, n), []byte("WEBVTT"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if got := pickCaptionFile(dir, "en"); filepath.Base(got) != "abc.en.vtt" {
		t.Fatalf("exact language first, got %q", got)
	}
	if got := pickCaptionFile(dir, "fr"); got != "" {
		t.Fatalf("no French file, got %q", got)
	}
	os.Remove(filepath.Join(dir, "abc.en.vtt"))
	if got := pickCaptionFile(dir, "en"); filepath.Base(got) != "abc.en-US.vtt" {
		t.Fatalf("a regional variant next, got %q", got)
	}
}

func TestFormatTranscriptGroupsByMinute(t *testing.T) {
	meta := videoMeta{ID: "abc", Title: "Agents are eating software", Uploader: "Theo - t3.gg", Duration: 3725}
	lines := []speechLine{
		{start: 0.2, text: "so today we're"},
		{start: 3, text: "talking about agents."},
		{start: 61, text: "Next part"},
		{start: 3700, text: "the end"},
	}
	got := formatTranscript(meta, "https://youtu.be/abc", "YouTube captions", lines)
	want := `# Agents are eating software

- Channel: Theo - t3.gg
- Link: https://youtu.be/abc
- Length: 1:02:05
- Transcript: YouTube captions

[0:00] so today we're talking about agents.

[1:01] Next part

[1:01:40] the end
`
	if got != want {
		t.Fatalf("got:\n%s\nwant:\n%s", got, want)
	}
}

func TestTranscriptCachePathUsesTheVideoID(t *testing.T) {
	if got := transcriptCachePath("/d", videoMeta{ID: "dQw4w9WgXcQ"}); got != "/d/dQw4w9WgXcQ.md" {
		t.Fatalf("got %q", got)
	}
	if got := transcriptCachePath("/d", videoMeta{ID: "../x"}); got != "" {
		t.Fatalf("an id that is not a plain name must not cache, got %q", got)
	}
}

func TestYtdlpCaptionArgsAskForOneLanguage(t *testing.T) {
	got := strings.Join(ytdlpCaptionArgs("https://youtu.be/abc", "/tmp/x", "en", "/tmp/x/cookies.txt"), " ")
	for _, want := range []string{"--skip-download", "--write-subs", "--write-auto-subs",
		"--sub-langs en", "--sub-format vtt", "-4", "--cookies /tmp/x/cookies.txt", "--no-playlist"} {
		if !strings.Contains(got, want) {
			t.Fatalf("missing %q in %s", want, got)
		}
	}
	if !strings.HasSuffix(got, "https://youtu.be/abc") {
		t.Fatalf("url must come last: %s", got)
	}
}

func TestYtdlpAudioArgsTakeAudioOnly(t *testing.T) {
	got := strings.Join(ytdlpAudioArgs("https://x.com/a/status/1", "/tmp/x", ""), " ")
	if !strings.Contains(got, "-f ba/b") || strings.Contains(got, "--cookies") {
		t.Fatalf("got %s", got)
	}
}

func TestYouTubeIDFromURL(t *testing.T) {
	cases := map[string]string{
		"https://www.youtube.com/watch?v=ezKv7ToxU60&t=42": "ezKv7ToxU60",
		"https://youtu.be/ezKv7ToxU60?si=x":                "ezKv7ToxU60",
		"https://www.youtube.com/shorts/ezKv7ToxU60":       "ezKv7ToxU60",
		"https://m.youtube.com/live/ezKv7ToxU60":           "ezKv7ToxU60",
		"https://www.youtube.com/watch?v=../etc":           "",
		"https://x.com/a/status/1":                         "",
	}
	for in, want := range cases {
		if got := youtubeIDFromURL(in); got != want {
			t.Errorf("%s: got %q, want %q", in, got, want)
		}
	}
}
