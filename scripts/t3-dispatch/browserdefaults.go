// Browser defaults: T3 keeps its sidebar layout, chat width and folder order in
// each browser's localStorage (t3code:client-settings:v1 and t3code:ui-state:v1
// in v0.1.17-nightly.20261218) and has no server copy, export or import. So a
// new browser opens with T3's defaults until the person sets them again.
//
// browser-defaults/<os user>.json names, for each localStorage key, the fields
// to set in it. On the owner's host, t3-dispatch adds a script to the page that
// writes those fields once per browser, before T3's own scripts run, keeping
// every other field already stored there. Later changes made in T3 are kept.
// Editing the file changes the version the script records, so each browser
// takes the new values once on its next load.
package main

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"path"
	"strings"
)

//go:embed browser-defaults/*.json
var browserDefaultsFS embed.FS

// seedScripts maps an OS user to the script that seeds their browser. main
// loads it before serving; a user without a defaults file has no entry.
var seedScripts map[string]string

// loadBrowserDefaults reads every browser-defaults/<os user>.json in fsys and
// builds each user's seed script.
func loadBrowserDefaults(fsys fs.FS) (map[string]string, error) {
	files, err := fs.Glob(fsys, "browser-defaults/*.json")
	if err != nil {
		return nil, err
	}
	scripts := make(map[string]string, len(files))
	for _, f := range files {
		data, err := fs.ReadFile(fsys, f)
		if err != nil {
			return nil, err
		}
		var fields map[string]map[string]json.RawMessage
		if err := json.Unmarshal(data, &fields); err != nil {
			return nil, fmt.Errorf("%s: want an object of storage keys, each an object of fields: %w", f, err)
		}
		script, err := seedScript(fields)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", f, err)
		}
		scripts[strings.TrimSuffix(path.Base(f), ".json")] = script
	}
	return scripts, nil
}

// seedScript is an inline script that merges fields into the browser's
// localStorage once per version of fields. json.Marshal escapes <, > and &, so
// no value can close the script element.
func seedScript(fields map[string]map[string]json.RawMessage) (string, error) {
	data, err := json.Marshal(fields)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(data)
	version := hex.EncodeToString(sum[:6])
	return `<script data-t3-browser-defaults>(function(){try{` +
		`var m="t3-dispatch:browser-defaults",v="` + version + `";` +
		`if(localStorage.getItem(m)===v)return;` +
		`var d=` + string(data) + `;` +
		`for(var k in d){var c=null;try{c=JSON.parse(localStorage.getItem(k))}catch(e){}` +
		`if(!c||typeof c!=="object"||Array.isArray(c))c={};` +
		`for(var f in d[k])c[f]=d[k][f];` +
		`localStorage.setItem(k,JSON.stringify(c))}` +
		`localStorage.setItem(m,v)}catch(e){}})()</script>`, nil
}
