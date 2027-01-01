package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	corev1 "k8s.io/api/core/v1"
)

// A database's round trip, start to the Island and end back to Sofia, is a
// pg_dump run as the app's role and a pg_restore into a database made with
// a plain CREATE DATABASE. The dump leaves out what belongs to the database
// itself: its settings and its ACL. The restore runs as the owner, a
// non-superuser, so it cannot create an extension or grant to a role the
// target does not have. The **frame** is those parts. The CLI reads it from
// the source as postgres and applies it to the target as postgres before
// pg_restore, which then skips the extension entries (end.restore-checked).
//
// The preflight lists what the frame does not carry: objects and grants of
// another role, a database comment, and an extension outside schema public.

// mtDBPreflightTag marks the preflight query, so a reader of the Postgres
// log (and the test fake) can tell it apart.
const mtDBPreflightTag = "-- homelab-maintenance db preflight"

// mtDBFrameTag marks the frame query.
const mtDBFrameTag = "-- homelab-maintenance db frame"

// mtDBMembersCTE is every object that belongs to an extension. pg_dump
// leaves them out; CREATE EXTENSION makes them.
const mtDBMembersCTE = `m AS (SELECT classid, objid FROM pg_depend WHERE deptype = 'e')`

// mtDBPreflightSQL lists, one per line, what the round trip of the current
// database would fail on or lose, for owner. It reads only.
func mtDBPreflightSQL(owner string) string {
	return mtDBPreflightTag + `
WITH o AS (SELECT ` + mtLit(owner) + `::name AS owner),
us AS (SELECT oid, nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'),
` + mtDBMembersCTE + `,
x AS (
  SELECT 'schema ' || us.nspname AS what, n.nspacl AS acl FROM pg_namespace n JOIN us ON us.oid = n.oid
  UNION ALL SELECT 'relation ' || us.nspname || '.' || c.relname, c.relacl FROM pg_class c JOIN us ON us.oid = c.relnamespace
    WHERE NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_class'::regclass AND m.objid = c.oid)
  UNION ALL SELECT 'function ' || us.nspname || '.' || p.proname, p.proacl FROM pg_proc p JOIN us ON us.oid = p.pronamespace
    WHERE NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_proc'::regclass AND m.objid = p.oid)
  UNION ALL SELECT 'type ' || us.nspname || '.' || t.typname, t.typacl FROM pg_type t JOIN us ON us.oid = t.typnamespace
    WHERE NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_type'::regclass AND m.objid = t.oid)
  UNION ALL SELECT 'default privileges of ' || pg_get_userbyid(d.defaclrole), d.defaclacl FROM pg_default_acl d
  UNION ALL SELECT 'database ' || datname, datacl FROM pg_database WHERE datname = current_database()
)
SELECT 'extension ' || e.extname || ' in schema ' || n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
  WHERE e.extname <> 'plpgsql' AND n.nspname <> 'public'
UNION ALL
SELECT 'database owned by ' || pg_get_userbyid(datdba) FROM pg_database, o
  WHERE datname = current_database() AND pg_get_userbyid(datdba) <> o.owner

UNION ALL
SELECT 'database comment ' || quote_literal(c) FROM (
  SELECT shobj_description(oid, 'pg_database') AS c FROM pg_database WHERE datname = current_database()) dc
  WHERE c IS NOT NULL AND c NOT LIKE 'homelab-maintenance %'
UNION ALL
SELECT 'schema ' || us.nspname || ' owned by ' || pg_get_userbyid(n.nspowner) FROM pg_namespace n JOIN us ON us.oid = n.oid, o
  WHERE pg_get_userbyid(n.nspowner) NOT IN (o.owner, 'pg_database_owner')
UNION ALL
SELECT 'relation ' || us.nspname || '.' || c.relname || ' owned by ' || pg_get_userbyid(c.relowner) FROM pg_class c JOIN us ON us.oid = c.relnamespace, o
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f') AND pg_get_userbyid(c.relowner) <> o.owner
  AND NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_class'::regclass AND m.objid = c.oid)
UNION ALL
SELECT 'function ' || us.nspname || '.' || p.proname || ' owned by ' || pg_get_userbyid(p.proowner) FROM pg_proc p JOIN us ON us.oid = p.pronamespace, o
  WHERE pg_get_userbyid(p.proowner) <> o.owner
  AND NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_proc'::regclass AND m.objid = p.oid)
UNION ALL
SELECT 'type ' || us.nspname || '.' || t.typname || ' owned by ' || pg_get_userbyid(t.typowner) FROM pg_type t JOIN us ON us.oid = t.typnamespace, o
  WHERE t.typrelid = 0 AND pg_get_userbyid(t.typowner) <> o.owner
  AND NOT EXISTS (SELECT FROM m WHERE m.classid = 'pg_type'::regclass AND m.objid = t.oid)
UNION ALL
SELECT DISTINCT 'privilege from ' || pg_get_userbyid(a.grantor) || ' for '
    || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ' on ' || x.what
  FROM x CROSS JOIN LATERAL aclexplode(x.acl) a, o
  WHERE x.acl IS NOT NULL AND pg_get_userbyid(a.grantor) NOT IN (o.owner, 'pg_database_owner');
`
}

