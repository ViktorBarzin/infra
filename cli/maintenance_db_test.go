package main

import (
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Tests for the database finder (move.db-detect). Every password here is a
// fake value.

func mtDBSource(c corev1.Container, vols []corev1.Volume, secrets ...corev1.Secret) mtSource {
	src := mtSource{
		App:        mtApp{Namespace: "app", Deployment: "app"},
		Secrets:    map[string]corev1.Secret{},
		ConfigMaps: map[string]corev1.ConfigMap{},
		DBSecrets:  map[string]string{},
	}
	src.Deployment = appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "app", Namespace: "app"}}
	src.Deployment.Spec.Template.Spec.Containers = []corev1.Container{c}
	src.Deployment.Spec.Template.Spec.Volumes = vols
	for _, s := range secrets {
		src.Secrets[s.Name] = s
	}
	return src
}

func mtSecretOf(name string, kv ...string) corev1.Secret {
	s := corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "app"}, Data: map[string][]byte{}}
	for i := 0; i+1 < len(kv); i += 2 {
		s.Data[kv[i]] = []byte(kv[i+1])
	}
	return s
}

func mtEnvLit(k, v string) corev1.EnvVar { return corev1.EnvVar{Name: k, Value: v} }
func mtSecretKeyEnv(k, secret, key string) corev1.EnvVar {
	return corev1.EnvVar{Name: k, ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
		LocalObjectReference: corev1.LocalObjectReference{Name: secret}, Key: key}}}
}

func mtOneDB(t *testing.T, src mtSource) mtDatabase {
	t.Helper()
	dbs, problems := mtFindDatabases(src)
	if len(problems) != 0 || len(dbs) != 1 {
		t.Fatalf("move.db-detect: dbs %+v problems %v", dbs, problems)
	}
	return dbs[0]
}

func TestMaintenance_moveDBDetect_urlShapes(t *testing.T) {
	cases := []struct{ name, url, wantName, wantOwner string }{
		{"postgres", "postgres://shop:fake-password@pg-cluster-rw.dbaas.svc.cluster.local:5432/shop", "shop", "shop"},
		{"postgresql", "postgresql://shop:fake-password@postgresql.dbaas:5432/shop?sslmode=disable", "shop", "shop"},
		{"asyncpg driver", "postgresql+asyncpg://trading:fake-password@pg-cluster-rw.dbaas.svc.cluster.local:5432/trading", "trading", "trading"},
		{"psycopg driver", "postgresql+psycopg2://a_b:fake-password@postgresql.dbaas.svc/a_b", "a_b", "a_b"},
		{"no database name", "postgres://learning:fake-password@postgresql.dbaas.svc.cluster.local:5432", "learning", "learning"},
		{"pgbouncer of authentik", "postgres://authentik:fake-password@pgbouncer.authentik:6432/authentik", "authentik", "authentik"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			src := mtDBSource(corev1.Container{Name: "app", Env: []corev1.EnvVar{mtSecretKeyEnv("DATABASE_URL", "db", "url")}}, nil, mtSecretOf("db", "url", c.url))
			db := mtOneDB(t, src)
			if db.Name != c.wantName || db.Owner != c.wantOwner || db.Secret != "db" || db.Key != "url" || !db.KeyHoldsURL {
				t.Fatalf("move.db-detect: %s gave %+v", c.url, db)
			}
		})
	}
}

func TestMaintenance_moveDBDetect_otherHostsAreNotTheSharedPostgres(t *testing.T) {
	src := mtDBSource(corev1.Container{Name: "app", Env: []corev1.EnvVar{
		mtEnvLit("A", "postgres://u@immich-postgres.immich:5432/immich"),
		mtEnvLit("B", "postgresql://u@db.example.com/x"),
	}}, nil)
	if dbs, problems := mtFindDatabases(src); len(dbs) != 0 || len(problems) != 0 {
		t.Fatalf("move.db-detect: %+v %v", dbs, problems)
	}
}

