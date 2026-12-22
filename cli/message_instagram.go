package main

import (
	"bufio"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode"
)

// `message read --via instagram` reads one Instagram DM thread as Viktor and
// transcribes its voice notes on this machine. It is read-only on purpose:
// Instagram is the most ban-aggressive of the three platforms (design doc,
// "Instagram, read only"), so send and contacts are refused and the browser
// half only opens the inbox, opens the thread and presses Play. Photos in the
// thread are saved next to the voice notes and printed as their path.

//go:embed message_instagram_lib.js
var messageInstagramLibJS string

//go:embed message_instagram.js
var messageInstagramJS string

//go:embed message_transcribe.py
var messageTranscribePy string

// Pinned for the faster-whisper stack: tqdm 4.70.1 ships without tqdm.auto,
// and huggingface_hub 1.x pulls httpcore2, which needs truststore.
var igWhisperDeps = []string{"faster-whisper==1.2.1", "tqdm<4.70", "huggingface_hub<1"}

func instagramScript() string { return messageInstagramLibJS + "\n" + messageInstagramJS }

type igThread struct {
	Key   string `json:"key"`
	Title string `json:"title"`
}

type igAudio struct {
	Fbid       string `json:"fbid"`
	DurationMs int64  `json:"durationMs"`
}

// igPhoto is one image of a message: File is its name in the browser half's
// output directory when it was saved this run, Error why it was not.
type igPhoto struct {
	Fbid  string `json:"fbid"`
	File  string `json:"file"`
	Error string `json:"error"`
}

type igMessage struct {
	ID         string    `json:"id"`
	TsMs       int64     `json:"tsMs"`
	SenderName string    `json:"senderName"`
	FromMe     bool      `json:"fromMe"`
	Kind       string    `json:"kind"`
	Type       string    `json:"type"`
	Text       string    `json:"text"`
	Audio      []igAudio `json:"audio"`
	Photos     []igPhoto `json:"photos"`
}

// igResult is what the browser half writes to result.json. UnparsedPhotos
// holds the content of each image message with no image URL found in it.
type igResult struct {
	Thread         igThread          `json:"thread"`
	Messages       []igMessage       `json:"messages"`
	MissingAudio   []string          `json:"missingAudio"`
	Plays          int               `json:"plays"`
	PhotoFetches   int               `json:"photoFetches"`
	PhotoStop      string            `json:"photoStop"`
	UnparsedPhotos []json.RawMessage `json:"unparsedPhotos"`
}

type igSegment struct {
	Start float64 `json:"start"`
	End   float64 `json:"end"`
	Text  string  `json:"text"`
}

type igTranscript struct {
	File     string      `json:"file"`
	Language string      `json:"language"`
	Duration float64     `json:"duration"`
	Segments []igSegment `json:"segments"`
	Error    string      `json:"error"`
}

// Text joins the segments into one paragraph, ready to paste.
func (t igTranscript) Text() string {
	parts := make([]string, 0, len(t.Segments))
	for _, s := range t.Segments {
		if x := strings.TrimSpace(s.Text); x != "" {
			parts = append(parts, x)
		}
	}
	return strings.Join(parts, " ")
}

// igThreadSlug turns a chat name into a directory name: lower-case letters and
// digits of any script, joined by single dashes.
func igThreadSlug(name string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(name) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			if dash && b.Len() > 0 {
				b.WriteByte('-')
			}
			b.WriteRune(r)
			dash = false
		} else {
			dash = true
		}
	}
	if b.Len() == 0 {
		return "chat"
	}
	return b.String()
}

var igThreadURL = regexp.MustCompile(`/direct/t/([0-9]+)`)

// igThreadKeyArg returns the thread id when --to is one (digits, or a
// /direct/t/<id> URL), so the read opens that thread without the inbox.
func igThreadKeyArg(to string) string {
	to = strings.TrimSpace(to)
	if m := igThreadURL.FindStringSubmatch(to); m != nil {
		return m[1]
	}
	if to != "" && strings.Trim(to, "0123456789") == "" {
		return to
	}
	return ""
}

// igThreadDir is the chat's directory under base: the slug of the name, or,
// when --to is a thread id, the directory an earlier read saved that id in.
func igThreadDir(base, to string) string {
	if key := igThreadKeyArg(to); key != "" {
		entries, _ := os.ReadDir(base)
		for _, e := range entries {
			var t igThread
			b, err := os.ReadFile(filepath.Join(base, e.Name(), "thread.json"))
			if err == nil && json.Unmarshal(b, &t) == nil && t.Key == key {
				return filepath.Join(base, e.Name())
			}
		}
	}
	return filepath.Join(base, igThreadSlug(to))
}

