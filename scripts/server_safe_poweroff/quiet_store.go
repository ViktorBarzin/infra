package main

import (
	"bytes"
	"os"
	"path/filepath"
)

// quietStore keeps a watchdog file so a routine run writes nothing to the NAS
// disks, which then can hibernate (docs/runbooks/synology-storage.md, "Disk
// hibernation"). Every save goes to a copy in RAM (tmpfs); the disk copy is
// written only when the file's key, the part that must survive a NAS reboot,
// differs from the key last written to disk. A load takes the RAM copy unless
// the disk copy is newer, which is a hand edit or the first run after a boot.
type quietStore struct {
	disk  string // the file on the NAS volume
	cache string // its RAM copy; cache + ".key" holds the key last written to disk
}

// newQuietStore with no cacheDir keeps only the disk copy, as in tests.
func newQuietStore(disk, cacheDir string) quietStore {
	if cacheDir == "" {
		return quietStore{disk: disk}
	}
	return quietStore{disk: disk, cache: filepath.Join(cacheDir, filepath.Base(disk))}
}

func (s quietStore) load() ([]byte, error) {
	if s.cache == "" {
		return os.ReadFile(s.disk)
	}
	if c, err := os.Stat(s.cache); err == nil {
		if d, err := os.Stat(s.disk); err != nil || !d.ModTime().After(c.ModTime()) {
			if b, err := os.ReadFile(s.cache); err == nil {
				return b, nil
			}
		}
	}
	return os.ReadFile(s.disk)
}

// save writes b to RAM, and to disk when key changed. A failed RAM write is
// not an error: the disk copy is then written, so nothing is lost.
func (s quietStore) save(b, key []byte) error {
	if s.cache == "" {
		return writeAtomic(s.disk, b)
	}
	ramOK := os.MkdirAll(filepath.Dir(s.cache), 0o700) == nil && writeAtomic(s.cache, b) == nil
	if old, err := os.ReadFile(s.cache + ".key"); ramOK && err == nil && bytes.Equal(old, key) {
		return nil
	}
	if err := writeAtomic(s.disk, b); err != nil {
		return err
	}
	if ramOK {
		_ = writeAtomic(s.cache+".key", key)
	}
	return nil
}

func writeAtomic(path string, b []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path) // atomic replace
}