func TestMaintenance_moveDBDetect_splitValues(t *testing.T) {
	cases := []struct {
		name string
		env  []corev1.EnvVar
		want mtDatabase
	}{
		{"DB_ with a secretKeyRef password", []corev1.EnvVar{
			mtEnvLit("DB_HOST", "postgresql.dbaas"), mtEnvLit("DB_PORT", "5432"), mtEnvLit("DB_NAME", "netbox"), mtEnvLit("DB_USER", "netbox"),
			mtSecretKeyEnv("DB_PASSWORD", "db", "password"),
		}, mtDatabase{Name: "netbox", Owner: "netbox", Secret: "db", Key: "password"}},
		{"DATABASE_ with USERNAME", []corev1.EnvVar{
			mtEnvLit("DATABASE_HOST", "pg-cluster-rw.dbaas.svc.cluster.local"), mtEnvLit("DATABASE_NAME", "dawarich"), mtEnvLit("DATABASE_USERNAME", "dawarich"),
			mtSecretKeyEnv("DATABASE_PASSWORD", "db", "pw"),
		}, mtDatabase{Name: "dawarich", Owner: "dawarich", Secret: "db", Key: "pw"}},
		{"lower-case listmonk keys", []corev1.EnvVar{
			mtEnvLit("LISTMONK_db__host", "pg-cluster-rw.dbaas.svc.cluster.local"), mtEnvLit("LISTMONK_db__database", "listmonk"), mtEnvLit("LISTMONK_db__user", "listmonk"),
			mtSecretKeyEnv("LISTMONK_db__password", "db", "password"),
		}, mtDatabase{Name: "listmonk", Owner: "listmonk", Secret: "db", Key: "password"}},
		{"libpq PG names", []corev1.EnvVar{
			mtEnvLit("PGHOST", "postgresql.dbaas.svc.cluster.local"), mtEnvLit("PGDATABASE", "listmonk"), mtEnvLit("PGUSER", "listmonk"),
			mtSecretKeyEnv("PGPASSWORD", "db", "password"),
		}, mtDatabase{Name: "listmonk", Owner: "listmonk", Secret: "db", Key: "password"}},
		{"host with a port", []corev1.EnvVar{
			mtEnvLit("DB_HOST", "postgresql.dbaas:5432"), mtEnvLit("DB_NAME", "x"), mtEnvLit("DB_USER", "x"), mtSecretKeyEnv("DB_PASS", "db", "p"),
		}, mtDatabase{Name: "x", Owner: "x", Secret: "db", Key: "p"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			src := mtDBSource(corev1.Container{Name: "app", Env: c.env}, nil, mtSecretOf("db", "password", "fake-password", "pw", "fake-password", "p", "fake-password"))
			if got := mtOneDB(t, src); got != c.want {
				t.Fatalf("move.db-detect: got %+v, want %+v", got, c.want)
			}
		})
	}
}

// move.db-detect: AUTHENTIK_POSTGRESQL__* comes through envFrom, and the
// password is in the same Secret.
func TestMaintenance_moveDBDetect_envFromGroup(t *testing.T) {
	s := mtSecretOf("goauthentik", "AUTHENTIK_POSTGRESQL__HOST", "pgbouncer.authentik", "AUTHENTIK_POSTGRESQL__PORT", "6432",
		"AUTHENTIK_POSTGRESQL__NAME", "authentik", "AUTHENTIK_POSTGRESQL__USER", "authentik", "AUTHENTIK_POSTGRESQL__PASSWORD", "fake-password")
	src := mtDBSource(corev1.Container{Name: "server", EnvFrom: []corev1.EnvFromSource{{SecretRef: &corev1.SecretEnvSource{LocalObjectReference: corev1.LocalObjectReference{Name: "goauthentik"}}}}}, nil, s)
	want := mtDatabase{Name: "authentik", Owner: "authentik", Secret: "goauthentik", Key: "AUTHENTIK_POSTGRESQL__PASSWORD"}
	if got := mtOneDB(t, src); got != want {
		t.Fatalf("move.db-detect: got %+v", got)
	}
}

