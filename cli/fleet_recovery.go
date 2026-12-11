package main

import (
	"crypto/rand"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

// A Box's Recovery key is the passphrase a person types on site when the
// TPM refuses to unlock the root disk (docs/architecture/ha-fleet.md,
// "Recovery key"). Vault keeps one per Service tag the Site has had, at
// secret/ha-fleet/_recovery/<slug>, outside the secret/ha-fleet/<slug> that
// every apply of stacks/ha-fleet rewrites. Every path that arms a box makes
// the key when there is none and sends it to the boot server next to the
// bundle; nothing ever replaces a stored key.

const (
	fleetRecoveryPrefix = fleetVaultPrefix + "_recovery/"
	// systemd-cryptenroll's modhex alphabet: digit n is fleetModhex[n].
	fleetModhex = "cbdefghijklnrtuv"
)

var fleetRecoveryKeyRe = regexp.MustCompile(`^[cbdefghijklnrtuv]{8}(-[cbdefghijklnrtuv]{8}){7}$`)

// newFleetRecoveryKey makes a key in systemd-cryptenroll's recovery key
// format: 32 random bytes as 64 modhex letters, in 8 groups of 8 joined by
// dashes.
func newFleetRecoveryKey() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("reading random bytes for a recovery key: %w", err)
	}
	var b strings.Builder
	for i, c := range raw {
		if i > 0 && i%4 == 0 {
			b.WriteByte('-')
		}
		b.WriteByte(fleetModhex[c>>4])
		b.WriteByte(fleetModhex[c&0x0f])
	}
	return b.String(), nil
}

// fleetRecoveryKey returns the Recovery key of the box with Service tag
// serial at site slug. When Vault holds none for that tag, it makes one and
// writes the whole map back with a check-and-set write. It writes nothing to
// stdout or stderr, and no error holds a key.
func (e fleetEnv) fleetRecoveryKey(slug, serial string) (string, error) {
	path := fleetRecoveryPrefix + slug
	keys, ver, err := e.kv.Get(path)
	switch {
	case errors.Is(err, errFleetNotFound):
		keys = map[string]string{}
	case err != nil:
		return "", fmt.Errorf("reading %s: %w", path, err)
	}
	if key, ok := keys[serial]; ok {
		if !fleetRecoveryKeyRe.MatchString(key) {
			return "", fmt.Errorf("%s holds a recovery key for %s that is not 8 dash-joined groups of 8 modhex letters; a box may already use it, so fix it in Vault by hand", path, serial)
		}
		return key, nil
	}
	key, err := newFleetRecoveryKey()
	if err != nil {
		return "", err
	}
	keys[serial] = key
	if err := e.kv.PutCAS(path, keys, ver); err != nil {
		if strings.Contains(err.Error(), "check-and-set") {
			return "", fmt.Errorf("%s changed while this ran (another fleet command?); run the same command again: %w", path, err)
		}
		return "", fmt.Errorf("writing %s: %w", path, err)
	}
	return key, nil
}

// destroyFleetRecoveryKeys deletes every version of a site's Recovery keys
// and reports whether there were any.
func (e fleetEnv) destroyFleetRecoveryKeys(slug string) (bool, error) {
	path := fleetRecoveryPrefix + slug
	_, ver, err := e.kv.Get(path)
	switch {
	case errors.Is(err, errFleetNotFound) && ver == 0:
		return false, nil
	case err != nil && !errors.Is(err, errFleetNotFound):
		return false, fmt.Errorf("reading %s: %w", path, err)
	}
	if err := e.kv.Destroy(path); err != nil {
		return false, fmt.Errorf("destroying %s: %w", path, err)
	}
	return true, nil
}
