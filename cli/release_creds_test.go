package main

import (
	"strings"
	"testing"
)

// The TV app's crash-report DSN rides along in the release credential, and a
// build made on the devvm carries it as android.yml does with its secret.

const credsJSON = `{"data":{"data":{"ghcr_username":"u","ghcr_token":"g","woodpecker_token":"w"%s}}}`

func TestReleaseCredsReadTheAndroidSentryDSN(t *testing.T) {
	c, err := parseReleaseCreds("secret/ci/tv-release",
		[]byte(strings.Replace(credsJSON, "%s", `,"android_sentry_dsn":"https://k@tv.example/_t/x/74"`, 1)))
	if err != nil {
		t.Fatal(err)
	}
	if c.AndroidSentryDSN != "https://k@tv.example/_t/x/74" {
		t.Errorf("AndroidSentryDSN = %q", c.AndroidSentryDSN)
	}
}

func TestReleaseCredsWithoutTheDSNStillRelease(t *testing.T) {
	c, err := parseReleaseCreds("secret/ci/tv-release", []byte(strings.Replace(credsJSON, "%s", "", 1)))
	if err != nil {
		t.Fatalf("a missing android_sentry_dsn must not stop the release: %v", err)
	}
	if c.AndroidSentryDSN != "" {
		t.Errorf("AndroidSentryDSN = %q, want empty", c.AndroidSentryDSN)
	}
}

func TestReleaseCredsStillNeedTheTokens(t *testing.T) {
	_, err := parseReleaseCreds("secret/ci/tv-release", []byte(`{"data":{"data":{"ghcr_username":"u"}}}`))
	if err == nil || !strings.Contains(err.Error(), "woodpecker_token") {
		t.Errorf("err = %v, want one naming the missing tokens", err)
	}
}

func TestTVBuildEnvPassesTheDSNByName(t *testing.T) {
	env := tvBuildEnv(releaseCreds{AndroidSentryDSN: "https://k@tv.example/_t/x/74"})
	if !contains(env, "SENTRY_DSN=https://k@tv.example/_t/x/74") {
		t.Errorf("env = %v, want SENTRY_DSN set", env)
	}
	for _, want := range []string{"BUILD_APK_LOCKED=", "BUILD_LOCK="} {
		if !contains(env, want) {
			t.Errorf("env = %v, want %s", env, want)
		}
	}
}

func TestTVBuildEnvBlanksAnInheritedDSNWhenVaultHasNone(t *testing.T) {
	// A SENTRY_DSN left in the caller's shell belongs to some other project.
	if env := tvBuildEnv(releaseCreds{}); !contains(env, "SENTRY_DSN=") {
		t.Errorf("env = %v, want SENTRY_DSN blanked", env)
	}
}

func TestCrashReportNoteNeverPrintsTheKey(t *testing.T) {
	note, ok := crashReportNote("secret/ci/tv-release", releaseCreds{AndroidSentryDSN: "https://secretkey@tv.example/_t/x/74", AndroidWriteKey: "secretwk"})
	if !ok || strings.Contains(note, "secretkey") || strings.Contains(note, "secretwk") {
		t.Errorf("note = %q (ok %v), want a present note without the key", note, ok)
	}
	if !strings.Contains(note, "project 74") || !strings.Contains(note, "android_sentry_dsn") {
		t.Errorf("note = %q, want the key name and project id", note)
	}
}

func TestCrashReportNoteWarnsWhenTheDSNIsMissing(t *testing.T) {
	note, ok := crashReportNote("secret/ci/tv-release", releaseCreds{})
	if ok || !strings.Contains(note, "no android_sentry_dsn") {
		t.Errorf("note = %q (ok %v), want a warning", note, ok)
	}
}

// A TV build starts crash reports only with a Write key as well
// (ProductEvents.config returns nothing without one), so the release passes
// both, as android.yml does.

func TestReleaseCredsReadTheAndroidWriteKey(t *testing.T) {
	c, err := parseReleaseCreds("secret/ci/tv-release",
		[]byte(strings.Replace(credsJSON, "%s", `,"android_telemetry_write_key":"wk"`, 1)))
	if err != nil {
		t.Fatal(err)
	}
	if c.AndroidWriteKey != "wk" {
		t.Errorf("AndroidWriteKey = %q", c.AndroidWriteKey)
	}
}

func TestTVBuildEnvPassesTheWriteKeyByNameAndBlanksAnInheritedOne(t *testing.T) {
	if env := tvBuildEnv(releaseCreds{AndroidWriteKey: "wk"}); !contains(env, "TELEMETRY_WRITE_KEY=wk") {
		t.Errorf("env = %v, want TELEMETRY_WRITE_KEY set", env)
	}
	if env := tvBuildEnv(releaseCreds{}); !contains(env, "TELEMETRY_WRITE_KEY=") {
		t.Errorf("env = %v, want TELEMETRY_WRITE_KEY blanked", env)
	}
}

func TestCrashReportNoteWarnsWhenTheWriteKeyIsMissing(t *testing.T) {
	note, ok := crashReportNote("secret/ci/tv-release", releaseCreds{AndroidSentryDSN: "https://k@tv.example/_t/x/74"})
	if ok || !strings.Contains(note, "no android_telemetry_write_key") || strings.Contains(note, "https://k@") {
		t.Errorf("note = %q (ok %v), want a warning naming the missing Write key", note, ok)
	}
}