func igDataDir() string {
	if v := os.Getenv("XDG_DATA_HOME"); v != "" {
		return filepath.Join(v, "homelab", "instagram")
	}
	if h, err := os.UserHomeDir(); err == nil {
		return filepath.Join(h, ".local", "share", "homelab", "instagram")
	}
	return filepath.Join(".local", "share", "homelab", "instagram")
}

// igEnsureDir makes the thread directory and its parent, both mode 0700: they
// hold other people's voice notes.
func igEnsureDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	for _, d := range []string{filepath.Dir(dir), dir} {
		if err := os.Chmod(d, 0o700); err != nil {
			return err
		}
	}
	return nil
}

// igWriteTranscript stores a voice note's transcript as <fbid>.txt (the joined
// text, which is also the cache marker) and <fbid>.json (segments, language).
func igWriteTranscript(dir, fbid string, t igTranscript) error {
	js, err := json.MarshalIndent(t, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, fbid+".json"), js, 0o600); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, fbid+".txt"), []byte(t.Text()+"\n"), 0o600)
}

// igLoadTranscripts returns the transcripts already in dir, by attachment id.
func igLoadTranscripts(dir string) map[string]string {
	out := map[string]string{}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return out
	}
	for _, e := range entries {
		name := e.Name()
		if e.IsDir() || !strings.HasSuffix(name, ".txt") {
			continue
		}
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			continue
		}
		out[strings.TrimSuffix(name, ".txt")] = strings.TrimSpace(string(b))
	}
	return out
}

// igCopyPrivate copies src to dst, mode 0600.
func igCopyPrivate(src, dst string) error {
	b, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := os.WriteFile(dst, b, 0o600); err != nil {
		return err
	}
	return os.Chmod(dst, 0o600)
}

// igSaveAudio copies a captured voice note into the thread directory as
// <fbid>.m4a, mode 0600, and returns its path.
func igSaveAudio(src, dir, fbid string) (string, error) {
	dst := filepath.Join(dir, fbid+".m4a")
	return dst, igCopyPrivate(src, dst)
}

var igPhotoExts = map[string]bool{".jpg": true, ".png": true, ".webp": true, ".gif": true, ".heic": true, ".avif": true}

// igSavePhoto copies a photo the browser half saved in out, by its file name
// <id>.<ext>, into the thread directory, mode 0600, and returns its path.
func igSavePhoto(out, dir, name string) (string, error) {
	if name != filepath.Base(name) || !igPhotoExts[filepath.Ext(name)] {
		return "", fmt.Errorf("instagram read: bad photo file name %q", name)
	}
	dst := filepath.Join(dir, name)
	return dst, igCopyPrivate(filepath.Join(out, name), dst)
}

// igLoadPhotos returns the photos already saved in dir, by id.
func igLoadPhotos(dir string) map[string]string {
	out := map[string]string{}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return out
	}
	for _, e := range entries {
		ext := filepath.Ext(e.Name())
		if e.IsDir() || !igPhotoExts[ext] {
			continue
		}
		out[strings.TrimSuffix(e.Name(), ext)] = filepath.Join(dir, e.Name())
	}
	return out
}

// parseTranscriberOutput reads the helper's JSON lines, by input file path.
// Lines that are not JSON (a library's stray log line) are skipped.
func parseTranscriberOutput(r io.Reader) (map[string]igTranscript, error) {
	out := map[string]igTranscript{}
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 1<<20), 16<<20)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if !strings.HasPrefix(line, "{") {
			continue
		}
		var t igTranscript
		if err := json.Unmarshal([]byte(line), &t); err != nil || t.File == "" {
			continue
		}
		out[t.File] = t
	}
	return out, sc.Err()
}

func igFmtDuration(ms int64) string {
	s := ms / 1000
	return fmt.Sprintf("%d:%02d", s/60, s%60)
}