// mtDBFrameSQL reads the frame of the current database, one JSON array
// per line: ["role", name], ["extension", name, schema, version],
// ["setting", role or "", name, value], ["database-acl"] when the database has its own
// ACL, and ["database-grant", grantee or "", privilege, grantable] for
// each entry of it that is not the owner's. It reads only.
func mtDBFrameSQL(owner string) string {
	return mtDBFrameTag + `
WITH o AS (SELECT ` + mtLit(owner) + `::name AS owner),
us AS (SELECT oid FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'),
acls AS (
  SELECT n.nspacl AS acl FROM pg_namespace n JOIN us ON us.oid = n.oid
  UNION ALL SELECT c.relacl FROM pg_class c JOIN us ON us.oid = c.relnamespace
  UNION ALL SELECT p.proacl FROM pg_proc p JOIN us ON us.oid = p.pronamespace
  UNION ALL SELECT t.typacl FROM pg_type t JOIN us ON us.oid = t.typnamespace
  UNION ALL SELECT d.defaclacl FROM pg_default_acl d
  UNION ALL SELECT datacl FROM pg_database WHERE datname = current_database()
)
SELECT json_build_array('role', r)::text FROM (
  SELECT DISTINCT pg_get_userbyid(a.grantee) AS r FROM acls CROSS JOIN LATERAL aclexplode(acls.acl) a, o
  WHERE acls.acl IS NOT NULL AND a.grantee <> 0 AND pg_get_userbyid(a.grantee) NOT IN (o.owner, 'pg_database_owner')
  UNION SELECT pg_get_userbyid(s.setrole) FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase, o
  WHERE d.datname = current_database() AND s.setrole <> 0 AND pg_get_userbyid(s.setrole) <> o.owner) roles
UNION ALL
SELECT json_build_array('extension', e.extname, n.nspname, e.extversion)::text
  FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname <> 'plpgsql'
UNION ALL
SELECT json_build_array('setting', CASE WHEN s.setrole = 0 THEN '' ELSE pg_get_userbyid(s.setrole) END, split_part(c, '=', 1), substr(c, strpos(c, '=') + 1))::text
  FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase CROSS JOIN LATERAL unnest(s.setconfig) c
  WHERE d.datname = current_database()
UNION ALL
SELECT json_build_array('database-acl')::text FROM pg_database WHERE datname = current_database() AND datacl IS NOT NULL
UNION ALL
SELECT json_build_array('database-grant', CASE WHEN a.grantee = 0 THEN '' ELSE pg_get_userbyid(a.grantee) END, a.privilege_type, a.is_grantable::text)::text
  FROM pg_database d CROSS JOIN LATERAL aclexplode(d.datacl) a, o
  WHERE d.datname = current_database() AND (a.grantee = 0 OR pg_get_userbyid(a.grantee) <> o.owner);
`
}

type mtDBExtension struct{ Name, Schema, Version string }
type mtDBSetting struct{ Role, Name, Value string } // Role "" is every role

type mtDBGrant struct {
	Grantee   string // "" is PUBLIC
	Privilege string
	Grantable bool
}

// mtDBFrame is what a database needs from a superuser before pg_restore.
type mtDBFrame struct {
	Roles      []string
	Extensions []mtDBExtension
	Settings   []mtDBSetting
	OwnACL     bool
	Grants     []mtDBGrant
}

func mtParseDBFrame(out string) (mtDBFrame, error) {
	var f mtDBFrame
	for _, line := range strings.Split(out, "\n") {
		if line = strings.TrimSpace(line); line == "" {
			continue
		}
		var row []string
		if err := json.Unmarshal([]byte(line), &row); err != nil || len(row) == 0 {
			return f, fmt.Errorf("database frame: cannot read %q", line)
		}
		switch {
		case row[0] == "role" && len(row) == 2:
			f.Roles = append(f.Roles, row[1])
		case row[0] == "extension" && len(row) == 4:
			f.Extensions = append(f.Extensions, mtDBExtension{row[1], row[2], row[3]})
		case row[0] == "setting" && len(row) == 4:
			f.Settings = append(f.Settings, mtDBSetting{row[1], row[2], row[3]})
		case row[0] == "database-acl" && len(row) == 1:
			f.OwnACL = true
		case row[0] == "database-grant" && len(row) == 4:
			f.Grants = append(f.Grants, mtDBGrant{row[1], row[2], row[3] == "true"})
		default:
			return f, fmt.Errorf("database frame: cannot read %q", line)
		}
	}
	return f, nil
}

