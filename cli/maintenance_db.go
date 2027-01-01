package main

import (
	"fmt"
	"net"
	"net/url"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
)

// The database finder (move.db-detect): which shared-Postgres databases a
// Deployment uses, and where the Twin finds each role's password. It reads
// Secret values in memory and never prints them.

var (
	mtPostgresURLRe    = lazyRegexp(`postgres(?:ql)?(?:\+[A-Za-z0-9_]+)?://[^\s"',]+`)
	mtMySQLNameRe      = lazyRegexp(`(?i)\bmysql\.dbaas(?:\.svc(?:\.cluster\.local)?)?\b`)
	mtSplitHostRe      = lazyRegexp(`(?i)^(.*?)HOST$`)
	mtURLVarRe         = lazyRegexp(`(?i)^(.*?)(?:URL|URI|DSN|CONNECTION_STRING|CONN_STRING)$`)
	mtGarageKeyIDRe    = lazyRegexp(`^GK[0-9a-f]{24}$`)
	mtGarageSecretRe   = lazyRegexp(`^[0-9a-f]{64}$`)
	mtDBNameSuffixes   = []string{"NAME", "DATABASE", "DB", "DBNAME"}
	mtDBUserSuffixes   = []string{"USER", "USERNAME"}
	mtDBPassSuffixes   = []string{"PASSWORD", "PASS"}
	mtDBPassFileSuffix = "PASSWORD_FILE"
)

// mtEnvVal is one environment variable as a container sees it. Secret and
// Key are set when the value comes from a Secret key; ConfigMap when it
// comes from a ConfigMap.
type mtEnvVal struct {
	Name, Value, Where   string
	Secret, Key          string
	ConfigMap            string
	FromSecret, Resolved bool
}

// mtContainerEnv is a container's effective environment: envFrom first,
// with its prefix, then env, which overrides it. Values come from the
// source's Secrets and ConfigMaps; a missing one leaves Resolved false.
func mtContainerEnv(src mtSource, c corev1.Container, kind string) []mtEnvVal {
	var order []string
	vals := map[string]mtEnvVal{}
	set := func(v mtEnvVal) {
		if _, ok := vals[v.Name]; !ok {
			order = append(order, v.Name)
		}
		vals[v.Name] = v
	}
	where := func(name string) string { return fmt.Sprintf("env %s (%s %s)", name, kind, c.Name) }
	for _, ef := range c.EnvFrom {
		switch {
		case ef.SecretRef != nil:
			s := src.Secrets[ef.SecretRef.Name]
			for _, k := range sortedKeys(s.Data) {
				n := ef.Prefix + k
				set(mtEnvVal{Name: n, Value: string(s.Data[k]), Where: where(n), Secret: s.Name, Key: k, FromSecret: true, Resolved: true})
			}
		case ef.ConfigMapRef != nil:
			cm := src.ConfigMaps[ef.ConfigMapRef.Name]
			for _, k := range sortedKeys(cm.Data) {
				n := ef.Prefix + k
				set(mtEnvVal{Name: n, Value: cm.Data[k], Where: where(n), ConfigMap: cm.Name, Resolved: true})
			}
		}
	}
	for _, e := range c.Env {
		v := mtEnvVal{Name: e.Name, Where: where(e.Name)}
		switch {
		case e.ValueFrom == nil:
			v.Value, v.Resolved = e.Value, true
		case e.ValueFrom.SecretKeyRef != nil:
			ref := e.ValueFrom.SecretKeyRef
			v.Secret, v.Key, v.FromSecret = ref.Name, ref.Key, true
			if s, ok := src.Secrets[ref.Name]; ok {
				if b, ok := s.Data[ref.Key]; ok {
					v.Value, v.Resolved = string(b), true
				}
			}
		case e.ValueFrom.ConfigMapKeyRef != nil:
			ref := e.ValueFrom.ConfigMapKeyRef
			v.ConfigMap = ref.Name
			if cm, ok := src.ConfigMaps[ref.Name]; ok {
				if s, ok := cm.Data[ref.Key]; ok {
					v.Value, v.Resolved = s, true
				}
			}
		default:
			continue // fieldRef and resourceFieldRef name no database
		}
		set(v)
	}
	out := make([]mtEnvVal, 0, len(order))
	for _, n := range order {
		out = append(out, vals[n])
	}
	return out
}

