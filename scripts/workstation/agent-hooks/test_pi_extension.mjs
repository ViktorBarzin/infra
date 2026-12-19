// Tests for pi-extension.js, the agent-hooks extension for Pi.
// Run: node --test scripts/workstation/agent-hooks/test_pi_extension.mjs
//
// The extension is loaded against a fake `pi` that records the handlers it
// registers, and a manifest written per test whose commands run the fake hook
// scripts in pi-fixtures/. Each fake hook appends what it received to a log
// file, which the tests read back.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { fileURLToPath } from "node:url";

import agentHooks, { registerAgentShellBash } from "./pi-extension.js";
import agentHooksForSubagents from "./pi-subagent-extension.js";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES = path.join(HERE, "pi-fixtures");
const fixture = (name, ...args) => ["sh", path.join(FIXTURES, name), ...args].join(" ");

let dir;
let logFile;
let savedEnv;
let savedConsoleError;
let errors;

beforeEach(() => {
	dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-agent-hooks-"));
	logFile = path.join(dir, "hooks.log");
	savedEnv = { ...process.env };
	process.env.AGENT_HOOKS_TEST_LOG = logFile;
	// The extension reads ~/.claude/settings.json; never the real one.
	process.env.HOME = dir;
	savedConsoleError = console.error;
	errors = [];
	console.error = (...args) => errors.push(args.join(" "));
});

afterEach(() => {
	console.error = savedConsoleError;
	process.env = savedEnv;
	fs.rmSync(dir, { recursive: true, force: true });
});

// load writes the manifest, points the extension at it, and returns the
// handlers the extension registered, keyed by event.
function load(hooks) {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 1, hooks }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	return loadFrom();
}

// Messages the extension put into the session with pi.sendMessage, per load.
let sent;

function loadFrom(factory = agentHooks) {
	const handlers = {};
	sent = [];
	factory({
		on(event, handler) {
			(handlers[event] ||= []).push(handler);
		},
		sendMessage(message, options) {
			sent.push({ message, options });
		},
	});
	return handlers;
}

async function emit(handlers, event, payload, ctx) {
	let result;
	for (const handler of handlers[event] || []) {
		result = await handler({ type: event, ...payload }, ctx);
	}
	return result;
}

function fakeCtx(provider = "anthropic") {
	const notes = [];
	return {
		notes,
		cwd: dir,
		mode: "tui",
		hasUI: true,
		model: { provider, id: provider === "openai-codex" ? "gpt-5.5" : "claude-opus-5-5" },
		ui: { notify: (message, level) => notes.push({ message, level }) },
		sessionManager: {
			getSessionId: () => "pi-session-1",
			getSessionFile: () => "/home/u/.pi/agent/sessions/s1.jsonl",
		},
	};
}

function readLog() {
	if (!fs.existsSync(logFile)) return [];
	return fs
		.readFileSync(logFile, "utf8")
		.split("\n")
		.filter(Boolean)
		.map((line) => JSON.parse(line));
}

async function waitFor(check, ms = 5000) {
	const until = Date.now() + ms;
	while (Date.now() < until) {
		const value = check();
		if (value) return value;
		await new Promise((resolve) => setTimeout(resolve, 50));
	}
	return check();
}

const bashResult = (text) => ({
	toolName: "bash",
	toolCallId: "call-1",
	input: { command: "kubectl get secret -n x" },
	content: [{ type: "text", text }],
	isError: false,
});

const hook = (name, event, command, harnessPi = "extension", extra = {}) => ({
	name,
	event,
	command,
	timeout: 5,
	harnesses: { claude: "hook", pi: harnessPi },
	...extra,
});

test("a PostToolUse hook's additionalContext is appended to a bash result", async () => {
	const handlers = load([hook("fixer-suggest", "PostToolUse", fixture("context-hook.sh"), "extension", { matcher: "Bash" })]);
	const result = await emit(handlers, "tool_result", bashResult("Error: forbidden"), fakeCtx());
	assert.deepEqual(result.content, [
		{ type: "text", text: "Error: forbidden" },
		{ type: "text", text: "FIXER: ask the fixer instead" },
	]);
});

