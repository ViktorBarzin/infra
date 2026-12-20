package main

// Pi and Codex session files in the session store (ADR-0051, extending
// ADR-0039). Each harness has its own line table, because the formats share
// nothing; ClickHouse computes every column beyond where a line came from.
//
//	claude.pi_lines     ~/.pi/agent/sessions: main sessions, subagent runs
//	                    and oracle forks, one row per line.
//	claude.codex_lines  ~/.codex/sessions and archived_sessions rollouts,
//	                    one row per line (in home_lines until 2026-12-20).
//
// Both go through ingestHomeAppend, so they carry a generation like
// home_lines: a file read again from the start gets a new one. Pi only
// appends, except when it migrates an old file to v3 in place.

import (
	"encoding/json"
	"regexp"
)

var (
	// <slug>/<ISO>_<sid>.jsonl: a main session.
	piMainRe = regexp.MustCompile(`^\.pi/agent/sessions/([^/]+)/[^/]*_([^/_]+)\.jsonl$`)
	// <slug>/<ISO>_<sid>/<runId>/run-<N>/session.jsonl: a subagent worker run.
	piRunRe = regexp.MustCompile(`^\.pi/agent/sessions/([^/]+)/[^/]*_([^/_]+)/([^/]+/run-[0-9]+)/session\.jsonl$`)
	// <slug>/<ISO>_<sid>/forks/<runId>/<ISO>_<fid>.jsonl: an oracle fork, which
	// copies the parent's lines before its own.
	piForkRe = regexp.MustCompile(`^\.pi/agent/sessions/([^/]+)/[^/]*_([^/_]+)/(forks/[^/]+/[^/]+)\.jsonl$`)
	// A rollout whose name ends in the session uuid.
	codexRolloutRe = regexp.MustCompile(`^\.codex/(sessions/.+/|archived_sessions/)rollout-[^/]*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$`)
)

// classifyAgentSessionFile reports whether rel (relative to the home) is a Pi
// session file or a Codex rollout, and the session it belongs to. Every other
// .jsonl under ~/.pi/agent or ~/.codex (subagent-artifacts transcripts,
// history.jsonl, session_index.jsonl) stays in home_lines.
func classifyAgentSessionFile(rel string) (homeClass, pathInfo, bool) {
	if m := piMainRe.FindStringSubmatch(rel); m != nil {
		return homePi, pathInfo{Project: m[1], Session: m[2]}, true
	}
	for _, re := range []*regexp.Regexp{piRunRe, piForkRe} {
		if m := re.FindStringSubmatch(rel); m != nil {
			return homePi, pathInfo{Project: m[1], Session: m[2], Agent: m[3]}, true
		}
	}
	if m := codexRolloutRe.FindStringSubmatch(rel); m != nil {
		return homeCodex, pathInfo{Session: m[2]}, true
	}
	return homeSkip, pathInfo{}, false
}

const (
	insertPiLines    = "INSERT INTO claude.pi_lines (os_user, project, session_id, agent_id, path, generation, byte_offset, mtime, raw) FORMAT JSONEachRow"
	insertCodexLines = "INSERT INTO claude.codex_lines (os_user, session_id, path, generation, byte_offset, mtime, raw) FORMAT JSONEachRow"
)

type piLineRow struct {
	OsUser     string `json:"os_user"`
	Project    string `json:"project"`
	SessionID  string `json:"session_id"`
	AgentID    string `json:"agent_id"`
	Path       string `json:"path"`
	Generation string `json:"generation"`
	ByteOffset int64  `json:"byte_offset"`
	Mtime      string `json:"mtime"`
	Raw        string `json:"raw"`
}

type codexLineRow struct {
	OsUser     string `json:"os_user"`
	SessionID  string `json:"session_id"`
	Path       string `json:"path"`
	Generation string `json:"generation"`
	ByteOffset int64  `json:"byte_offset"`
	Mtime      string `json:"mtime"`
	Raw        string `json:"raw"`
}

// piLinesTarget and codexLinesTarget are where ingestHomeAppend sends a Pi
// session file and a Codex rollout; each counts into its own stat.
func piLinesTarget(st *ingestStats, user, rel string, info pathInfo) homeLineTarget {
	return homeLineTarget{Query: insertPiLines, Row: func(gen, mtime string, off int64, line []byte) ([]byte, error) {
		st.PiLines++
		return json.Marshal(piLineRow{OsUser: user, Project: info.Project, SessionID: info.Session, AgentID: info.Agent,
			Path: rel, Generation: gen, ByteOffset: off, Mtime: mtime, Raw: string(line)})
	}}
}

func codexLinesTarget(st *ingestStats, user, rel string, info pathInfo) homeLineTarget {
	return homeLineTarget{Query: insertCodexLines, Row: func(gen, mtime string, off int64, line []byte) ([]byte, error) {
		st.CodexLines++
		return json.Marshal(codexLineRow{OsUser: user, SessionID: info.Session, Path: rel, Generation: gen,
			ByteOffset: off, Mtime: mtime, Raw: string(line)})
	}}
}