// formatIGRead prints the thread oldest first, one message per line, with each
// voice note's transcript and each photo's path inline, so the output pastes
// straight into a session. photos maps a photo id to its saved path.
func formatIGRead(res igResult, transcripts, failed, photos map[string]string, loc *time.Location) string {
	var b strings.Builder
	fmt.Fprintf(&b, "--- %s (Instagram, last %d) ---\n", res.Thread.Title, len(res.Messages))
	for _, m := range res.Messages {
		who := m.SenderName
		if m.FromMe {
			who += " (you)"
		}
		var body string
		switch m.Kind {
		case "voice":
			var parts []string
			for _, a := range m.Audio {
				p := "[voice " + igFmtDuration(a.DurationMs) + "] "
				switch {
				case transcripts[a.Fbid] != "":
					p += transcripts[a.Fbid]
				case failed[a.Fbid] != "":
					p += "(transcription failed: " + failed[a.Fbid] + ")"
				default:
					p += "(audio not captured this run; run the read again to fetch it)"
				}
				parts = append(parts, p)
			}
			body = strings.Join(parts, " ")
		case "text", "other":
			body = m.Text
			if body == "" {
				body = "[" + strings.ToLower(m.Type) + "]"
			}
		case "photo":
			var parts []string
			for _, p := range m.Photos {
				switch {
				case photos[p.Fbid] != "":
					parts = append(parts, "[photo] "+photos[p.Fbid])
				case p.Error != "":
					parts = append(parts, "[photo] (not saved: "+p.Error+")")
				default:
					parts = append(parts, "[photo] (not saved this run)")
				}
			}
			if len(parts) == 0 {
				parts = append(parts, "[photo] (not saved: no image URL in the page's data)")
			}
			body = strings.TrimSpace(strings.Join(parts, " ") + " " + m.Text)
		case "share":
			body = strings.TrimSpace("[shared post] " + m.Text)
		default:
			body = strings.TrimSpace("[" + m.Kind + "] " + m.Text)
		}
		ts := time.UnixMilli(m.TsMs).In(loc).Format("2006-01-02 15:04 MST")
		fmt.Fprintf(&b, "%s  %s: %s\n", ts, who, strings.ReplaceAll(body, "\n", "\n    "))
	}
	return b.String()
}

// uvPath finds uv on PATH, then where its installer puts it.
func uvPath() (string, error) {
	if p, err := exec.LookPath("uv"); err == nil {
		return p, nil
	}
	if h, err := os.UserHomeDir(); err == nil {
		p := filepath.Join(h, ".local", "bin", "uv")
		if _, err := os.Stat(p); err == nil {
			return p, nil
		}
	}
	return "", errors.New("uv not found (install it: curl -LsSf https://astral.sh/uv/install.sh | sh)")
}

// igTranscribe runs faster-whisper large-v3 over the voice notes.
func igTranscribe(files []string, lang string) (map[string]igTranscript, error) {
	return runWhisper(files, lang, "")
}

// runWhisper runs faster-whisper (int8, CPU; model "" means large-v3) over the
// files in one process, so the model loads once. It runs per user through uv,
// with no machine-wide install. `video transcript` shares it.
func runWhisper(files []string, lang, model string) (map[string]igTranscript, error) {
	uv, err := uvPath()
	if err != nil {
		return nil, err
	}
	helper, err := os.CreateTemp("", "homelab-transcribe-*.py")
	if err != nil {
		return nil, err
	}
	defer os.Remove(helper.Name())
	if _, err := helper.WriteString(messageTranscribePy); err != nil {
		helper.Close()
		return nil, err
	}
	helper.Close()

	args := []string{"run", "--quiet", "--no-project", "--python", "3.12"}
	for _, d := range igWhisperDeps {
		args = append(args, "--with", d)
	}
	args = append(args, "--", "python", "-I", helper.Name())
	if lang != "" {
		args = append(args, "--lang", lang)
	}
	if model != "" {
		args = append(args, "--model", model)
	}
	args = append(args, files...)
	cmd := exec.Command(uv, args...)
	cmd.Stderr = os.Stderr
	cmd.Env = append(os.Environ(), "HF_HUB_DISABLE_TELEMETRY=1")
	out, runErr := cmd.Output()
	got, perr := parseTranscriberOutput(strings.NewReader(string(out)))
	if perr != nil {
		return got, perr
	}
	if runErr != nil && len(got) == 0 {
		return nil, fmt.Errorf("transcriber failed: %w", runErr)
	}
	return got, nil
}

