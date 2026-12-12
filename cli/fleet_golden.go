package main

import (
	"archive/tar"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"strings"
	"time"
)

// `homelab fleet golden save <file>` makes a Home Assistant backup the
// golden backup every newly provisioned Box starts from (research R12). It
// uploads golden/<sha256>.tar, then golden/current.json, to the backup store
// with the admin login, then writes secret/ha-fleet/_golden. Old tars stay,
// so a Box that is provisioning from one still finds it.
//
// A golden made on a Home Assistant that backs up to the store holds that
// Site's store login, which every Box could then read. Save cannot see that
// from outside the encrypted backup, so it warns once.

const (
	fleetGoldenPath = fleetVaultPrefix + "_golden"
	// The store's admin login reads and writes the whole bucket under /all/.
	fleetStoreAdmin = "admin"
	// The most of backup.json the check reads.
	fleetMaxBackupJSON = 1 << 20
)

// fleetGoldenSecrets is what a person types, or sends as JSON on stdin: the
// backup's encryption key and the login of the golden Home Assistant's owner.
type fleetGoldenSecrets struct {
	Key           string `json:"key"`
	OwnerUsername string `json:"owner_username"`
	OwnerPassword string `json:"owner_password"`
}

func (s fleetGoldenSecrets) check() error {
	var empty []string
	for _, f := range []struct{ name, v string }{{"key", s.Key}, {"owner_username", s.OwnerUsername}, {"owner_password", s.OwnerPassword}} {
		if f.v == "" {
			empty = append(empty, f.name)
		}
	}
	if len(empty) > 0 {
		return fmt.Errorf("empty: %s", strings.Join(empty, ", "))
	}
	return nil
}

// parseFleetGoldenSecrets reads one JSON object {"key","owner_username",
// "owner_password"}. No error echoes the input.
func parseFleetGoldenSecrets(r io.Reader) (fleetGoldenSecrets, error) {
	var s fleetGoldenSecrets
	dec := json.NewDecoder(io.LimitReader(r, 64<<10))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&s); err != nil {
		return s, fmt.Errorf(`stdin must be one JSON object {"key","owner_username","owner_password"}`)
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return s, fmt.Errorf("stdin holds more than one JSON object")
	}
	if err := s.check(); err != nil {
		return s, fmt.Errorf("stdin: %w", err)
	}
	return s, nil
}

// askFleetGoldenSecrets asks on the terminal. The key and the owner password
// are asked twice with no echo, and a mismatch is refused, so a typo never
// reaches the store. ask's second argument turns echo off.
func askFleetGoldenSecrets(ask func(prompt string, secret bool) (string, error)) (fleetGoldenSecrets, error) {
	var s fleetGoldenSecrets
	twice := func(what string) (string, error) {
		v, err := ask(what+": ", true)
		if err != nil {
			return "", err
		}
		again, err := ask(what+" again: ", true)
		if err != nil {
			return "", err
		}
		if v != again {
			return "", fmt.Errorf("the two %ss differ; nothing saved", strings.ToLower(what))
		}
		return v, nil
	}
	var err error
	if s.Key, err = twice("Backup key"); err != nil {
		return s, err
	}
	if s.OwnerUsername, err = ask("Owner username: ", false); err != nil {
		return s, err
	}
	if s.OwnerPassword, err = twice("Owner password"); err != nil {
		return s, err
	}
	return s, s.check()
}

// parseFleetGoldenSaveArgs reads `fleet golden save <file>`: one file and no
// flags, so no secret goes in argv.
func parseFleetGoldenSaveArgs(args []string) (string, error) {
	for _, a := range args {
		if strings.HasPrefix(a, "-") {
			name, _, _ := flagToken(a)
			return "", fmt.Errorf("unknown flag --%s; fleet golden save takes only a file, and reads the key and owner login on the terminal or stdin", name)
		}
	}
	if len(args) != 1 {
		return "", fmt.Errorf("usage: homelab fleet golden save <file>")
	}
	return args[0], nil
}

// fleetGoldenMeta is what save reads from backup.json.
type fleetGoldenMeta struct {
	MadeAt string // UTC RFC3339
}

// readFleetGoldenMeta reads backup.json from a Home Assistant backup tar.
// made_at is the Supervisor's request date when present, else date (HA
// backup/util.py read_backup).
func readFleetGoldenMeta(f io.Reader) (fleetGoldenMeta, error) {
	notBackup := errors.New("not a Home Assistant backup: no backup.json")
	tr := tar.NewReader(f)
	for {
		h, err := tr.Next()
		if err != nil {
			return fleetGoldenMeta{}, notBackup
		}
		if path.Clean(h.Name) != "backup.json" || h.Typeflag != tar.TypeReg {
			continue
		}
		raw, err := io.ReadAll(io.LimitReader(tr, fleetMaxBackupJSON+1))
		if err != nil || len(raw) > fleetMaxBackupJSON {
			return fleetGoldenMeta{}, fmt.Errorf("not a Home Assistant backup: backup.json is unreadable or over 1 MiB")
		}
		var meta struct {
			Date  string         `json:"date"`
			Extra map[string]any `json:"extra"`
		}
		if err := json.Unmarshal(raw, &meta); err != nil {
			return fleetGoldenMeta{}, fmt.Errorf("not a Home Assistant backup: backup.json is not JSON")
		}
		date := meta.Date
		if d, ok := meta.Extra["supervisor.backup_request_date"].(string); ok {
			date = d
		}
		t, err := time.Parse(time.RFC3339, date)
		if err != nil {
			return fleetGoldenMeta{}, fmt.Errorf("not a Home Assistant backup: backup.json has no readable date")
		}
		return fleetGoldenMeta{MadeAt: t.UTC().Format(time.RFC3339)}, nil
	}
}