test("a Bash-matched hook does not run for other tools", async () => {
	const handlers = load([hook("fixer-suggest", "PostToolUse", fixture("context-hook.sh"), "extension", { matcher: "Bash" })]);
	const result = await emit(
		handlers,
		"tool_result",
		{ toolName: "read", toolCallId: "c2", input: { path: "/x" }, content: [{ type: "text", text: "x" }], isError: false },
		fakeCtx(),
	);
	assert.equal(result, undefined);
});

test("the heartbeat runs after any tool with a Claude-format payload, session_id first", async () => {
	const handlers = load([hook("presence-heartbeat", "PostToolUse", fixture("record-hook.sh", "heartbeat"))]);
	await emit(handlers, "tool_result", bashResult("ok"), fakeCtx());
	await emit(
		handlers,
		"tool_result",
		{ toolName: "read", toolCallId: "c2", input: { path: "/x" }, content: [{ type: "text", text: "x" }], isError: false },
		fakeCtx(),
	);
	const log = readLog();
	assert.equal(log.length, 2);
	const [bash, read] = log.map((entry) => entry.payload);
	assert.equal(Object.keys(bash)[0], "session_id");
	assert.equal(bash.session_id, "pi-session-1");
	assert.equal(bash.hook_event_name, "PostToolUse");
	assert.equal(bash.tool_name, "Bash");
	assert.deepEqual(bash.tool_input, { command: "kubectl get secret -n x" });
	assert.equal(bash.tool_response.stdout, "ok");
	assert.equal(bash.cwd, dir);
	assert.equal(bash.harness, "pi");
	assert.equal(read.tool_name, "Read");
	assert.equal(log[0].harness, "pi");
});

test("only pi=extension hooks are used, and a hook whose requires file is missing is skipped", async () => {
	const handlers = load([
		hook("scan-guard", "PostToolUse", fixture("record-hook.sh", "shell-hook"), "shell"),
		hook("claude-only", "PostToolUse", fixture("record-hook.sh", "claude-only"), false),
		hook("absent", "PostToolUse", fixture("record-hook.sh", "absent"), "extension", { requires: path.join(dir, "nope.py") }),
		hook("present", "PostToolUse", fixture("record-hook.sh", "present"), "extension", { requires: path.join(FIXTURES, "record-hook.sh") }),
	]);
	await emit(handlers, "tool_result", bashResult("ok"), fakeCtx());
	assert.deepEqual(
		readLog().map((entry) => entry.name),
		["present"],
	);
	assert.deepEqual(errors, []);
});

test("release and turn-end run on agent_settled with the run's last exchange", async () => {
	const turnEnd = hook("codex-turn-end", "Stop", fixture("record-hook.sh", "turn-end"), "extension", {
		when: { piProvider: "openai-codex" },
	});
	const handlers = load([
		hook("presence-release", "Stop", fixture("record-hook.sh", "release")),
		hook("presence-release-subagent", "SubagentStop", fixture("record-hook.sh", "release-subagent")),
		turnEnd,
	]);
	const ctx = fakeCtx("openai-codex");
	await emit(handlers, "input", { text: "no, use the staging cluster", source: "interactive" }, ctx);
	await emit(handlers, "agent_end", {
		messages: [
			{ role: "user", content: "no, use the staging cluster" },
			{ role: "assistant", content: [{ type: "toolCall", id: "t", name: "bash", arguments: {} }] },
			{ role: "toolResult", toolCallId: "t", toolName: "bash", content: [{ type: "text", text: "done" }] },
		],
	}, ctx);
	await emit(handlers, "agent_end", {
		messages: [{ role: "assistant", content: [{ type: "thinking", thinking: "hm" }, { type: "text", text: "Switched to staging." }] }],
	}, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);

	const log = readLog();
	assert.deepEqual(log.map((entry) => entry.name).sort(), ["release", "turn-end"]);
	for (const { payload } of log) {
		assert.equal(Object.keys(payload)[0], "session_id");
		assert.equal(payload.hook_event_name, "Stop");
		assert.equal(payload.session_id, "pi-session-1");
		assert.equal(payload.transcript_path, "/home/u/.pi/agent/sessions/s1.jsonl");
		assert.equal(payload.stop_hook_active, false);
		assert.equal(payload.last_user_message, "no, use the staging cluster");
		assert.equal(payload.last_assistant_message, "Switched to staging.");
		assert.ok(payload.turn_id);
	}
});