// mtPGURL is the part of a postgres:// URL the finder needs. It is read by
// hand because a password may hold characters url.Parse refuses.
type mtPGURL struct {
	Host, User, Name string
	HasPassword      bool
}

func mtParsePostgresURL(raw string) (mtPGURL, bool) {
	_, rest, ok := strings.Cut(raw, "://")
	if !ok {
		return mtPGURL{}, false
	}
	if i := strings.IndexAny(rest, "?#"); i >= 0 {
		rest = rest[:i]
	}
	userinfo, hostpath := "", rest
	if at := strings.LastIndex(rest, "@"); at >= 0 {
		userinfo, hostpath = rest[:at], rest[at+1:]
	}
	hostport, path, _ := strings.Cut(hostpath, "/")
	host := hostport
	if h, _, err := net.SplitHostPort(hostport); err == nil {
		host = h
	}
	user, pass, _ := strings.Cut(userinfo, ":")
	if u, err := url.PathUnescape(user); err == nil {
		user = u
	}
	if n, err := url.PathUnescape(path); err == nil {
		path = n
	}
	return mtPGURL{Host: strings.ToLower(host), User: user, Name: path, HasPassword: pass != ""}, true
}

func mtIsIslandPostgres(host string) bool {
	host = strings.ToLower(host)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	return mtContainsFold(mtIslandPostgresNames, host)
}

// mtDBFinder collects databases and the reasons a Deployment cannot move.
type mtDBFinder struct {
	src      mtSource
	dbs      []mtDatabase
	problems []string
	seen     map[string]bool
	// unknown are the places that name the shared Postgres without a
	// database the finder can tell.
	unknown []string
}

func (f *mtDBFinder) problem(format string, a ...any) {
	msg := fmt.Sprintf(format, a...)
	for _, p := range f.problems {
		if p == msg {
			return
		}
	}
	f.problems = append(f.problems, msg)
}

// mtFindDatabases finds the shared-Postgres databases src uses, from URLs
// and from split host, name and user values, and where each role's
// password is. It also reports MySQL. Each problem is a reason the
// Deployment stays.
func mtFindDatabases(src mtSource) ([]mtDatabase, []string) {
	f := mtRunDBFinder(src)
	return f.dbs, f.problems
}

// mtDatabaseNames are the names of the shared-Postgres databases src
// uses, whether or not a Twin could get their passwords, and the reasons
// the finder cannot tell them all: a Secret or ConfigMap the pod needs is
// missing, or a value names the shared Postgres but no database. A Stopped
// writer needs only the names (move.stopped-writer).
func mtDatabaseNames(src mtSource) (names, unreadable []string) {
	f := mtRunDBFinder(src)
	spec := src.Deployment.Spec.Template.Spec
	for _, ref := range mtPodSecretRefs(spec) {
		if _, ok := src.Secrets[ref.Name]; !ok && !ref.Optional {
			unreadable = append(unreadable, fmt.Sprintf("Secret %s does not exist", ref.Name))
		}
	}
	for _, ref := range mtPodConfigMapRefs(spec) {
		if _, ok := src.ConfigMaps[ref.Name]; !ok && !ref.Optional {
			unreadable = append(unreadable, fmt.Sprintf("ConfigMap %s does not exist", ref.Name))
		}
	}
	return sortedKeys(f.seen), append(unreadable, f.unknown...)
}

