// agent-hooks' extension for pi-subagents' child sessions. A foreground child
// runs inside the parent Pi's process and loads none of the parent's
// extensions, so the hooks of pi-extension.js would not reach it: a GPT child
// of a Claude parent would run on the shared Codex account ungated and
// unrecorded. t3-provision-users lists this file in each user's
// subagents.defaultSubagentOnlyExtensions (~/.pi/agent/settings.json), and it
// runs pi-extension.js in child mode, where a child's end is a SubagentStop.
//
// A background child runs in pi-subagents' runner (PI_SUBAGENT_CHILD=1), which
// also loads the ambient pi-extension.js; that copy acts as the child's there,
// so this one registers nothing and the hooks run once.
//
// Installed by the playbook beside pi-extension.js in
// /usr/local/libexec/agent-hooks. Tests: test_pi_extension.mjs.

import { setupAgentHooks } from "./pi-extension.js";

export default function agentHooksForSubagents(pi) {
	if (process.env.PI_SUBAGENT_CHILD === "1") return;
	setupAgentHooks(pi, { subagent: true });
}