test("a run with no user message sends an empty last_user_message, and the next run starts fresh", async () => {
	const handlers = load([hook("presence-release", "Stop", fixture("record-hook.sh", "release"))]);
	const ctx = fakeCtx();
	await emit(handlers, "input", { text: "first", source: "rpc" }, ctx);
	await emit(handlers, "agent_end", { messages: [{ role: "user", content: [{ type: "text", text: "first" }] }] }, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	await emit(handlers, "agent_end", { messages: [{ role: "assistant", content: [{ type: "text", text: "more" }] }] }, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	const [first, second] = readLog().map((entry) => entry.payload);
	assert.equal(first.last_user_message, "first");
	assert.equal(second.last_user_message, "");
	assert.equal(second.last_assistant_message, "more");
	assert.notEqual(first.turn_id, second.turn_id);
});

test("a user message an extension injected is not sent as the person's words", async () => {
	const handlers = load([hook("presence-release", "Stop", fixture("record-hook.sh", "release"))]);
	const ctx = fakeCtx();
	const wake = "Detached foreground task completed: run the deploy check now.";
	await emit(handlers, "input", { text: wake, source: "extension" }, ctx);
	await emit(handlers, "agent_end", { messages: [{ role: "user", content: wake }, { role: "assistant", content: "ok" }] }, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	const [payload] = readLog().map((entry) => entry.payload);
	assert.equal(payload.last_user_message, "");
	assert.equal(payload.last_assistant_message, "ok");
});

test("print and json runs send no person's words", async () => {
	const handlers = load([hook("presence-release", "Stop", fixture("record-hook.sh", "release"))]);
	const ctx = { ...fakeCtx(), mode: "print", hasUI: false };
	await emit(handlers, "input", { text: "summarise the repo for the script", source: "interactive" }, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	const [payload] = readLog().map((entry) => entry.payload);
	assert.equal(payload.last_user_message, "");
});

test("bash is registered with agent-shell as its shell, for Pi and for Fabric's nested pi.bash", async () => {
	const shell = path.join(dir, "agent-shell");
	fs.writeFileSync(shell, "#!/bin/sh\n", { mode: 0o755 });
	const made = [];
	const create = (cwd, options) => {
		made.push({ cwd, options });
		return { name: "bash", label: "bash", execute: async (...args) => ({ cwd, options, args }) };
	};
	const tools = [];
	await registerAgentShellBash({ registerTool: (tool) => tools.push(tool) }, { shellPath: shell, createBashToolDefinition: create });
	assert.equal(tools.length, 1);
	const [tool] = tools;
	assert.equal(tool.name, "bash");
	const middleware = tool[Symbol.for("pi-fabric:bash-middleware:v1")];
	assert.equal(middleware.version, 1);
	assert.deepEqual(middleware.options, { shellPath: shell });
	const local = { exec: () => {} };
	assert.equal(middleware.wrapOperations(local), local);
	const result = await tool.execute("id", { command: "ls" }, undefined, undefined, { cwd: "/work" });
	assert.equal(result.cwd, "/work");
	assert.deepEqual(result.options, { shellPath: shell });
});

test("bash stays Pi's own when agent-shell is missing or Pi's factory cannot be loaded", async () => {
	const tools = [];
	const pi = { registerTool: (tool) => tools.push(tool) };
	await registerAgentShellBash(pi, { shellPath: path.join(dir, "absent"), createBashToolDefinition: () => ({}) });
	await registerAgentShellBash(pi, { shellPath: process.execPath, createBashToolDefinition: undefined });
	assert.equal(tools.length, 0);
});

test("the gate and turn-end get the same turn id, and turn-end is skipped off openai-codex", async () => {
	const when = { piProvider: "openai-codex" };
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "allow"), "extension", { when }),
		hook("codex-turn-end", "Stop", fixture("record-hook.sh", "turn-end"), "extension", { when }),
	]);
	const codex = fakeCtx("openai-codex");
	const result = await emit(handlers, "input", { text: "fix the build", source: "interactive" }, codex);
	assert.notEqual(result?.action, "handled");
	await emit(handlers, "agent_end", { messages: [{ role: "user", content: "fix the build" }] }, codex);
	await emit(handlers, "agent_settled", { aborted: false }, codex);
	const [gate, turnEnd] = readLog();
	assert.equal(gate.name, "gate");
	assert.equal(gate.payload.hook_event_name, "UserPromptSubmit");
	assert.equal(gate.payload.prompt, "fix the build");
	assert.equal(gate.payload.session_id, "pi-session-1");
	assert.equal(turnEnd.name, "turn-end");
	assert.equal(turnEnd.payload.turn_id, gate.payload.turn_id);

	const claude = fakeCtx("anthropic");
	await emit(handlers, "input", { text: "hello", source: "interactive" }, claude);
	await emit(handlers, "agent_settled", { aborted: false }, claude);
	assert.equal(readLog().length, 2);
});