func mtRunDBFinder(src mtSource) *mtDBFinder {
	f := &mtDBFinder{src: src, seen: map[string]bool{}}
	spec := src.Deployment.Spec.Template.Spec
	containers := []struct {
		kind string
		cs   []corev1.Container
	}{{"init container", spec.InitContainers}, {"container", spec.Containers}}
	for _, group := range containers {
		for _, c := range group.cs {
			env := mtContainerEnv(src, c, group.kind)
			byName := map[string]mtEnvVal{}
			for _, e := range env {
				byName[strings.ToLower(e.Name)] = e
			}
			named := map[string]bool{} // the databases this container names
			for _, e := range env {
				if m := mtMySQLNameRe().FindString(e.Value); m != "" {
					f.problem("uses MySQL: %s names %s, and the Island runs no MySQL", e.Where, strings.ToLower(m))
				}
				for _, raw := range mtPostgresURLRe().FindAllString(e.Value, -1) {
					if name := f.fromURL(c, byName, e, raw); name != "" {
						named[name] = true
					}
				}
			}
			var bare []struct {
				host   mtEnvVal
				prefix string
			}
			for _, e := range env {
				if m := mtSplitHostRe().FindStringSubmatch(e.Name); m != nil && mtIsIslandPostgres(strings.TrimSpace(e.Value)) {
					if name, ok := f.fromSplit(c, byName, e, m[1]); ok {
						named[name] = true
					} else {
						bare = append(bare, struct {
							host   mtEnvVal
							prefix string
						}{e, m[1]})
					}
				}
			}
			// A host with no name or user of its own is a second endpoint of
			// the one database the container names, as Authentik's
			// AUTHENTIK_POSTGRESQL__DIRECT__HOST, which takes every unset
			// value from AUTHENTIK_POSTGRESQL__*. Twins reach both endpoints
			// through the same hostAliases.
			if len(named) != 1 {
				for _, b := range bare {
					f.problem("database at %s: %s names the shared Postgres, but no %sNAME or %sUSER value is set", strings.TrimSpace(b.host.Value), b.host.Where, b.prefix, b.prefix)
				}
			}
		}
	}
	// Files: Secret and ConfigMap values the pod mounts.
	for _, name := range sortedKeys(src.Secrets) {
		s := src.Secrets[name]
		for _, k := range sortedKeys(s.Data) {
			v := string(s.Data[k])
			if m := mtMySQLNameRe().FindString(v); m != "" {
				f.problem("uses MySQL: secret %s key %s names %s, and the Island runs no MySQL", name, k, strings.ToLower(m))
			}
			for _, raw := range mtPostgresURLRe().FindAllString(v, -1) {
				u, ok := mtParsePostgresURL(raw)
				if !ok || !mtIsIslandPostgres(u.Host) {
					continue
				}
				db := mtDatabase{Name: mtDBName(u), Owner: u.User}
				if u.HasPassword {
					db.Secret, db.Key, db.KeyHoldsURL = name, k, true
				} else {
					db = f.vaultPassword(db)
				}
				f.add(db, fmt.Sprintf("secret %s key %s", name, k))
			}
		}
	}
	for _, name := range sortedKeys(src.ConfigMaps) {
		cm := src.ConfigMaps[name]
		for _, k := range sortedKeys(cm.Data) {
			v := cm.Data[k]
			if m := mtMySQLNameRe().FindString(v); m != "" {
				f.problem("uses MySQL: configmap %s key %s names %s, and the Island runs no MySQL", name, k, strings.ToLower(m))
			}
			for _, raw := range mtPostgresURLRe().FindAllString(v, -1) {
				u, ok := mtParsePostgresURL(raw)
				if !ok || !mtIsIslandPostgres(u.Host) || f.seen[mtDBName(u)] {
					continue
				}
				if u.HasPassword {
					f.seen[mtDBName(u)] = true
					f.problem("database %s: configmap %s key %s holds the password in plain text", mtDBName(u), name, k)
					continue
				}
				f.add(f.vaultPassword(mtDatabase{Name: mtDBName(u), Owner: u.User}), "configmap "+name+" key "+k)
			}
		}
	}
	sort.Slice(f.dbs, func(i, j int) bool { return f.dbs[i].Name < f.dbs[j].Name })
	return f
}