// messageReadInstagram is `message read --via instagram`.
func messageReadInstagram(o messageOpts) error {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		return errors.New("ffmpeg not found; the transcriber needs it to decode voice notes")
	}
	dir := igThreadDir(igDataDir(), o.to)
	if err := igEnsureDir(dir); err != nil {
		return err
	}
	transcripts := igLoadTranscripts(dir)
	photos := igLoadPhotos(dir)

	key := igThreadKeyArg(o.to)
	if key == "" {
		var saved igThread
		if b, err := os.ReadFile(filepath.Join(dir, "thread.json")); err == nil && json.Unmarshal(b, &saved) == nil {
			key = saved.Key
		}
	}

	out, err := os.MkdirTemp("", "homelab-ig-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(out)
	cached := make([]string, 0, len(transcripts))
	for fbid := range transcripts {
		cached = append(cached, fbid)
	}
	sort.Strings(cached)
	cachedPhotos := make([]string, 0, len(photos))
	for id := range photos {
		cachedPhotos = append(cachedPhotos, id)
	}
	sort.Strings(cachedPhotos)
	extra := map[string]string{
		"HOMELAB_IG_OUT":           out,
		"HOMELAB_IG_CACHED":        strings.Join(cached, ","),
		"HOMELAB_IG_THREAD_KEY":    key,
		"HOMELAB_IG_PHOTOS_CACHED": strings.Join(cachedPhotos, ","),
	}
	if err := runMessageScript(instagramScript(), o, "read", o.to, extra); err != nil {
		return fmt.Errorf("instagram read failed: %w", err)
	}

	b, err := os.ReadFile(filepath.Join(out, "result.json"))
	if err != nil {
		return fmt.Errorf("instagram read wrote no result: %w", err)
	}
	var res igResult
	if err := json.Unmarshal(b, &res); err != nil {
		return fmt.Errorf("instagram read result: %w", err)
	}
	if tj, err := json.Marshal(res.Thread); err == nil {
		_ = os.WriteFile(filepath.Join(dir, "thread.json"), tj, 0o600)
	}

	newPhotos, cachedPhotosUsed := 0, 0
	for _, m := range res.Messages {
		for _, p := range m.Photos {
			if p.File == "" {
				if photos[p.Fbid] != "" {
					cachedPhotosUsed++
				}
				continue
			}
			dst, err := igSavePhoto(out, dir, p.File)
			if err != nil {
				return err
			}
			photos[p.Fbid] = dst
			newPhotos++
		}
	}
	if len(res.UnparsedPhotos) > 0 {
		raw, err := json.MarshalIndent(res.UnparsedPhotos, "", "  ")
		if err == nil {
			unparsed := filepath.Join(dir, "photo-unparsed.json")
			if os.WriteFile(unparsed, raw, 0o600) == nil {
				fmt.Fprintf(os.Stderr, "homelab message: %d image message(s) had no image URL the parser knows; their content is in %s\n", len(res.UnparsedPhotos), unparsed)
			}
		}
	}
	if res.PhotoStop != "" {
		fmt.Fprintf(os.Stderr, "homelab message: photo fetches stopped: %s\n", res.PhotoStop)
	}

	var files []string
	byFile := map[string]string{}
	var audioMs int64
	for _, m := range res.Messages {
		for _, a := range m.Audio {
			if transcripts[a.Fbid] != "" {
				continue
			}
			src := filepath.Join(out, a.Fbid+".mp4")
			if _, err := os.Stat(src); err != nil {
				continue
			}
			dst, err := igSaveAudio(src, dir, a.Fbid)
			if err != nil {
				return err
			}
			files = append(files, dst)
			byFile[dst] = a.Fbid
			audioMs += a.DurationMs
		}
	}

	failed := map[string]string{}
	if len(files) > 0 {
		fmt.Fprintf(os.Stderr, "homelab message: transcribing %d voice note(s), %s of audio, with Whisper large-v3 on this machine (about a minute per minute of audio; the first run also downloads the 3 GB model)\n", len(files), igFmtDuration(audioMs))
		got, err := igTranscribe(files, o.lang)
		if err != nil {
			return err
		}
		for _, f := range files {
			fbid := byFile[f]
			t, ok := got[f]
			switch {
			case !ok:
				failed[fbid] = "no output from the transcriber"
			case t.Error != "":
				failed[fbid] = t.Error
			default:
				if err := igWriteTranscript(dir, fbid, t); err != nil {
					return err
				}
				transcripts[fbid] = t.Text()
			}
		}
	}

	fmt.Print(formatIGRead(res, transcripts, failed, photos, time.Local))
	fmt.Fprintf(os.Stderr, "homelab message: %d new transcript(s), %d from cache; %d new photo(s) (%d fetched outside the page), %d from cache; files in %s\n", len(files)-len(failed), countCachedUsed(res, files, transcripts), newPhotos, res.PhotoFetches, cachedPhotosUsed, dir)
	return nil
}

func countCachedUsed(res igResult, fresh []string, transcripts map[string]string) int {
	freshSet := map[string]bool{}
	for _, f := range fresh {
		freshSet[strings.TrimSuffix(filepath.Base(f), ".m4a")] = true
	}
	n := 0
	for _, m := range res.Messages {
		for _, a := range m.Audio {
			if transcripts[a.Fbid] != "" && !freshSet[a.Fbid] {
				n++
			}
		}
	}
	return n
}
