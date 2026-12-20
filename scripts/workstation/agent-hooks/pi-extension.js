// agent-hooks' extension for Pi (https://pi.dev): runs the shared agent hooks
// that hooks.json assigns to Pi's extension (harnesses.pi = "extension"), so a
// Pi session gets the same fixer reminders, presence heartbeats and releases,
// auto-learn and Codex budget gate as Claude Code and Codex
// (docs/plans/2026-12-18-shared-agent-hooks-and-mcp.md). The guards that must
// run before a command (harnesses.pi = "shell") are agent-shell's job, not
// this file's.
//
// Installed by the playbook to /usr/local/libexec/agent-hooks/pi-extension.js
// and linked into each roster user's ~/.pi/agent/extensions/ by the
// provisioner. Plain JavaScript, so Pi loads it without a TypeScript transpile.
//
// Manifest events, by the Pi event that runs them:
//
//   PostToolUse        tool_result     after every tool; a hook's matcher is a
//                                      Claude matcher against the Claude tool
//                                      name (bash -> Bash). The text of a
//                                      hookSpecificOutput.additionalContext on
//                                      stdout is appended to the tool result.
//   Stop               agent_settled   once Pi will not continue on its own,
//                                      with the run's last assistant text
//                                      (from agent_end) and the last prompt a
//                                      person sent (an input event from the
//                                      terminal or RPC, in tui or rpc mode).
//                                      A message an extension injected, such
//                                      as a task wake or a subagent notice,
//                                      is never sent as the person's words.
//   SubagentStop       agent_settled   the same, in a pi-subagents child
//                                      session instead of Stop (see below).
//   UserPromptSubmit   input           before a prompt; a block answer stops
//                                      the prompt and the user is told why,
//                                      as a notice and as a displayed message
//                                      in the transcript.
//
// Other events have no Pi counterpart here and are ignored. A hook's
// when.piProvider limits it to sessions on that model provider (the Codex
// budget hooks run for openai-codex only).
//
// pi-subagents' child sessions: a foreground child runs inside the parent's
// process and loads none of its extensions, so t3-provision-users lists
// pi-subagent-extension.js, which runs this file in child mode, in each user's
// subagents.defaultSubagentOnlyExtensions. A background child runs in
// pi-subagents' runner (PI_SUBAGENT_CHILD=1), which loads the ambient copy of
// this file too; there this file is the child's copy and the subagent entry
// stays out, so the hooks run once. In child mode agent_settled runs the
// SubagentStop hooks, as Claude Code does for its subagents: presence and the
// Codex budget close the child's turn, and auto-learn, a Stop hook, never
// judges a task prompt the parent model wrote. An agent that sets its own
// subagentOnlyExtensions, or a foreground one with its own extensions list,
// runs without these hooks.
//
// Each hook is run as `/bin/sh -c COMMAND` in its own process group, with the
// Claude-format JSON payload on stdin (session_id first, because the presence
// hooks take the first "session_id" in the text), AGENT_HOOKS_HARNESS=pi, and
// the manifest timeout, after which the whole group is killed. A hook marked
// async is started detached and not waited for. A hook whose `requires` file
// is missing is skipped.
//
// The agent-tool keys (MEMORY_API_KEY, PAGES_API_KEY) are not copied into Pi:
// homelab reads ~/.config/agents/keys.env itself, and agent-shell exports that
// file into the commands it runs.
//
// It also replaces Pi's bash tool with Pi's own, run through agent-shell
// (AGENT_SHELL), and marks it with pi-fabric's bash middleware so Fabric's
// nested pi.bash uses agent-shell too (pi-fabric docs/shell-middleware.md).
// Fabric builds its own shell for nested calls and ignores Pi's shellPath
// setting, so without this the guards and the memory cap would miss every
// command a fabric_exec program runs. When agent-shell or Pi's factory is
// missing, bash stays Pi's own.
//
// It also gives each session a scratchpad, as Claude Code does:
// <root>/pi-<uid>/<cwd with / as ->/<session id>/scratchpad, with root
// /var/tmp (AGENT_SCRATCH_ROOT in tests) and pi-<uid> at mode 0700. The path
// goes into a `scratchpad` section of the system prompt on every run, so the
// model writes its temporary files there instead of /tmp. TMPDIR is left
// alone, as Claude leaves it.
//
// The contract with Pi:
//   - The factory only reads the manifest. A missing or unreadable manifest
//     registers no hooks, so they are quietly absent; the scratchpad stays.
//   - No handler ever throws into Pi. A hook that is missing, crashes or times
//     out changes nothing; it is logged with console.error once per hook.
//   - Pi has no turn id, so one is made per run and handed to both the gate
//     and the Stop hooks, as Codex does with its turn_id.