// mtDBName is the URL's database, or the role's name, as Postgres defaults.
func mtDBName(u mtPGURL) string {
	if u.Name != "" {
		return u.Name
	}
	return u.User
}

// add records a database once. A database with no Secret has no password
// source: the caller looked everywhere.
func (f *mtDBFinder) add(db mtDatabase, where string) {
	if db.Name == "" {
		db.Name = db.Owner
	}
	if db.Name == "" {
		f.unknown = append(f.unknown, where+" names the shared Postgres, but no database or role")
		return
	}
	if f.seen[db.Name] {
		return
	}
	f.seen[db.Name] = true
	if db.Owner == "" {
		f.problem("database %s: %s names no role", db.Name, where)
		return
	}
	if db.Secret == "" {
		f.problem("database %s: no password for role %s: no URL password, no matching *_PASSWORD or *_PASSWORD_FILE value, and no vault-database ExternalSecret the pod uses", db.Name, db.Owner)
		return
	}
	f.dbs = append(f.dbs, db)
}

// fromURL handles one postgres URL in an env value. It returns the
// database the URL names on the shared Postgres, or "".
func (f *mtDBFinder) fromURL(c corev1.Container, env map[string]mtEnvVal, e mtEnvVal, raw string) string {
	u, ok := mtParsePostgresURL(raw)
	if !ok || !mtIsIslandPostgres(u.Host) {
		return ""
	}
	db := mtDatabase{Name: mtDBName(u), Owner: u.User}
	if f.seen[db.Name] {
		return db.Name
	}
	if u.HasPassword {
		if !e.FromSecret {
			f.seen[db.Name] = true
			f.problem("database %s: %s holds the password in plain text", db.Name, e.Where)
			return db.Name
		}
		db.Secret, db.Key, db.KeyHoldsURL = e.Secret, e.Key, true
		f.add(db, e.Where)
		return db.Name
	}
	prefix := ""
	if m := mtURLVarRe().FindStringSubmatch(e.Name); m != nil {
		prefix = m[1]
	}
	f.withPassword(c, env, db, prefix, e.Where)
	return db.Name
}

// fromSplit handles a <P>HOST value that names the shared Postgres. It
// returns the database, and false when the group sets neither a name nor
// a user.
func (f *mtDBFinder) fromSplit(c corev1.Container, env map[string]mtEnvVal, hostVar mtEnvVal, prefix string) (string, bool) {
	look := func(suffixes []string) (mtEnvVal, bool) {
		for _, s := range suffixes {
			if v, ok := env[strings.ToLower(prefix+s)]; ok && v.Resolved && v.Value != "" {
				return v, true
			}
		}
		return mtEnvVal{}, false
	}
	user, _ := look(mtDBUserSuffixes)
	name, okName := look(mtDBNameSuffixes)
	db := mtDatabase{Owner: strings.TrimSpace(user.Value), Name: strings.TrimSpace(name.Value)}
	if !okName {
		db.Name = db.Owner
	}
	if db.Name == "" {
		return "", false
	}
	if !f.seen[db.Name] {
		f.withPassword(c, env, db, prefix, hostVar.Where)
	}
	return db.Name, true
}

// withPassword finds the role password: the same-prefix *_PASSWORD value,
// then *_PASSWORD_FILE through its volume, then the role's vault-database
// Secret.
func (f *mtDBFinder) withPassword(c corev1.Container, env map[string]mtEnvVal, db mtDatabase, prefix, where string) {
	for _, s := range mtDBPassSuffixes {
		v, ok := env[strings.ToLower(prefix+s)]
		if !ok {
			continue
		}
		if !v.FromSecret {
			f.seen[db.Name] = true
			f.problem("database %s: %s holds the password in plain text", db.Name, v.Where)
			return
		}
		db.Secret, db.Key = v.Secret, v.Key
		f.add(db, where)
		return
	}
	if v, ok := env[strings.ToLower(prefix+mtDBPassFileSuffix)]; ok && v.Resolved {
		if secret, key, ok := mtSecretFile(f.src, c, strings.TrimSpace(v.Value)); ok {
			db.Secret, db.Key = secret, key
			f.add(db, where)
			return
		}
	}
	f.add(f.vaultPassword(db), where)
}