// fleetGoldenCurrent is golden/current.json; Boxes and the fleet manager read it.
type fleetGoldenCurrent struct {
	SHA256        string `json:"sha256"`
	Key           string `json:"key"`
	OwnerUsername string `json:"owner_username"`
	OwnerPassword string `json:"owner_password"`
	MadeAt        string `json:"made_at"`
	SavedAt       string `json:"saved_at"`
	SavedBy       string `json:"saved_by"`
}

// fleetDAV sends one WebDAV request to the store with the admin login and
// fails on a status outside ok. p is a path on the store, already escaped.
// Errors name the method and path, never the login.
func fleetDAV(client *http.Client, method, base, p, pw string, body io.Reader, size int64, ok ...int) error {
	req, err := http.NewRequest(method, base+p, body)
	if err != nil {
		return err
	}
	if body != nil {
		req.ContentLength = size
	}
	req.SetBasicAuth(fleetStoreAdmin, pw)
	req.Header.Set("User-Agent", homelabUserAgent())
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("%s %s on the store: %w", method, p, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
	for _, c := range ok {
		if resp.StatusCode == c {
			return nil
		}
	}
	return fmt.Errorf("%s %s on the store: HTTP %d", method, p, resp.StatusCode)
}

func fleetGoldenSave(e fleetEnv, file string, sec fleetGoldenSecrets, savedBy string) error {
	if err := sec.check(); err != nil {
		return err
	}
	f, err := os.Open(file)
	if err != nil {
		return err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return err
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("%s is not a file", file)
	}
	meta, err := readFleetGoldenMeta(f)
	if err != nil {
		return err
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	sha := hex.EncodeToString(h.Sum(nil))
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return err
	}

	store, err := readFleetStore(e.kv)
	if err != nil {
		return err
	}
	var missing []string
	need := fleetNeed(&missing)
	rawURL, pw := need(store, fleetBackupsPath, "url"), need(store, fleetBackupsPath, "admin_password")
	if len(missing) > 0 {
		return fmt.Errorf("missing or empty in Vault: %s", strings.Join(missing, ", "))
	}
	base, err := fleetStoreURL(rawURL)
	if err != nil {
		return err
	}
	_, gver, err := e.kv.Get(fleetGoldenPath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s: %w", fleetGoldenPath, err)
	}

	e.logf("warning: the golden backup must not hold a backup location for the fleet store; make it on a Home Assistant without one, or remove it first")
	// A PUT under a missing folder answers 409; the folder may exist (405).
	if err := fleetDAV(e.client, "MKCOL", base, "/all/golden/", pw, nil, 0, http.StatusCreated, http.StatusMethodNotAllowed); err != nil {
		return err
	}
	e.logf("uploading %s (%d bytes) as golden/%s.tar", file, fi.Size(), sha)
	created := []int{http.StatusOK, http.StatusCreated, http.StatusNoContent}
	if err := fleetDAV(e.client, http.MethodPut, base, "/all/golden/"+sha+".tar", pw, f, fi.Size(), created...); err != nil {
		return err
	}
	savedAt := e.now().UTC().Format(time.RFC3339)
	cur, err := json.Marshal(fleetGoldenCurrent{
		SHA256: sha, Key: sec.Key, OwnerUsername: sec.OwnerUsername, OwnerPassword: sec.OwnerPassword,
		MadeAt: meta.MadeAt, SavedAt: savedAt, SavedBy: savedBy,
	})
	if err != nil {
		return err
	}
	if err := fleetDAV(e.client, http.MethodPut, base, "/all/golden/current.json", pw, bytes.NewReader(cur), int64(len(cur)), created...); err != nil {
		return fmt.Errorf("%w; golden/%s.tar is stored, but the current golden backup is unchanged", err, sha)
	}
	vault := map[string]string{
		"sha256": sha, "key": sec.Key, "owner_username": sec.OwnerUsername, "owner_password": sec.OwnerPassword,
		"saved_at": savedAt, "saved_by": savedBy,
	}
	if err := e.kv.PutCAS(fleetGoldenPath, vault, gver); err != nil {
		return fmt.Errorf("the store has the new golden backup, but writing %s failed; run the same command again: %w", fleetGoldenPath, err)
	}
	e.logf("golden backup %s saved", sha)
	return json.NewEncoder(e.stdout).Encode(struct {
		SHA256    string `json:"sha256"`
		SizeBytes int64  `json:"size_bytes"`
		SavedAt   string `json:"saved_at"`
	}{sha, fi.Size(), savedAt})
}