for (const [mode, reason] of [
	["stop", "Codex budget: the Reserve is spent"],
	["decision", "Codex budget: decision form"],
	["exit2", "Codex budget: exit 2 form"],
]) {
	test(`the gate blocks an openai-codex prompt (${mode}) and tells the user why`, async () => {
		const handlers = load([
			hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", mode), "extension", {
				when: { piProvider: "openai-codex" },
			}),
		]);
		const ctx = fakeCtx("openai-codex");
		const result = await emit(handlers, "input", { text: "go", source: "interactive" }, ctx);
		assert.deepEqual(result, { action: "handled" });
		assert.deepEqual(ctx.notes, [{ message: reason, level: "error" }]);
	});
}

// T3's Pi adapter drops a notify that has no extension output turn to attach
// to, so a refusal also goes into the transcript as a displayed message,
// without starting a turn.
test("a refused prompt also leaves the reason in the transcript, without a turn", async () => {
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "stop"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	]);
	await emit(handlers, "input", { text: "go", source: "interactive" }, fakeCtx("openai-codex"));
	assert.equal(sent.length, 1);
	assert.equal(sent[0].message.content, "Codex budget: the Reserve is spent");
	assert.equal(sent[0].message.display, true);
	assert.equal(sent[0].message.customType, "agent-hooks");
	assert.equal(sent[0].options.triggerTurn, false);
});

test("an allowed prompt leaves nothing in the transcript", async () => {
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "allow"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	]);
	await emit(handlers, "input", { text: "go", source: "interactive" }, fakeCtx("openai-codex"));
	assert.deepEqual(sent, []);
});

test("a sendMessage that throws still refuses the prompt", async () => {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 1, hooks: [
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "stop"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	] }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	const handlers = {};
	agentHooks({
		on(event, handler) {
			(handlers[event] ||= []).push(handler);
		},
		sendMessage() {
			throw new Error("no session");
		},
	});
	const ctx = fakeCtx("openai-codex");
	const result = await emit(handlers, "input", { text: "go", source: "interactive" }, ctx);
	assert.deepEqual(result, { action: "handled" });
	assert.equal(ctx.notes.length, 1);
});