import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const DEFAULT_MANIFEST = "/usr/local/libexec/agent-hooks/hooks.json";
const AGENT_SHELL = "/usr/local/libexec/agent-hooks/agent-shell";
// pi-fabric's key for a bash tool that hands nested pi.bash to Fabric with
// these shell options (FABRIC_BASH_MIDDLEWARE in pi-fabric/protocol).
const FABRIC_BASH_MIDDLEWARE = Symbol.for("pi-fabric:bash-middleware:v1");
// Pi modes in which a person can send a prompt.
const PERSON_MODES = new Set(["tui", "rpc"]);
const MANIFEST_VERSION = 1;
const DEFAULT_TIMEOUT_SECONDS = 10;
// Hook stdout and stderr beyond this are dropped; a hook's answer is short.
const MAX_OUTPUT_BYTES = 1 << 20;

// The customType of the message a refused prompt leaves in the transcript.
const MESSAGE_TYPE = "agent-hooks";

// Claude's names for Pi's built-in tools, so a manifest matcher written for
// Claude (for example "Bash") matches the same tool in Pi.
const CLAUDE_TOOL_NAMES = {
	bash: "Bash",
	read: "Read",
	write: "Write",
	edit: "Edit",
	grep: "Grep",
	find: "Glob",
	ls: "LS",
};

// The ambient entry, linked into ~/.pi/agent/extensions: a main session, or
// a background child in pi-subagents' runner.
export default async function agentHooks(pi) {
	setupAgentHooks(pi, { subagent: process.env.PI_SUBAGENT_CHILD === "1" });
	setupScratchpad(pi, { root: process.env.AGENT_SCRATCH_ROOT || "/var/tmp" });
	let createBashToolDefinition;
	try {
		({ createBashToolDefinition } = await import("@earendil-works/pi-coding-agent"));
	} catch {
		// outside Pi (tests): bash stays as it is
	}
	await registerAgentShellBash(pi, { shellPath: process.env.AGENT_SHELL || AGENT_SHELL, createBashToolDefinition });
}

