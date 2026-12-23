package main

import (
	"errors"
	"fmt"
	"html"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

const transcriptUsage = `homelab video transcript <url> [--lang L] [--whisper] [--model M] [--force]

Prints the transcript of one video (YouTube or any yt-dlp site) as Markdown,
ready to paste into a model: a header with the title, channel, link and length,
then the text in paragraphs with a [m:ss] time every minute or so.

It tries the site's own captions first, which takes seconds. With no captions,
or when YouTube refuses them, it downloads the audio and runs faster-whisper on
this machine: about a minute per minute of audio, plus several minutes the
first time while uv installs faster-whisper and the model loads.

  --lang     caption and speech language, default en for captions and
             auto-detect for whisper.
  --whisper  skip the captions and transcribe the audio.
  --model    faster-whisper model, default large-v3 (small is ~5x faster,
             less accurate).
  --force    ignore the saved copy and fetch again.

Each transcript is saved in ~/.local/share/homelab/transcripts/<video id>.md,
and a second run for the same video prints that copy without asking YouTube.
`

type transcriptArgs struct {
	url     string
	lang    string
	model   string
	whisper bool
	force   bool
	help    bool
}

func parseTranscriptArgs(args []string) (transcriptArgs, error) {
	out := transcriptArgs{model: "large-v3"}
	value := func(i *int, name, inline string, hasInline bool) (string, error) {
		if hasInline {
			return inline, nil
		}
		if *i+1 >= len(args) || strings.HasPrefix(args[*i+1], "-") {
			return "", fmt.Errorf("--%s needs a value", name)
		}
		*i++
		return args[*i], nil
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "-h" || a == "--help" {
			out.help = true
			continue
		}
		if !strings.HasPrefix(a, "-") {
			if !strings.HasPrefix(a, "http://") && !strings.HasPrefix(a, "https://") {
				return out, fmt.Errorf("%q is not a URL; homelab video transcript takes an http(s) link", a)
			}
			if out.url != "" {
				return out, errors.New("homelab video transcript takes one link at a time")
			}
			out.url = a
			continue
		}
		name, inline, hasInline := flagToken(a)
		switch name {
		case "whisper":
			out.whisper = true
		case "force":
			out.force = true
		case "lang", "model":
			v, err := value(&i, name, inline, hasInline)
			if err != nil {
				return out, err
			}
			if name == "lang" {
				out.lang = v
			} else {
				out.model = v
			}
		default:
			return out, fmt.Errorf("unknown flag %q; homelab video transcript takes --lang, --whisper, --model or --force", a)
		}
	}
	if out.url == "" && !out.help {
		return out, fmt.Errorf("usage: %s", strings.SplitN(transcriptUsage, "\n", 2)[0])
	}
	return out, nil
}

// speechLine is one line of speech and when it starts, in seconds.
type speechLine struct {
	start float64
	text  string
}

var vttTagRe = regexp.MustCompile(`<[^>]*>`)

// parseVTT reads WebVTT captions into lines. YouTube's auto captions repeat
// the previous line in each cue while the next one scrolls in, so a line equal
// to the one just kept is dropped.
func parseVTT(vtt string) []speechLine {
	raw := strings.Split(strings.ReplaceAll(vtt, "\r\n", "\n"), "\n")
	var out []speechLine
	inCue := false
	var start float64
	for i, l := range raw {
		if strings.Contains(l, "-->") {
			s, ok := parseVTTTime(strings.TrimSpace(strings.SplitN(l, "-->", 2)[0]))
			inCue, start = ok, s
			continue
		}
		if !inCue {
			continue
		}
		if i+1 < len(raw) && strings.Contains(raw[i+1], "-->") {
			continue // the next cue's identifier
		}
		text := strings.Join(strings.Fields(html.UnescapeString(vttTagRe.ReplaceAllString(l, ""))), " ")
		if text == "" || (len(out) > 0 && out[len(out)-1].text == text) {
			continue
		}
		out = append(out, speechLine{start: start, text: text})
	}
	return out
}

// parseVTTTime reads "hh:mm:ss.mmm" or "mm:ss.mmm" in whole milliseconds, so
// the result is the nearest float to the written time.
func parseVTTTime(s string) (float64, bool) {
	parts := strings.Split(s, ":")
	if len(parts) < 2 || len(parts) > 3 {
		return 0, false
	}
	secs, frac, _ := strings.Cut(parts[len(parts)-1], ".")
	ms := 0
	if frac != "" {
		frac = (frac + "000")[:3]
		n, err := strconv.Atoi(frac)
		if err != nil {
			return 0, false
		}
		ms = n
	}
	total := 0
	for _, p := range append(parts[:len(parts)-1], secs) {
		n, err := strconv.Atoi(p)
		if err != nil {
			return 0, false
		}
		total = total*60 + n
	}
	return float64(total*1000+ms) / 1000, true
}

// pickCaptionFile picks the .vtt yt-dlp wrote for lang: the exact language
// first, then a regional variant such as en-US.
func pickCaptionFile(dir, lang string) string {
	files, _ := filepath.Glob(filepath.Join(dir, "*.vtt"))
	sort.Strings(files)
	for _, f := range files {
		if strings.HasSuffix(f, "."+lang+".vtt") {
			return f
		}
	}
	for _, f := range files {
		if strings.Contains(filepath.Base(f), "."+lang+"-") {
			return f
		}
	}
	return ""
}

func clockTime(sec float64) string {
	s := int(sec)
	if s >= 3600 {
		return fmt.Sprintf("%d:%02d:%02d", s/3600, s/60%60, s%60)
	}
	return fmt.Sprintf("%d:%02d", s/60, s%60)
}

// formatTranscript writes the Markdown the command prints: a header, then a
// paragraph per minute or so, each opened by its start time.
func formatTranscript(m videoMeta, link, source string, lines []speechLine) string {
	var b strings.Builder
	fmt.Fprintf(&b, "# %s\n\n", firstNonEmpty(m.Title, link))
	if m.Uploader != "" {
		fmt.Fprintf(&b, "- Channel: %s\n", m.Uploader)
	}
	fmt.Fprintf(&b, "- Link: %s\n", link)
	if m.Duration > 0 {
		fmt.Fprintf(&b, "- Length: %s\n", clockTime(m.Duration))
	}
	fmt.Fprintf(&b, "- Transcript: %s\n", source)
	paraStart := -1.0
	for _, l := range lines {
		if paraStart < 0 || l.start-paraStart >= 60 {
			if paraStart >= 0 {
				b.WriteString("\n")
			}
			paraStart = l.start
			fmt.Fprintf(&b, "\n[%s] %s", clockTime(l.start), l.text)
			continue
		}
		b.WriteString(" " + l.text)
	}
	if len(lines) > 0 {
		b.WriteString("\n")
	}
	return b.String()
}

var transcriptIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

// transcriptCachePath is where a video's transcript is saved, or "" when the
// id is not a plain file name.
func transcriptCachePath(dir string, m videoMeta) string {
	if !transcriptIDRe.MatchString(m.ID) {
		return ""
	}
	return filepath.Join(dir, m.ID+".md")
}

// ytdlpCaptionArgs asks for one caption language only: every language is its
// own request to YouTube, and those are what it rate-limits.
func ytdlpCaptionArgs(videoURL, outDir, lang, cookiesPath string) []string {
	args := []string{
		"--skip-download", "--write-subs", "--write-auto-subs",
		"--sub-langs", lang, "--sub-format", "vtt",
		"-o", strings.TrimSuffix(outDir, "/") + "/%(id)s.%(ext)s",
		"--no-playlist", "--no-progress",
	}
	return append(append(args, youtubeCookieArgs(cookiesPath)...), videoURL)
}

// ytdlpAudioArgs downloads the best audio-only format, or the smallest
// complete file when the site has none.
func ytdlpAudioArgs(videoURL, outDir, cookiesPath string) []string {
	args := []string{
		"-f", "ba/b",
		"-o", strings.TrimSuffix(outDir, "/") + "/audio [%(id)s].%(ext)s",
		"--print-to-file", "after_move:filepath", videoPathFile(outDir),
		"--no-playlist", "--newline", "--progress",
	}
	return append(append(args, youtubeCookieArgs(cookiesPath)...), videoURL)
}

// youtubeIDFromURL reads the video id out of a YouTube link, so a saved
// transcript is found without asking YouTube anything.
func youtubeIDFromURL(raw string) string {
	if !isYouTube(raw) {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil {
		return ""
	}
	id := u.Query().Get("v")
	if id == "" {
		parts := strings.Split(strings.Trim(u.Path, "/"), "/")
		id = parts[len(parts)-1]
	}
	if !transcriptIDRe.MatchString(id) {
		return ""
	}
	return id
}

func transcriptDir() (string, error) {
	h, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(h, ".local", "share", "homelab", "transcripts"), nil
}

func videoTranscript(args []string) error {
	opts, err := parseTranscriptArgs(args)
	if err != nil {
		return err
	}
	if opts.help {
		fmt.Print(transcriptUsage)
		return nil
	}
	for _, bin := range []string{"yt-dlp", "ffmpeg"} {
		if _, err := exec.LookPath(bin); err != nil {
			return fmt.Errorf("%s is not on PATH; the devvm playbook installs it", bin)
		}
	}
	dir, err := transcriptDir()
	if err != nil {
		return err
	}
	if id := youtubeIDFromURL(opts.url); id != "" && !opts.force {
		if printSavedTranscript(transcriptCachePath(dir, videoMeta{ID: id})) {
			return nil
		}
	}
	tmp, err := os.MkdirTemp("", "homelab-transcript-"+currentUser()+"-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)

	cookies := ""
	if isYouTube(opts.url) {
		fmt.Fprintln(os.Stderr, "fetching YouTube cookies from the cluster Chrome…")
		if cookies, err = fetchYouTubeCookies(opts.url, tmp); err != nil {
			return fmt.Errorf("could not get YouTube cookies: %w", err)
		}
	}
	meta, err := probeVideo(opts.url, cookies)
	if err != nil {
		return err
	}
	cache := transcriptCachePath(dir, meta)
	if cache != "" && !opts.force && printSavedTranscript(cache) {
		return nil
	}

	var lines []speechLine
	source := ""
	if !opts.whisper {
		lines = fetchCaptions(opts.url, tmp, firstNonEmpty(opts.lang, "en"), cookies)
		source = "the site's captions"
	}
	if len(lines) == 0 {
		fmt.Fprintf(os.Stderr, "transcribing the audio with faster-whisper %s; about a minute per minute of audio…\n", opts.model)
		if lines, err = whisperTranscript(opts.url, tmp, opts.lang, opts.model, cookies); err != nil {
			return err
		}
		source = "faster-whisper " + opts.model
	}
	if len(lines) == 0 {
		return errors.New("the transcript came back empty; the video may have no speech")
	}
	out := formatTranscript(meta, opts.url, source, lines)
	if cache != "" {
		if err := os.MkdirAll(dir, 0o700); err == nil {
			if err := os.WriteFile(cache, []byte(out), 0o600); err == nil {
				fmt.Fprintf(os.Stderr, "saved: %s\n", cache)
			}
		}
	}
	fmt.Print(out)
	return nil
}

func printSavedTranscript(path string) bool {
	if path == "" {
		return false
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	fmt.Fprintf(os.Stderr, "saved copy: %s (--force fetches again)\n", path)
	fmt.Print(string(b))
	return true
}

// fetchCaptions returns the captions in lang, or nothing when the site has
// none or refuses them; the caller then falls back to whisper.
func fetchCaptions(videoURL, tmp, lang, cookies string) []speechLine {
	subs := filepath.Join(tmp, "subs")
	if err := os.MkdirAll(subs, 0o700); err != nil {
		return nil
	}
	cmd := exec.Command("yt-dlp", ytdlpCaptionArgs(videoURL, subs, lang, cookies)...)
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	if err := cmd.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "captions failed (%v); falling back to whisper\n", err)
		return nil
	}
	f := pickCaptionFile(subs, lang)
	if f == "" {
		fmt.Fprintf(os.Stderr, "no %s captions; falling back to whisper\n", lang)
		return nil
	}
	b, err := os.ReadFile(f)
	if err != nil {
		return nil
	}
	return parseVTT(string(b))
}

func whisperTranscript(videoURL, tmp, lang, model, cookies string) ([]speechLine, error) {
	cmd := exec.Command("yt-dlp", ytdlpAudioArgs(videoURL, tmp, cookies)...)
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("downloading the audio failed (%v); YouTube refuses some downloads from the homelab's address at random, retrying later sometimes works", err)
	}
	recorded, _ := os.ReadFile(videoPathFile(tmp))
	audio, err := finalVideoPath(string(recorded), tmp)
	if err != nil {
		return nil, err
	}
	got, err := runWhisper([]string{audio}, lang, model)
	if err != nil {
		return nil, err
	}
	t, ok := got[audio]
	if !ok {
		return nil, errors.New("the transcriber printed nothing for the audio")
	}
	if t.Error != "" {
		return nil, fmt.Errorf("the transcriber failed: %s", t.Error)
	}
	lines := make([]speechLine, 0, len(t.Segments))
	for _, s := range t.Segments {
		if x := strings.TrimSpace(s.Text); x != "" {
			lines = append(lines, speechLine{start: s.Start, text: x})
		}
	}
	return lines, nil
}