// pi-subagent-extension.js is what t3-provision-users lists in pi-subagents'
// subagents.defaultSubagentOnlyExtensions, so a foreground child, which loads
// none of the parent's extensions, still gets the hooks. A child's end is a
// SubagentStop, as in Claude Code: presence and the Codex budget close the
// child's turn, and auto-learn, a Stop hook, never judges a task prompt the
// parent model wrote. A background child (PI_SUBAGENT_CHILD=1, set by
// pi-subagents' runner) loads the ambient pi-extension.js too, which then acts
// as the child's copy; the subagent entry stays out so the hooks run once.
const childManifest = () => [
	hook("presence-release", "Stop", fixture("record-hook.sh", "release")),
	hook("auto-learn", "Stop", fixture("record-hook.sh", "auto-learn")),
	hook("presence-release-subagent", "SubagentStop", fixture("record-hook.sh", "release-subagent")),
	hook("codex-turn-end-subagent", "SubagentStop", fixture("record-hook.sh", "turn-end-subagent"), "extension", {
		when: { piProvider: "openai-codex" },
	}),
	hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "allow"), "extension", {
		when: { piProvider: "openai-codex" },
	}),
];

test("in a foreground child the subagent entry runs the SubagentStop hooks, not the Stop ones", async () => {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 1, hooks: childManifest() }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	delete process.env.PI_SUBAGENT_CHILD;
	const handlers = loadFrom(agentHooksForSubagents);
	const ctx = fakeCtx("openai-codex");
	await emit(handlers, "input", { text: "review the diff", source: "extension" }, ctx);
	await emit(handlers, "agent_end", { messages: [{ role: "user", content: "review the diff" }] }, ctx);
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	const log = readLog();
	assert.deepEqual(log.map((entry) => entry.name).sort(), ["gate", "release-subagent", "turn-end-subagent"]);
	const gate = log.find((entry) => entry.name === "gate");
	for (const entry of log.filter((e) => e.name !== "gate")) {
		assert.equal(entry.payload.hook_event_name, "SubagentStop");
		assert.equal(entry.payload.turn_id, gate.payload.turn_id);
	}
});

test("in a background child the ambient extension acts as the child's and the subagent entry stays out", async () => {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 1, hooks: childManifest() }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	process.env.PI_SUBAGENT_CHILD = "1";
	assert.deepEqual(loadFrom(agentHooksForSubagents), {});
	const handlers = loadFrom(agentHooks);
	await emit(handlers, "agent_settled", { aborted: false }, fakeCtx("anthropic"));
	assert.deepEqual(readLog().map((entry) => entry.name), ["release-subagent"]);
});

test("the main session runs the Stop hooks, not the SubagentStop ones", async () => {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 1, hooks: childManifest() }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	delete process.env.PI_SUBAGENT_CHILD;
	const handlers = loadFrom(agentHooks);
	await emit(handlers, "agent_settled", { aborted: false }, fakeCtx("anthropic"));
	assert.deepEqual(readLog().map((entry) => entry.name).sort(), ["auto-learn", "release"]);
});

test("the gate never runs for a non-openai-codex model", async () => {
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "stop"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	]);
	const ctx = fakeCtx("anthropic");
	const result = await emit(handlers, "input", { text: "go", source: "interactive" }, ctx);
	assert.notEqual(result?.action, "handled");
	assert.deepEqual(ctx.notes, []);
	assert.deepEqual(readLog(), []);
});

test("a gate that exits 2 with nothing on stderr counts as a failure and lets the prompt run", async () => {
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "exit2-silent"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	]);
	const ctx = fakeCtx("openai-codex");
	const result = await emit(handlers, "input", { text: "go", source: "interactive" }, ctx);
	assert.notEqual(result?.action, "handled");
	assert.equal(errors.length, 1);
});

test("without a UI the block reason goes to stderr", async () => {
	const handlers = load([
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "stop"), "extension", {
			when: { piProvider: "openai-codex" },
		}),
	]);
	const ctx = { ...fakeCtx("openai-codex"), mode: "print", hasUI: false };
	const result = await emit(handlers, "input", { text: "go", source: "interactive" }, ctx);
	assert.deepEqual(result, { action: "handled" });
	assert.deepEqual(ctx.notes, []);
	assert.ok(errors.some((line) => line.includes("Codex budget: the Reserve is spent")));
});