// setupScratchpad makes the session's scratchpad on its first run and names it
// in the system prompt on every run. A folder it cannot make adds nothing.
export function setupScratchpad(pi, { root }) {
	pi.on("before_agent_start", (event, ctx) => {
		try {
			const sections = event?.systemPromptOptions?.sections;
			const session = safe(() => ctx.sessionManager.getSessionId());
			if (!sections || !session) return;
			const top = path.join(root, `pi-${process.getuid()}`);
			const dir = path.join(top, String(ctx.cwd || process.cwd()).replace(/\//g, "-"), String(session), "scratchpad");
			fs.mkdirSync(top, { recursive: true, mode: 0o700 });
			fs.chmodSync(top, 0o700);
			fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
			sections.scratchpad = [
				`Scratchpad directory: ${dir}`,
				"Use it for temporary files (intermediate results, scripts, outputs that don't belong in the project) instead of `/tmp` or other system temp directories.",
				"It belongs to this session. A reboot or routine cleanup can clear it, so anything the user will want to keep belongs somewhere durable instead.",
				"When you name a file in it to the user, write its complete absolute path.",
			].join("\n");
		} catch {
			// no scratchpad: the prompt stays as it was
		}
	});
}

// registerAgentShellBash registers Pi's bash tool with shellPath, marked so
// Fabric's nested pi.bash runs through the same shell. Fabric supplies the
// operations and the middleware passes them through unchanged.
export async function registerAgentShellBash(pi, { shellPath, createBashToolDefinition }) {
	try {
		if (typeof pi.registerTool !== "function" || typeof createBashToolDefinition !== "function") return;
		fs.accessSync(shellPath, fs.constants.X_OK);
		const options = { shellPath };
		const base = createBashToolDefinition(process.cwd(), options);
		const tool = {
			...base,
			execute: (id, params, signal, onUpdate, ctx) =>
				createBashToolDefinition(safe(() => ctx.cwd) || process.cwd(), options).execute(id, params, signal, onUpdate, ctx),
			[FABRIC_BASH_MIDDLEWARE]: { version: 1, options: { ...options }, wrapOperations: (local) => local },
		};
		pi.registerTool(tool);
	} catch {
		// no agent-shell or an unusable factory: Pi's own bash stays
	}
}

// setupAgentHooks registers the handlers. subagent: this is a pi-subagents
// child session, whose end runs the SubagentStop hooks instead of Stop.
export function setupAgentHooks(pi, { subagent }) {
	const hooks = loadManifest(process.env.AGENT_HOOKS_MANIFEST || DEFAULT_MANIFEST);
	if (!hooks) return;
	const byEvent = (event) => hooks.filter((h) => h.event === event);
	const postToolUse = byEvent("PostToolUse");
	const stopEvent = subagent ? "SubagentStop" : "Stop";
	const stop = byEvent(stopEvent);
	const userPromptSubmit = byEvent("UserPromptSubmit");

	// Per runtime: Pi calls the factory again for /new, /resume, /fork and
	// /reload, so a run never spans two of these.
	let runMessages = [];
	let personText = "";
	let turnId = null;
	const logged = new Set();

	const logOnce = (hook, what) => {
		if (logged.has(hook.name)) return;
		logged.add(hook.name);
		try {
			console.error(`agent-hooks: ${hook.name} (${hook.event}) ${what}`);
		} catch {
			// nothing left to tell
		}
	};

	const applies = (hook, ctx) => {
		const provider = hook.when?.piProvider;
		if (provider && safe(() => ctx.model.provider) !== provider) return false;
		if (hook.requires && !fs.existsSync(hook.requires)) return false;
		return true;
	};

	// run executes one hook and resolves with its outcome; it never rejects.
	// A failure the caller does not read as an answer is logged here.
	const run = async (hook, payload, ctx, okExit = [0]) => {
		const env = { ...process.env, AGENT_HOOKS_HARNESS: "pi" };
		if (payload.session_id) env.PI_SESSION_ID = payload.session_id;
		if (payload.transcript_path) env.PI_SESSION_FILE = payload.transcript_path;
		const cwd = safe(() => ctx.cwd) || process.cwd();
		const input = JSON.stringify(payload);
		if (hook.async) {
			startDetached(hook.command, input, env, cwd, (what) => logOnce(hook, what));
			return null;
		}
		const timeoutMs = hookTimeoutMs(hook);
		const result = await runCommand(hook.command, input, env, cwd, timeoutMs);
		if (result.error) logOnce(hook, `could not start: ${result.error}`);
		else if (result.timedOut) logOnce(hook, `timed out after ${timeoutMs} ms`);
		else if (!okExit.includes(result.code)) logOnce(hook, `exited ${result.code}: ${firstLine(result.stderr)}`);
		return result;
	};

	if (postToolUse.length > 0) {
		pi.on("tool_result", async (event, ctx) => {
			try {
				const toolName = CLAUDE_TOOL_NAMES[event.toolName] || String(event.toolName || "");
				const matched = postToolUse.filter((h) => matches(h.matcher, toolName) && applies(h, ctx));
				if (matched.length === 0) return undefined;
				const text = contentText(event.content);
				const payload = {
					...sessionFields(ctx),
					hook_event_name: "PostToolUse",
					tool_name: toolName,
					tool_input: event.input ?? {},
					tool_response: toolName === "Bash" ? { stdout: text, stderr: "", interrupted: false, isImage: false } : text,
					tool_use_id: event.toolCallId,
					harness: "pi",
				};
				const results = await Promise.all(matched.map((h) => run(h, payload, ctx)));
				const extra = results
					.filter((r) => r && r.code === 0)
					.map((r) => additionalContext(r.stdout))
					.filter(Boolean);
				if (extra.length === 0) return undefined;
				const patch = { content: [...(event.content || []), ...extra.map((text) => ({ type: "text", text }))] };
				if (event.structuredContent !== undefined) patch.structuredContent = event.structuredContent;
				return patch;
			} catch {
				return undefined;
			}
		});
	}

	if (userPromptSubmit.length > 0) {
		pi.on("input", async (event, ctx) => {
			try {
				const matched = userPromptSubmit.filter((h) => applies(h, ctx));
				if (matched.length === 0) return undefined;
				const idle = !event.streamingBehavior;
				if (!turnId) turnId = randomUUID();
				const payload = {
					...sessionFields(ctx),
					hook_event_name: "UserPromptSubmit",
					turn_id: turnId,
					prompt: String(event.text ?? ""),
					harness: "pi",
				};
				// One at a time, in manifest order: the first block wins, and a
				// later hook never sees a prompt an earlier one refused.
				for (const hook of matched) {
					const result = await run(hook, payload, ctx, [0, 2]);
					const reason = result && blockReason(result);
					if (reason === null) {
						if (result && result.code === 2) logOnce(hook, "exited 2 with nothing on stderr");
						continue;
					}
					if (idle) turnId = null;
					tell(ctx, reason);
					record(pi, reason);
					return { action: "handled" };
				}
				return undefined;
			} catch {
				return undefined;
			}
		});
	}

	if (stop.length > 0) {
		// After the gate above, so a refused prompt is never recorded.
		pi.on("input", (event, ctx) => {
			try {
				if (event.source !== "extension" && PERSON_MODES.has(safe(() => ctx.mode))) personText = String(event.text ?? "");
			} catch {
				// silent
			}
			return undefined;
		});

		pi.on("agent_end", (event) => {
			try {
				if (Array.isArray(event.messages)) runMessages.push(...event.messages);
			} catch {
				// silent
			}
		});

		pi.on("agent_settled", async (_event, ctx) => {
			try {
				const messages = runMessages;
				const person = personText;
				const id = turnId || randomUUID();
				runMessages = [];
				personText = "";
				turnId = null;
				const matched = stop.filter((h) => applies(h, ctx));
				if (matched.length === 0) return;
				const payload = {
					...sessionFields(ctx),
					hook_event_name: stopEvent,
					turn_id: id,
					stop_hook_active: false,
					last_user_message: person,
					last_assistant_message: lastText(messages, "assistant"),
					harness: "pi",
				};
				await Promise.all(matched.map((h) => run(h, payload, ctx)));
			} catch {
				// silent
			}
		});
	}
}

// loadManifest returns the hooks assigned to Pi's extension, or null when the
// manifest is missing, unreadable, or of a version this file does not know.
function loadManifest(file) {
	let manifest;
	try {
		manifest = JSON.parse(fs.readFileSync(file, "utf8"));
	} catch (err) {
		if (err?.code !== "ENOENT") console.error(`agent-hooks: cannot read ${file}: ${err?.message || err}`);
		return null;
	}
	if (!manifest || manifest.version !== MANIFEST_VERSION || !Array.isArray(manifest.hooks)) return null;
	return manifest.hooks.filter(
		(h) => h && h.harnesses?.pi === "extension" && typeof h.command === "string" && typeof h.event === "string",
	);
}

// sessionFields is the start of every payload. session_id comes first: the
// presence hooks read the first "session_id" in the raw text.
function sessionFields(ctx) {
	return {
		session_id: safe(() => ctx.sessionManager.getSessionId()) || "",
		transcript_path: safe(() => ctx.sessionManager.getSessionFile()) || "",
		cwd: safe(() => ctx.cwd) || process.cwd(),
	};
}

// matches applies a Claude hook matcher: none, "" or "*" match every tool,
// anything else is a regular expression the whole tool name must match.
export function matches(matcher, toolName) {
	if (!matcher || matcher === "*") return true;
	try {
		return new RegExp(`^(?:${matcher})$`).test(toolName);
	} catch {
		return matcher === toolName;
	}
}

// blockReason reads a UserPromptSubmit hook's answer: the reason the prompt is
// refused, or null to let it run. Refusals are Claude's {"decision":"block"},
// Codex's {"continue":false} (what `homelab codex budget gate` prints), or exit
// 2 with the reason on stderr. Exit 2 with an empty stderr is a failure, not a
// refusal, as in Codex.
export function blockReason(result) {
	if (result.timedOut || result.error) return null;
	if (result.code === 2) {
		const reason = result.stderr.trim();
		return reason || null;
	}
	if (result.code !== 0) return null;
	const answer = parseJSON(result.stdout);
	if (!answer || typeof answer !== "object") return null;
	if (answer.decision === "block") return String(answer.reason || "The prompt was blocked by a hook.");
	if (answer.continue === false) return String(answer.stopReason || answer.reason || "The prompt was blocked by a hook.");
	return null;
}

function additionalContext(stdout) {
	const answer = parseJSON(stdout);
	const text = answer?.hookSpecificOutput?.additionalContext;
	return typeof text === "string" && text.trim() ? text : "";
}

function parseJSON(text) {
	const trimmed = String(text || "").trim();
	if (!trimmed.startsWith("{")) return null;
	try {
		return JSON.parse(trimmed);
	} catch {
		return null;
	}
}

// tell shows a block reason: as a notice where Pi has a UI, else on stderr
// (print and JSON modes, where notify does nothing).
function tell(ctx, reason) {
	try {
		if (ctx?.hasUI) {
			ctx.ui.notify(reason, "error");
			return;
		}
	} catch {
		// fall through to stderr
	}
	try {
		console.error(reason);
	} catch {
		// nothing left to tell
	}
}

// record leaves a block reason in the transcript as a displayed message that
// starts no turn. T3's Pi adapter shows no notify that lacks an extension
// output turn to attach to, so without this a refused prompt could vanish
// there with no reason shown. The model sees the message on the next turn.
function record(pi, reason) {
	try {
		pi.sendMessage({ customType: MESSAGE_TYPE, content: reason, display: true }, { triggerTurn: false });
	} catch {
		// the notice or stderr still told the user
	}
}

function contentText(content) {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.filter((block) => block && block.type === "text" && typeof block.text === "string")
		.map((block) => block.text)
		.join("\n");
}

// lastText is the text of the last message with that role and some text in
// it; "" when the run has none.
function lastText(messages, role) {
	for (let i = messages.length - 1; i >= 0; i--) {
		const message = messages[i];
		if (message?.role !== role) continue;
		const text = contentText(message.content);
		if (text) return text;
	}
	return "";
}

function hookTimeoutMs(hook) {
	const seconds = Number(hook.timeout);
	return Math.round((Number.isFinite(seconds) && seconds > 0 ? seconds : DEFAULT_TIMEOUT_SECONDS) * 1000);
}

function firstLine(text) {
	return String(text || "").trim().split("\n")[0].slice(0, 200);
}

function safe(fn) {
	try {
		return fn();
	} catch {
		return undefined;
	}
}

// runCommand runs `/bin/sh -c command` in a process group of its own, so a
// timeout can kill everything the hook started. It resolves at exit or at the
// timeout, whichever comes first, and never rejects.
function runCommand(command, input, env, cwd, timeoutMs) {
	return new Promise((resolve) => {
		let stdout = "";
		let stderr = "";
		let done = false;
		let timer;
		const finish = (result) => {
			if (done) return;
			done = true;
			clearTimeout(timer);
			resolve({ code: null, stdout, stderr, timedOut: false, error: null, ...result });
		};
		let child;
		try {
			child = spawn("/bin/sh", ["-c", command], { cwd, env, detached: true, stdio: ["pipe", "pipe", "pipe"] });
		} catch (err) {
			finish({ error: err?.message || String(err) });
			return;
		}
		const collect = (current, chunk) =>
			current.length < MAX_OUTPUT_BYTES ? current + chunk.toString("utf8").slice(0, MAX_OUTPUT_BYTES - current.length) : current;
		child.stdout.on("data", (chunk) => {
			stdout = collect(stdout, chunk);
		});
		child.stderr.on("data", (chunk) => {
			stderr = collect(stderr, chunk);
		});
		child.on("error", (err) => finish({ error: err?.message || String(err) }));
		child.on("close", (code, signal) => finish({ code: code ?? (signal ? 128 : null) }));
		child.stdin.on("error", () => {});
		timer = setTimeout(() => {
			try {
				process.kill(-child.pid, "SIGKILL");
			} catch {
				// already gone
			}
			child.stdout.destroy();
			child.stderr.destroy();
			finish({ timedOut: true });
		}, timeoutMs);
		child.stdin.end(input);
	});
}

// startDetached starts an async hook in a session of its own and lets it
// outlive the handler, and Pi too; its output goes nowhere.
function startDetached(command, input, env, cwd, onError) {
	try {
		const child = spawn("/bin/sh", ["-c", command], { cwd, env, detached: true, stdio: ["pipe", "ignore", "ignore"] });
		child.on("error", (err) => onError(`could not start: ${err?.message || err}`));
		child.stdin.on("error", () => {});
		child.stdin.end(input);
		child.unref();
	} catch (err) {
		onError(`could not start: ${err?.message || err}`);
	}
}