// move.db-detect: a second host with no name or user of its own, as
// Authentik's AUTHENTIK_POSTGRESQL__DIRECT__HOST, is another endpoint of the
// database the container already names. It stays a problem when the
// container names no other database, or more than one.
func TestMaintenance_moveDBDetect_secondEndpoint(t *testing.T) {
	s := mtSecretOf("goauthentik", "AUTHENTIK_POSTGRESQL__HOST", "pgbouncer.authentik", "AUTHENTIK_POSTGRESQL__PORT", "6432",
		"AUTHENTIK_POSTGRESQL__NAME", "authentik", "AUTHENTIK_POSTGRESQL__USER", "authentik", "AUTHENTIK_POSTGRESQL__PASSWORD", "fake-password")
	direct := []corev1.EnvVar{mtEnvLit("AUTHENTIK_POSTGRESQL__DIRECT__HOST", "pg-cluster-rw.dbaas.svc.cluster.local"), mtEnvLit("AUTHENTIK_POSTGRESQL__DIRECT__PORT", "5432")}
	src := mtDBSource(corev1.Container{Name: "server", Env: direct,
		EnvFrom: []corev1.EnvFromSource{{SecretRef: &corev1.SecretEnvSource{LocalObjectReference: corev1.LocalObjectReference{Name: "goauthentik"}}}}}, nil, s)
	want := mtDatabase{Name: "authentik", Owner: "authentik", Secret: "goauthentik", Key: "AUTHENTIK_POSTGRESQL__PASSWORD"}
	if got := mtOneDB(t, src); got != want {
		t.Fatalf("move.db-detect: got %+v", got)
	}
	// No other database in the container: the host alone says nothing.
	src = mtDBSource(corev1.Container{Name: "server", Env: direct}, nil)
	if dbs, problems := mtFindDatabases(src); len(dbs) != 0 || len(problems) != 1 || !strings.Contains(problems[0], "no AUTHENTIK_POSTGRESQL__DIRECT__NAME or AUTHENTIK_POSTGRESQL__DIRECT__USER value is set") {
		t.Fatalf("move.db-detect: dbs %+v problems %v", dbs, problems)
	}
	// Two other databases: which one it reaches is unknown.
	two := append([]corev1.EnvVar{
		mtEnvLit("A_URL", "postgres://a@pg-cluster-rw.dbaas:5432/a"), mtSecretKeyEnv("A_PASSWORD", "db", "a"),
		mtEnvLit("B_URL", "postgres://b@pg-cluster-rw.dbaas:5432/b"), mtSecretKeyEnv("B_PASSWORD", "db", "b"),
	}, direct...)
	src = mtDBSource(corev1.Container{Name: "server", Env: two}, nil, mtSecretOf("db", "a", "fake-password", "b", "fake-password"))
	if _, problems := mtFindDatabases(src); len(problems) != 1 || !strings.Contains(problems[0], "AUTHENTIK_POSTGRESQL__DIRECT__HOST") {
		t.Fatalf("move.db-detect: problems %v", problems)
	}
}

// move.db-detect: a URL with no password and a *_PASSWORD_FILE on an
// items-mapped Secret volume, as alexa-assistant, tatkovagradina and six
// other apps do.
func TestMaintenance_moveDBDetect_passwordFile(t *testing.T) {
	c := corev1.Container{Name: "app",
		Env: []corev1.EnvVar{
			mtEnvLit("DATABASE_URL", "postgres://wealth@pg-cluster-rw.dbaas.svc.cluster.local:5432/wealth"),
			mtEnvLit("DATABASE_PASSWORD_FILE", "/secrets/db/password"),
		},
		VolumeMounts: []corev1.VolumeMount{{Name: "db-password", MountPath: "/secrets/db"}},
	}
	vols := []corev1.Volume{{Name: "db-password", VolumeSource: corev1.VolumeSource{Secret: &corev1.SecretVolumeSource{
		SecretName: "wealth-db-creds", Items: []corev1.KeyToPath{{Key: "DB_PASSWORD", Path: "password"}}}}}}
	src := mtDBSource(c, vols, mtSecretOf("wealth-db-creds", "DB_PASSWORD", "fake-password", "OTHER", "x"))
	want := mtDatabase{Name: "wealth", Owner: "wealth", Secret: "wealth-db-creds", Key: "DB_PASSWORD"}
	if got := mtOneDB(t, src); got != want {
		t.Fatalf("move.db-detect: got %+v", got)
	}
	// Without items the file name is the key.
	vols[0].Secret.Items = nil
	src = mtDBSource(c, vols, mtSecretOf("wealth-db-creds", "password", "fake-password", "OTHER", "x"))
	if got := mtOneDB(t, src); got.Key != "password" {
		t.Fatalf("move.db-detect: got %+v", got)
	}
}