test("auto-learn is spawned detached with the exchange and does not hold up the handler", async () => {
	const handlers = load([
		hook("auto-learn", "Stop", fixture("record-hook.sh", "auto-learn", "1"), "extension", { async: true }),
	]);
	const ctx = fakeCtx();
	await emit(handlers, "input", { text: "always use tofu, never terraform", source: "interactive" }, ctx);
	await emit(handlers, "agent_end", {
		messages: [
			{ role: "user", content: "always use tofu, never terraform" },
			{ role: "assistant", content: [{ type: "text", text: "Noted." }] },
		],
	}, ctx);
	const started = Date.now();
	await emit(handlers, "agent_settled", { aborted: false }, ctx);
	assert.ok(Date.now() - started < 800, "the handler waited for an async hook");
	assert.deepEqual(readLog(), []);

	const [entry] = await waitFor(() => readLog().length > 0 && readLog());
	assert.equal(entry.name, "auto-learn");
	assert.equal(entry.payload.last_user_message, "always use tofu, never terraform");
	assert.equal(entry.payload.last_assistant_message, "Noted.");
	const ownGroup = execFileSync("ps", ["-o", "pgid=", "-p", String(process.pid)], { encoding: "utf8" }).trim();
	assert.notEqual(String(entry.pgid), ownGroup, "auto-learn shares pi's process group");
});

test("a hanging hook is killed at its timeout and the other hooks still run", async () => {
	const pidFile = path.join(dir, "hang.pid");
	const handlers = load([
		hook("hang", "PostToolUse", fixture("hang-hook.sh", pidFile), "extension", { timeout: 0.5 }),
		hook("presence-heartbeat", "PostToolUse", fixture("record-hook.sh", "heartbeat")),
	]);
	const started = Date.now();
	const result = await emit(handlers, "tool_result", bashResult("ok"), fakeCtx());
	const took = Date.now() - started;
	assert.equal(result, undefined);
	assert.ok(took < 3000, `took ${took}ms`);
	assert.deepEqual(
		readLog().map((entry) => entry.name),
		["heartbeat"],
	);
	const pid = Number(fs.readFileSync(pidFile, "utf8"));
	const dead = await waitFor(() => {
		try {
			process.kill(pid, 0);
			return false;
		} catch {
			return true;
		}
	});
	assert.ok(dead, "the hanging hook is still running");
	assert.equal(errors.length, 1);
	assert.match(errors[0], /hang/);
});

test("a crashing hook is logged once, however often it runs", async () => {
	const handlers = load([hook("broken", "PostToolUse", fixture("fail-hook.sh"))]);
	await emit(handlers, "tool_result", bashResult("ok"), fakeCtx());
	await emit(handlers, "tool_result", bashResult("ok"), fakeCtx());
	assert.equal(errors.length, 1);
	assert.match(errors[0], /broken/);
});

test("a missing manifest disables the extension quietly", () => {
	process.env.AGENT_HOOKS_MANIFEST = path.join(dir, "absent.json");
	const handlers = loadFrom();
	assert.deepEqual(handlers, {});
	assert.deepEqual(errors, []);
});

test("a manifest of another version disables the extension", () => {
	const manifest = path.join(dir, "hooks.json");
	fs.writeFileSync(manifest, JSON.stringify({ version: 2, hooks: [hook("x", "Stop", "true")] }));
	process.env.AGENT_HOOKS_MANIFEST = manifest;
	assert.deepEqual(loadFrom(), {});
});