// vaultPassword fills Secret and Key from the role's vault-database
// ExternalSecret, when the pod uses that Secret: its single key, or the key
// "password".
func (f *mtDBFinder) vaultPassword(db mtDatabase) mtDatabase {
	name := f.src.DBSecrets[mtRoleKey(db.Owner)]
	s, ok := f.src.Secrets[name]
	if name == "" || !ok {
		return db
	}
	switch {
	case len(s.Data) == 1:
		for k := range s.Data {
			db.Secret, db.Key = name, k
		}
	case s.Data["password"] != nil:
		db.Secret, db.Key = name, "password"
	}
	return db
}

// mtSecretFile maps a file path in container c to the Secret and key it
// is mounted from.
func mtSecretFile(src mtSource, c corev1.Container, path string) (string, string, bool) {
	var mount corev1.VolumeMount
	found := false
	for _, m := range c.VolumeMounts {
		mp := strings.TrimSuffix(m.MountPath, "/")
		if (path == mp || strings.HasPrefix(path, mp+"/")) && len(mp) > len(strings.TrimSuffix(mount.MountPath, "/")) {
			mount, found = m, true
		}
	}
	if !found {
		return "", "", false
	}
	mp := strings.TrimSuffix(mount.MountPath, "/")
	rel := strings.TrimPrefix(strings.TrimPrefix(path, mp), "/")
	if mount.SubPath != "" {
		rel = strings.Trim(mount.SubPath+"/"+rel, "/")
	}
	var vol *corev1.Volume
	for i := range src.Deployment.Spec.Template.Spec.Volumes {
		if src.Deployment.Spec.Template.Spec.Volumes[i].Name == mount.Name {
			vol = &src.Deployment.Spec.Template.Spec.Volumes[i]
		}
	}
	if vol == nil {
		return "", "", false
	}
	pick := func(secret string, items []corev1.KeyToPath) (string, string, bool) {
		s, ok := src.Secrets[secret]
		if !ok {
			return "", "", false
		}
		key := ""
		if len(items) == 0 {
			key = rel
		}
		for _, it := range items {
			if it.Path == rel {
				key = it.Key
			}
		}
		if _, ok := s.Data[key]; key == "" || !ok {
			return "", "", false
		}
		return secret, key, true
	}
	switch {
	case vol.Secret != nil:
		return pick(vol.Secret.SecretName, vol.Secret.Items)
	case vol.Projected != nil:
		for _, ps := range vol.Projected.Sources {
			if ps.Secret != nil {
				if s, k, ok := pick(ps.Secret.Name, ps.Secret.Items); ok {
					return s, k, true
				}
			}
		}
	}
	return "", "", false
}

// mtFindBucketKeys finds Garage keys in the referenced Secrets: a value
// shaped like a key id, with its secret as the one other value in the same
// Secret that looks like a Garage secret.
func mtFindBucketKeys(src mtSource) ([]mtBucketKey, []string) {
	var keys []mtBucketKey
	var problems []string
	for _, name := range sortedKeys(src.Secrets) {
		s := src.Secrets[name]
		for _, k := range sortedKeys(s.Data) {
			id := string(s.Data[k])
			if !mtGarageKeyIDRe().MatchString(id) {
				continue
			}
			var siblings []string
			for _, k2 := range sortedKeys(s.Data) {
				if k2 != k && mtGarageSecretRe().Match(s.Data[k2]) {
					siblings = append(siblings, k2)
				}
			}
			if len(siblings) != 1 {
				problems = append(problems, fmt.Sprintf("Secret %s key %s holds a Garage key id but %d keys look like its secret", name, k, len(siblings)))
				continue
			}
			keys = append(keys, mtBucketKey{Secret: name, IDKey: k, SecretKey: siblings[0], AccessKeyID: id})
		}
	}
	return keys, problems
}