// mtGUCListQuote are the settings PostgreSQL stores as a quoted list, as
// pg_dump's variable_is_guc_list_quote names them. Their stored value is
// already SQL; every other value is one literal.
var mtGUCListQuote = []string{"local_preload_libraries", "search_path", "session_preload_libraries", "shared_preload_libraries", "temp_tablespaces", "unix_socket_directories"}

// clusterSQL makes the roles and sets database target's settings, its
// roles' settings in it, and its ACL.
// It runs as postgres in any database of the target server.
func (f mtDBFrame) clusterSQL(target string) string {
	var b strings.Builder
	for _, r := range f.Roles {
		// NOLOGIN: on the Island the role only holds grants; on Sofia it exists.
		fmt.Fprintf(&b, "DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = %s) THEN CREATE ROLE %s NOLOGIN; END IF; END$$;\n", mtLit(r), mtIdent(r))
	}
	for _, s := range f.Settings {
		v := mtLit(s.Value)
		if mtContainsFold(mtGUCListQuote, s.Name) {
			v = s.Value
		}
		if s.Role == "" {
			fmt.Fprintf(&b, "ALTER DATABASE %s SET %s TO %s;\n", mtIdent(target), mtIdent(s.Name), v)
		} else {
			fmt.Fprintf(&b, "ALTER ROLE %s IN DATABASE %s SET %s TO %s;\n", mtIdent(s.Role), mtIdent(target), mtIdent(s.Name), v)
		}
	}
	if f.OwnACL {
		fmt.Fprintf(&b, "REVOKE ALL ON DATABASE %s FROM PUBLIC;\n", mtIdent(target))
		for _, g := range f.Grants {
			to := "PUBLIC"
			if g.Grantee != "" {
				to = mtIdent(g.Grantee)
			}
			with := ""
			if g.Grantable {
				with = " WITH GRANT OPTION"
			}
			fmt.Fprintf(&b, "GRANT %s ON DATABASE %s TO %s%s;\n", g.Privilege, mtIdent(target), to, with)
		}
	}
	return b.String()
}

// databaseSQL creates the extensions. It runs as postgres in the target
// database, before pg_restore, which skips its extension entries.
func (f mtDBFrame) databaseSQL() string {
	var b strings.Builder
	for _, e := range f.Extensions {
		fmt.Fprintf(&b, "CREATE EXTENSION IF NOT EXISTS %s WITH SCHEMA %s VERSION %s;\n", mtIdent(e.Name), mtIdent(e.Schema), mtLit(e.Version))
	}
	return b.String()
}

// mtDumpRestoreScript dumps src to a file and restores it into dst without
// the extension entries, which the frame made as postgres. pg_restore's
// other flags come from the caller.
func mtDumpRestoreScript(srcHost, dstHost, owner, srcDB, dstDB, restoreFlags string) string {
	return fmt.Sprintf(`set -eo pipefail
PGPASSWORD="$SRC_PASSWORD" pg_dump -Fc -h %[1]s -U %[3]s -d %[4]s -f %[6]s/db.dump
pg_restore -l %[6]s/db.dump | sed -E '/ (EXTENSION - |COMMENT - EXTENSION )/d' > %[6]s/db.list
PGPASSWORD="$DST_PASSWORD" pg_restore %[7]s--exit-on-error -L %[6]s/db.list -h %[2]s -U %[3]s -d %[5]s %[6]s/db.dump`,
		srcHost, dstHost, shellQuote(owner), shellQuote(srcDB), shellQuote(dstDB), mtDBJobDir, restoreFlags)
}

// mtDBJobDir is the dump pod's scratch volume.
const mtDBJobDir = "/work"

// mtDBPreflight runs the preflight in primary, the Sofia primary, for every
// database of every moved app. Each line is a reason the window must not
// start.
func mtDBPreflight(ctx context.Context, kube mtKubeReader, primary corev1.Pod, moved []mtApp, twins map[string]mtTwin) ([]string, error) {
	var problems []string
	for _, app := range moved {
		for _, db := range twins[app.key()].Databases {
			out, err := mtPrimarySQL(ctx, kube, primary, db.Name, mtDBPreflightSQL(db.Owner))
			if err != nil {
				return nil, fmt.Errorf("%s: database %s preflight: %w", app.key(), db.Name, err)
			}
			for _, line := range strings.Split(out, "\n") {
				if line = strings.TrimSpace(line); line != "" {
					problems = append(problems, fmt.Sprintf("%s: database %s: %s", app.key(), db.Name, line))
				}
			}
		}
	}
	return problems, nil
}