test("a handler never throws into Pi, even with a broken context", async () => {
	const handlers = load([
		hook("presence-heartbeat", "PostToolUse", fixture("record-hook.sh", "heartbeat")),
		hook("presence-release", "Stop", fixture("record-hook.sh", "release")),
		hook("codex-budget-gate", "UserPromptSubmit", fixture("gate-hook.sh", "allow")),
	]);
	const broken = {
		get sessionManager() {
			throw new Error("gone");
		},
	};
	await emit(handlers, "tool_result", bashResult("ok"), broken);
	await emit(handlers, "input", { text: "x" }, broken);
	await emit(handlers, "agent_end", {}, broken);
	await emit(handlers, "agent_settled", {}, broken);
	await emit(handlers, "tool_result", null, undefined);
});

// Claude Code gives its sessions the "env" block of ~/.claude/settings.json,
// where t3-provision-users writes MEMORY_API_KEY and PAGES_API_KEY. The
// extension copies it into Pi's environment, so the hooks it runs and Pi's own
// tools see the same keys.
function writeClaudeEnv(env) {
	fs.mkdirSync(path.join(dir, ".claude"), { recursive: true });
	fs.writeFileSync(path.join(dir, ".claude", "settings.json"), JSON.stringify({ env, hooks: {} }));
}

const CLAUDE_ENV_KEYS = ["MEMORY_API_KEY", "MEMORY_API_URL", "CLAUDE_MEMORY_API_KEY", "CLAUDE_MEMORY_API_URL", "PAGES_API_KEY"];

test("the agent-tool keys of the Claude env block are copied into Pi's environment at load", () => {
	for (const key of CLAUDE_ENV_KEYS) delete process.env[key];
	writeClaudeEnv(Object.fromEntries(CLAUDE_ENV_KEYS.map((key) => [key, `v-${key}`])));
	load([]);
	for (const key of CLAUDE_ENV_KEYS) assert.equal(process.env[key], `v-${key}`);
});

test("a non-string value of the Claude env block is not copied", () => {
	delete process.env.MEMORY_API_KEY;
	writeClaudeEnv({ MEMORY_API_KEY: 3 });
	load([]);
	assert.equal(process.env.MEMORY_API_KEY, undefined);
});

// A model key or base URL there would make Pi, and every pi, claude or codex
// it starts, bill a pay-per-use key or go through a proxy.
for (const key of ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY",
	"CLAUDE_CODE_USE_BEDROCK", "GEMINI_API_KEY", "MCP_TIMEOUT"]) {
	test(`${key} in the Claude env block is never copied`, () => {
		delete process.env[key];
		writeClaudeEnv({ [key]: "leaked" });
		load([]);
		assert.equal(process.env[key], undefined);
	});
}

test("a variable already set wins over the Claude env block", () => {
	process.env.MEMORY_API_KEY = "from-env";
	writeClaudeEnv({ MEMORY_API_KEY: "from-settings" });
	load([]);
	assert.equal(process.env.MEMORY_API_KEY, "from-env");
});

test("the Claude env block is copied even when the manifest is missing", () => {
	delete process.env.MEMORY_API_KEY;
	writeClaudeEnv({ MEMORY_API_KEY: "mem-k" });
	process.env.AGENT_HOOKS_MANIFEST = path.join(dir, "absent.json");
	assert.deepEqual(loadFrom(), {});
	assert.equal(process.env.MEMORY_API_KEY, "mem-k");
});

test("hooks get the Claude env block", async () => {
	delete process.env.MEMORY_API_KEY;
	writeClaudeEnv({ MEMORY_API_KEY: "mem-k" });
	const out = path.join(dir, "env.out");
	const handlers = load([hook("presence-release", "Stop", `printf %s "$MEMORY_API_KEY" > ${out}`)]);
	await emit(handlers, "agent_settled", {}, fakeCtx());
	assert.equal(fs.readFileSync(out, "utf8"), "mem-k");
});

test("an unusable Claude settings file is ignored", () => {
	fs.mkdirSync(path.join(dir, ".claude"), { recursive: true });
	for (const content of ["{not json", "[]", '{"env": ["x"]}', '{"env": null}', ""]) {
		fs.writeFileSync(path.join(dir, ".claude", "settings.json"), content);
		load([]);
	}
	assert.deepEqual(errors, []);
});