// move.db-detect: the vault-database Secret is the last source, and only
// when the pod uses it.
func TestMaintenance_moveDBDetect_vaultDatabaseLast(t *testing.T) {
	c := corev1.Container{Name: "app", Env: []corev1.EnvVar{
		mtEnvLit("DATABASE_URL", "postgres://my-app@pg-cluster-rw.dbaas:5432/my_app"),
		mtSecretKeyEnv("PGPASSWORD", "my-app-db-creds", "password"),
	}}
	src := mtDBSource(c, nil, mtSecretOf("my-app-db-creds", "password", "fake-password", "username", "my-app"))
	src.DBSecrets[mtRoleKey("my_app")] = "my-app-db-creds" // ESO role my_app, URL role my-app: "-" and "_" match
	want := mtDatabase{Name: "my_app", Owner: "my-app", Secret: "my-app-db-creds", Key: "password"}
	if got := mtOneDB(t, src); got != want {
		t.Fatalf("move.db-detect: got %+v", got)
	}
	// The pod does not use the Secret: no password source.
	src = mtDBSource(corev1.Container{Name: "app", Env: c.Env[:1]}, nil)
	src.DBSecrets[mtRoleKey("my-app")] = "my-app-db-creds"
	_, problems := mtFindDatabases(src)
	if len(problems) != 1 || !strings.Contains(problems[0], "no password for role my-app") {
		t.Fatalf("move.db-detect: problems %v", problems)
	}
}

func TestMaintenance_moveDBDetect_plainPasswordsAndMySQLStay(t *testing.T) {
	cases := []struct {
		name string
		env  []corev1.EnvVar
		want string
	}{
		{"password in a URL literal", []corev1.EnvVar{mtEnvLit("DATABASE_URL", "postgres://a:fake-password@postgresql.dbaas/a")}, "plain text"},
		{"password literal", []corev1.EnvVar{mtEnvLit("DB_HOST", "postgresql.dbaas"), mtEnvLit("DB_NAME", "a"), mtEnvLit("DB_USER", "a"), mtEnvLit("DB_PASSWORD", "fake-password")}, "env DB_PASSWORD"},
		{"mysql", []corev1.EnvVar{mtEnvLit("DB_URL", "mysql://u@mysql.dbaas.svc.cluster.local:3306/blog")}, "uses MySQL"},
		{"no role", []corev1.EnvVar{mtSecretKeyEnv("DATABASE_URL", "db", "url")}, "names no role"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			src := mtDBSource(corev1.Container{Name: "app", Env: c.env}, nil, mtSecretOf("db", "url", "postgres://pg-cluster-rw.dbaas/a"))
			_, problems := mtFindDatabases(src)
			if len(problems) == 0 || !strings.Contains(strings.Join(problems, "; "), c.want) {
				t.Fatalf("move.db-detect: problems %v, want %q", problems, c.want)
			}
			for _, p := range problems {
				if strings.Contains(p, "fake-password") {
					t.Fatalf("move.db-detect: a problem shows a password: %s", p)
				}
			}
		})
	}
}

// move.db-detect on the fixture shop: a URL with no password and the
// password file on an items-mapped Secret volume.
func TestMaintenance_moveDBDetect_fixtureShop(t *testing.T) {
	src := mtFixtureSource(t, "tatkovagradina", "tatkovagradina")
	want := mtDatabase{Name: "tatkovagradina", Owner: "tatkovagradina", Secret: "tatkovagradina-db-creds", Key: "DB_PASSWORD"}
	if got := mtOneDB(t, src); got != want {
		t.Fatalf("move.db-detect: got %+v", got)
	}
	keys, problems := mtFindBucketKeys(src)
	if len(problems) != 0 || len(keys) != 1 || keys[0].Secret != "tatkovagradina-bucket" {
		t.Fatalf("bucket keys %+v %v", keys, problems)
	}
}
