package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// A routine run must write nothing to disk, so the SD card on rpi-sofia
// sees a write only when the state changes.

func quietDirs(t *testing.T) (disk, ram string) {
	t.Helper()
	d := t.TempDir()
	return filepath.Join(d, "volume", "powercheck-state.json"), filepath.Join(d, "tmp")
}

func diskWrites(t *testing.T, path string, f func()) bool {
	t.Helper()
	before, _ := os.Stat(path)
	if before != nil {
		old := before.ModTime().Add(-time.Hour)
		if err := os.Chtimes(path, old, old); err != nil {
			t.Fatal(err)
		}
		before, _ = os.Stat(path)
	}
	f()
	after, _ := os.Stat(path)
	return before == nil && after != nil || before != nil && !after.ModTime().Equal(before.ModTime())
}

func TestStateMarkRefreshStaysInRAM(t *testing.T) {
	disk, ram := quietDirs(t)
	os.MkdirAll(filepath.Dir(disk), 0o700)
	store := newQuietStore(disk, ram)
	st := watchdogState{MainsOnlineSince: 100}
	st.Boot.BootID, st.Boot.LCMarkBootID, st.Boot.LCMark, st.Boot.LCMarkAt = "b1", "b1", 10, 1000

	if !diskWrites(t, disk, func() { saveState(store, st) }) {
		t.Fatal("first save must reach disk")
	}
	st.Boot.LCMark, st.Boot.LCMarkAt, st.Boot.LCChecked = 11, 2800, 11
	if diskWrites(t, disk, func() { saveState(store, st) }) {
		t.Fatal("a mark refresh alone wrote the disk")
	}
	if got := loadState(store); got.Boot.LCMarkAt != 2800 {
		t.Fatalf("the next run must see the refreshed mark from RAM, got %d", got.Boot.LCMarkAt)
	}
	st.Boot.BootID, st.Boot.LCMarkBootID = "b2", "b2"
	if !diskWrites(t, disk, func() { saveState(store, st) }) {
		t.Fatal("a new host boot must reach disk")
	}
	st.Boot.Window = &bootWindow{OpenedAt: 3000, Reason: "power"}
	if !diskWrites(t, disk, func() { saveState(store, st) }) {
		t.Fatal("an opened boot window must reach disk before any heal")
	}
}

func TestStateSurvivesReboot(t *testing.T) {
	disk, ram := quietDirs(t)
	os.MkdirAll(filepath.Dir(disk), 0o700)
	saveState(newQuietStore(disk, ram), watchdogState{LastPowerOnAttempt: 42})
	os.RemoveAll(ram) // tmpfs is empty after a reboot
	if got := loadState(newQuietStore(disk, ram)); got.LastPowerOnAttempt != 42 {
		t.Fatalf("state lost across a reboot: %+v", got)
	}
}

func TestHandEditedDiskStateWins(t *testing.T) {
	disk, ram := quietDirs(t)
	os.MkdirAll(filepath.Dir(disk), 0o700)
	store := newQuietStore(disk, ram)
	saveState(store, watchdogState{LastPowerOnAttempt: 1})
	later := time.Now().Add(time.Minute)
	os.WriteFile(disk, []byte(`{"last_power_on_attempt": 7}`), 0o600)
	os.Chtimes(disk, later, later)
	if got := loadState(store); got.LastPowerOnAttempt != 7 {
		t.Fatalf("hand edit ignored: %+v", got)
	}
}

func TestUnchangedIssueQueueStaysInRAM(t *testing.T) {
	d := t.TempDir()
	store := newQuietStore(filepath.Join(d, "boot-issues.json"), filepath.Join(d, "tmp"))
	q := loadIssueQueue(store)
	saveIssueQueue(store, q)
	if diskWrites(t, store.disk, func() { saveIssueQueue(store, loadIssueQueue(store)) }) {
		t.Fatal("an unchanged issue queue wrote the disk")
	}
}
