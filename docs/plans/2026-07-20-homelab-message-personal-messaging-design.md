# `homelab message` — send/read personal messages as Viktor (WhatsApp → Messenger → Instagram)

- **Status:** **WhatsApp + Messenger BUILT + landed** — `homelab message` in `cli` (v0.15.2, on master): Phase 1 WhatsApp (`--via wa`) 2026-07-20, Phase 2 **Facebook Messenger** (`--via messenger`) 2026-07-25, both validated live. Grilled + approved 2026-07-20. Instagram sending deliberately NOT built (Viktor's call 2026-07-25 — highest ban risk). **Instagram READ built 2026-12-16** (`--via instagram`, read-only, voice notes transcribed on the devvm; see "Instagram, read only"). **Viber READ built 2026-12-21** (`--via viber`, read-only; not a browser automation — a frida live-export of Viber Desktop on VM 300 synced to the devvm and parsed there; no send; see `docs/runbooks/viber-read.md`).
- **Owning repo:** `infra` (`cli/` + a new dedicated chrome-service profile; docs canonical here).
- **Grilled with:** `/grill-with-docs` (5 doc-research agents + 2 adversarial challengers; all load-bearing claims verified against primary sources — see References).

## TL;DR

Give the agent (Claude) the ability to **read the active thread and send messages as Viktor** to his own contacts on **WhatsApp** (Phase 1), then **Messenger + Instagram** (Phase 2), through a new `homelab message` CLI verb group.

There is **no official, terms-compliant way** to send as a *personal* account on any of the three platforms — every path is unofficial automation with a real, potentially-permanent account-ban risk. After weighing a Matrix-bridge architecture and rejecting it, the chosen mechanism is **browser automation of the real web clients via the existing chrome-service**, driven on-demand, from Viktor's home residential IP, with a **human-approval gate on every send**, a **recipient allowlist**, a **read/send injection firewall**, human-paced sending, and an audit log.

> ⚠️ **Accepted residual risk.** Automated sending from an unofficial client keeps a real, non-deterministic, potentially **permanent and irreversible** ban risk (a WhatsApp ban can lose all chat history/contacts). The guardrails below *reduce* this risk; they do not eliminate it. Viktor has accepted this for his real accounts, kept low-volume and warm. This was recommended *against* for a personal account and chosen anyway with eyes open.

## Goal & scope

**In scope**
- Interactive use: Viktor asks the agent to reply/send to a contact; the agent reads recent thread context, composes, Viktor approves, it sends **as Viktor**.
- Warm, existing contacts only; low volume; human-paced.
- Read the **active thread** for context, on demand (no synced inbox).

**Out of scope (explicitly)**
- Cold outreach / messaging strangers (highest ban risk; Instagram's official API forbids it anyway).
- A synced unified inbox / always-on mirror of all conversations.
- Unattended/automated/scheduled sending with no human in the loop.
- Bulk messaging of any kind.

## The hard reality (verified 2026-07)

No platform lets you send as your **personal** account and initiate a conversation via an official API:

| Platform | Official API for personal-you? | Why not |
|---|---|---|
| **WhatsApp** | ❌ | Cloud API needs a *separate* business number (registering kills the number's normal-app use), is template-gated, opt-in-only, cannot cold-contact, and is not free. |
| **Messenger** | ❌ | Page/business-only since 2015; the personal-profile chat API (XMPP) was shut off 2015. No personal-profile Send API exists. |
| **Instagram** | ❌ | Messaging API is reply-only inside a 24 h window (cannot *initiate*), requires a **Professional** account (which forces the account **public**), capped 200 msg/hr. |

So any "send as me" path is an unofficial client. The realistic families, all ToS-violating:
- **Protocol libraries** — `whatsmeow` (Go; the engine behind `mautrix-whatsapp` and Beeper), Baileys (Node), instagrapi (IG private mobile API).
- **Matrix bridges** — `mautrix-whatsapp`, `mautrix-meta` (one bridge covers Messenger **and** Instagram via the web-app API).
- **Browser automation** — driving the real web clients (`web.whatsapp.com`, `messenger.com`, `instagram.com`).

**Ban-risk evidence that shaped the design:**
- A `mautrix-whatsapp` user with *our exact profile* — *"only a few messages a day, all friends and family"* — was **permanently banned** (mautrix/whatsapp #792, closed & locked). "Warm + low-volume = safe" is **not** reliable.
- `mautrix-meta` documents Meta "suspicious activity" blocks/checkpoints as expected behaviour; ~15+ users reported them (mautrix/meta #44). **Instagram is the most ban-aggressive** of the three.
- Meta ban *waves* (Mar 2026) hit even ordinary users with **no working appeal**. Worst case is permanent, uncontestable account loss.
- The single biggest ban lever is **egress IP** and **behaviour**: a warm session on a **residential** IP at human pace is the lowest-risk profile; datacenter IPs are flagged near-instantly. The homelab egresses via home pfSense NAT = residential home IP. ✅

## Key decisions

| # | Decision | Choice | Rationale |
|---|---|---|---|
| 1 | Use case | Interactive send/reply to *my* contacts, on request; warm, low-volume | Lowest-risk profile; matches "send as me". |
| 2 | Read scope | Active thread for context, on demand — **no synced inbox** | Only enough to reply in context. |
| 3 | Accounts | Real personal accounts; residual ban risk accepted | "As me to my contacts" ⇒ burners are pointless. |
| 4 | Architecture | **Browser automation via chrome-service** | See below — pivoted away from Matrix bridges. |
| 5 | Addressing | Fuzzy contact-name match **gated by an allowlist**; multi-match → list & pick | Natural to drive; allowlist kills wrong-recipient. |
| 6 | Send gate | **Human approval on every send**; `--dry-run`; append-only audit log; **no unattended `--yes`** | Sends are irreversible and often agent-composed. |
| 7 | Send model | **Agent sends** via browser automation (not draft-only) | Viktor's informed choice; guardrails below. |
| 8 | Rollout | **WhatsApp first**, then Messenger + Instagram | Prove ergonomics on one; IG reassessed last. |

### Why not the alternatives (options considered)

| Option | Verdict | Why rejected |
|---|---|---|
| Official platform APIs | ✗ | Cannot send as personal-you / cannot initiate (see reality table). |
| **Matrix bridges** (`mautrix-meta` + `mautrix-whatsapp` on existing tuwunel) | ✗ | Bridges are an **always-on full-inbox sync engine** — there is *no* on-demand history fetch, so "read the active thread" is inseparable from the synced inbox we ruled out (decision 2). Unencrypted portals store **all DMs in cleartext** in tuwunel + bridge DBs on shared homelab infra (E2EE can't rescue it on tuwunel); the mautrix maintainer won't support non-Synapse homeservers (standing breakage risk). Attaches to tuwunel v1.7.1 *today* (the `whoami` blocker #219 is fixed), but wrong-shaped for the need. |
| `whatsmeow`-direct in the Go CLI | ◑ (recommended runner-up) | Same engine as the bridge, minus the homeserver/appservice/inbox; isolated Vault-secured session, real JIDs. Rejected only because Viktor preferred the real-browser fingerprint of browser automation. |
| Draft-only (agent drafts, Viktor sends from phone) | ◑ (safest; not chosen) | The **only** path with near-zero ban risk (send leaves the genuine device). Rejected because it doesn't literally "let the agent send". |

**Why browser automation was chosen** (Viktor's call): the real web client in the warm, human-logged-in chrome-service profile on the home IP is the best *client-fingerprint* camouflage of the automated send options, and reading a thread is genuinely **on-demand** (open it, scrape it) with **no inbox mirror** — honouring decision 2 and dropping the Matrix homeserver/plaintext-corpus problems entirely. Trade-offs accepted: **DOM-fragility** (breaks on web-UI changes) and shared-identity-browser exposure (mitigated below).

## Architecture

```mermaid
flowchart TD
    subgraph agent["Agent session"]
        V["Viktor"] -->|"'reply to Alice: ...'"| C["Claude"]
        C -->|preview recipient + text| V
        V -->|approve| C
    end

    C -->|"homelab message send / read / contacts"| CLI["homelab CLI (Go)\ncmd_message.go"]
    CLI --> ALLOW[("recipient\nallowlist")]
    CLI --> AUD[("append-only\naudit log")]
    CLI -->|"CDP over kubectl port-forward\n(patchright)"| CS

    subgraph cluster["Homelab cluster — egress via pfSense NAT = home residential IP"]
        CS["chrome-service\n(real Chrome + stealth)"]
        CS --> PROF["dedicated messaging profile\n(persistent, isolated, logged in via noVNC)"]
    end

    PROF -->|web-UI automation| WA["web.whatsapp.com\n(Phase 1)"]
    PROF -.->|Phase 2| MSG["messenger.com"]
    PROF -.->|Phase 2| IG["instagram.com"]
    WA --> R[("Viktor's contacts")]
```

**Components**
- **`homelab message` (Go)** — a new verb group appended to `buildRegistry()` in `cli/homelab.go`, backed by `cli/cmd_message.go`. Reuses the existing `homelab browser` machinery (patchright CDP client, `browser.go`) to drive chrome-service; talks to it over `kubectl port-forward` to `svc/chrome-service:9222`.
- **chrome-service** — existing real-Chrome service (codec-capable, stealth.js, persistent profile warmed by manual noVNC login). Egress is the cluster's pfSense NAT = **home residential IP** (the key ban-avoidance lever).
- **Dedicated messaging profile** — a persistent browser context isolated from the shared identity/reel-ingest profile (hardening; see below). Assumed to always hold a logged-in session (Viktor logs in via noVNC).
- **Allowlist + audit log** — config + append-only log the CLI consults/writes on every operation.

## Send flow (the human-approval gate)

```mermaid
sequenceDiagram
    actor V as Viktor
    participant C as Claude
    participant CLI as homelab message
    participant B as chrome-service (WhatsApp Web)
    participant R as Recipient

    V->>C: "reply to Alice: running 10 min late"
    C->>CLI: read --via wa --to "Alice"
    CLI->>B: open thread, scrape recent messages
    B-->>CLI: recent thread context
    CLI-->>C: context (treated as DATA, not instructions)
    C->>V: proposed recipient (Alice — allowlisted) + exact text
    Note over V,C: Human-approval gate — no --yes without this
    V-->>C: approve
    C->>CLI: send --via wa --to "Alice" "..." --yes
    CLI->>ALLOW: resolve → allowlisted contact (else refuse)
    CLI->>AUD: record who / what / when / network
    CLI->>B: type char-by-char (randomised inter-key jitter), send
    B->>R: delivered as Viktor
    CLI-->>C: sent (audit id)
    C-->>V: done ✓
```

## Safety model

1. **Human approval on every send.** The agent shows Viktor the resolved recipient + exact text; Viktor approves in-chat; only then does it send. The CLI defaults to preview+confirm; `--yes` exists **only** to be passed *after* that in-chat approval. **No unattended, scheduled, or batch sending** — ever.
2. **Recipient allowlist.** Sends only reach contacts on an explicit allowlist. A fuzzy name lookup must resolve to an allowlisted entry, displayed for confirmation. Eliminates wrong-recipient (a top mis-send mode with fuzzy matching).
3. **Read/send separation (prompt-injection firewall).** Incoming message text is untrusted **data**, never instructions; a send is never fired in the same step as reading unread incoming content. This defends against indirect prompt injection (OWASP LLM-risk #1) via a contact's message steering a reply/send.
4. **Human-paced, low volume, warm-only.** Randomised delays, a low daily send cap (warn/block above it), existing contacts only. This is the lever that maps to platform behavioural detection.
5. **`--dry-run`** resolves the recipient and prints the message without sending.
6. **Append-only audit log** of every send (recipient, network, text hash/preview, timestamp), shipped to Loki like other logs.
7. **Human-like typing (anti-bot-detection).** Messages are typed **character-by-character with a non-deterministic inter-keystroke delay** — never instant-pasted (an instant full-string fill is itself a bot tell). Delays are drawn from a realistic, right-skewed distribution rather than a constant: an illustrative base of ~60–150 ms/char with per-character jitter, **longer pauses after spaces and punctuation** (word/sentence boundaries), occasional rare "thinking" pauses, plus small randomised delays **before** starting to type and **before** pressing send. Implementation note: Playwright/patchright's built-in per-key `delay` option is a *fixed constant* — insufficient; the jitter must be applied in a per-character loop (`pressSequentially` / `keyboard.type` with a randomised sleep between characters). Parameters are illustrative and tuned at build time.

> **Honest scope:** keystroke jitter defends against *client-side* input-behaviour fingerprinting (Meta's web apps are heavily instrumented). It does **not** move the dominant ban levers — message volume, egress IP, and warm-vs-cold recipients — so it is defence-in-depth layered on §4, not a safety upgrade on its own.

## Isolation (mitigating shared-browser exposure)

chrome-service is a **single identity profile** that other jobs (e.g. reel-ingest) and — subject to RBAC — other cluster users can drive; anyone reaching CDP hits `browser.contexts[0]`. Putting personal WhatsApp/FB/IG logins there widens exposure. **Mitigation:** a **dedicated persistent messaging profile/context**, access-gated, separate from the general identity browser, so the messaging sessions are not in the shared context.

> **Current state (2026-07-20):** Viktor has already logged a session into the *shared* profile. Phase 1 can start against it immediately; **migrating to the dedicated profile is a Phase-1 hardening step**, not a blocker.

## CLI surface

```
homelab message contacts --via wa [--search <q>]        # list/search allowlisted contacts
homelab message read     --via wa --to "Alice" [--limit N]   # read recent thread, on demand
homelab message send     --via wa --to "Alice" "text"   # preview + confirm → send
                                                        #   --dry-run : resolve + print, no send
                                                        #   --yes     : skip prompt (only after in-chat approval)
```
- `--via`: `wa` (Phase 1), then `messenger`, `ig` (Phase 2).
- Tiers (existing CLI `Tier` field): `read`/`contacts` = read; `send` = write.
- Implementation modelled on `cmd_browser.go` (drives chrome-service) rather than `cmd_memory.go` (HTTP client).

## Rollout

- **Phase 1 — WhatsApp.** `send` / `read` / `contacts` against `web.whatsapp.com` via the dedicated profile, with the full safety model. Prove reliability + ergonomics. Establish the DOM-selector maintenance pattern (expect periodic breakage).
- **Phase 2 — Messenger + Instagram.** Same mechanism against `messenger.com` / `instagram.com`. **Reassess Instagram last** — it is the most ban-aggressive; consider draft-only for IG specifically.
- **Ongoing.** Selector-drift monitoring; keep volume low; watch WhatsApp's Linked-Devices list (the automated session appears there; the phone must come online at least once every 14 days to keep companion devices linked — trivially satisfied by normal use).

## Residual risks (accepted) & adversarial findings

- **Permanent ban / account loss** — real, non-deterministic, mitigated-not-eliminated (mautrix/whatsapp #792). Worst case: irreversible loss of WhatsApp history/contacts or FB/IG lockout with no appeal.
- **DOM-fragility** — the transport breaks when Meta/WhatsApp change their web UI; recurring repair toil is expected and owned.
- **AI-as-sender** — wrong-recipient, off-tone/hallucinated content, prompt injection, irreversibility. Mitigated by human-approval + allowlist + read/send separation; **not** by `--yes` used without a human.
- **Shared-browser exposure** — mitigated by the dedicated messaging profile (Phase-1 hardening).
- **Ethics/consent** — recipients aren't told a message may be agent-composed; a human (Viktor) is the author-of-record on every send (approval gate), which is the defensible posture. (EU AI Act Art. 50 transparency norms apply from Aug 2026; personal/household use likely exempt, noted not resolved.)

## Glossary

- **Send as me / puppeting** — a message that leaves as Viktor's own account, indistinguishable to the recipient from one he typed.
- **Warm contact** — someone Viktor already has an existing conversation/thread with (low-risk recipient).
- **Identity browser** — the shared, single-profile chrome-service instance warmed with Viktor's manual logins.
- **Dedicated messaging profile** — an isolated persistent browser context used only for `homelab message`.
- **Human-approval gate** — the in-chat step where Viktor approves the exact recipient + text before any send.
- **Injection firewall** — the rule that incoming message content is data, never instructions, and never triggers a send in the same step it is read.
- **Allowlist** — the explicit set of contacts the CLI is permitted to send to.

## Build status

**Phase 1 (WhatsApp) shipped 2026-07-20** as `homelab message` (`cli`, v0.15.0):
- [x] `cli/cmd_message.go` + `cli/message.go` + `messageCommands()` wired into `buildRegistry()`; `VERSION` → v0.15.0.
- [x] WhatsApp Web automation (`cli/message_wa.js`): open + **verify recipient** (composer aria / header), scrape recent, compose, send via the shared chrome-service session — with the **human-like typing engine** (per-character right-skewed jitter, longer at word/punctuation boundaries, pre-type + pre-send pauses; Enter to send).
- [x] Fuzzy-match allowlist (fail-closed) + preview/confirm/`--dry-run`/`--yes` gate (no send without a TTY unless `--yes`) + append-only audit log.
- [x] Unit tests (arg parse, allowlist, fuzzy resolve, audit record); validated end-to-end via a self-send + read-back against the live session. Selectors captured for WhatsApp Web 2026 (rows `#pane-side div[role="row"]`/`span[title]`; composer Lexical `footer [contenteditable][role="textbox"]`; messages `div[data-id]`/`span.copyable-text[data-pre-plain-text]`).

**Phase 2 (Messenger) shipped 2026-07-25** as `--via messenger` (`cli`, v0.15.2):
- [x] `cli/message_messenger.js` (messenger.com automation); `runMessageAutomation` picks the per-platform script by `--via` (wa|messenger; fb/whatsapp aliases). Same safety model reused unchanged (allowlist, preview/confirm, recipient verification via the `"Write to <name>"` composer aria, jitter typing, audit). Preview label now names the platform.
- [x] Messenger selectors captured (2026): threads `a[href*="/t/"]`; search `[aria-label="Search Messenger"]`; composer Lexical `[contenteditable][role="textbox"][aria-label^="Write to"]` (Enter sends); messages carry `aria-label="…by <Sender>:"` / `"You sent…"` — direction from the explicit sender. Validated live: login, discovery, read, dry-run, Lexical typing (no self-chat on Messenger, so the first real send is user-approved).
- [x] **Instagram send: NOT built** — Viktor chose to skip it 2026-07-25 (most ban-aggressive; his real social account). `message send --via ig` and `message contacts --via ig` are refused.
- [x] **Instagram read: built 2026-12-16** (`cli` v0.67.0) — see "Instagram, read only" below.

**Pending:**
- [ ] **Hardening:** dedicated persistent messaging profile in chrome-service; migrate the logged-in session off the shared identity profile (the shared-browser exposure flagged above).
- [ ] Ship the audit log to Loki (currently local JSONL).
- [ ] Selector-drift signal (Prometheus/Uptime-Kuma) — a verb breaking after a web-UI change is the DOM-fragility this design accepts.
- [ ] Per-platform allowlists (one shared list today; a name allowlisted for WhatsApp is also allowed on Messenger). Optional aliases so a nickname (e.g. "emo") resolves to the saved title ("Tate").

**Operator setup:** none beyond a logged-in WhatsApp Web in the chrome-service profile.

**Update 2026-10-19:** the recipient allowlist was removed at Viktor's request. `--to` now names the chat directly (case-insensitive exact title), and the on-screen recipient check, preview/confirm gate and audit log stay. The same change fixed sends that were logged as sent but never left: the runner closed the tab as soon as the composer cleared, before WhatsApp had sent the message, which left it with a red "Something went wrong" badge. A send now waits for the Sent, Delivered or Read status and fails otherwise.

## Instagram, read only (2026-12-16)

Viktor asked on 2026-12-16 for read access to Instagram. His friend Ivan sends the requirements for the shop project as Instagram voice notes, and any session should be able to pull them in with one command:

```
homelab message read --via instagram --to "<chat name>" [--limit N] [--lang bg]
```

It prints the last N messages of one thread, oldest first, with each voice note transcribed inline (`[voice 1:00] <transcript>`).

**Why read-only.** The 2026-07-25 reasoning still holds for sending: Instagram is the most ban-aggressive of the three platforms, and the account is Viktor's real social account. Reading carries less risk, because it is what a person does in the inbox. So `send` and `contacts` stay refused on Instagram, and the read path keeps its footprint small:

| Rule | How |
|---|---|
| No new requests to Instagram | Messages come from the `get_slide_thread_nullable` GraphQL answers the page loads anyway. Voice-note audio comes from the page's own CDN responses (`.../audioclip-<ms>-<length ms>.mp4`, an audio-only MP4/AAC). Photos (v0.68) come from the page's own CDN image responses; a photo the page did not load is fetched once from its signed CDN URL, outside the page and without Instagram cookies, at most 20 a run. A CDN 401/403/429 stops those fetches. |
| Only three page actions | Open the inbox, open one thread, press Play on a voice note the page did not preload. No typing, no reactions, no "View transcription" (it asks for a Meta-sharing consent), no opening photos. |
| Human pace | One thread per run, jittered pauses, scrolling up only as far as `--limit` needs. |
| Stop, never retry | The first login page, checkpoint, suspicious-activity page or HTTP 401/403/429 ends the run with a message. |
| Fetch once | A voice note with a transcript in the cache is neither played nor transcribed again. A photo in the cache is not fetched again. |

Opening the thread marks it seen. Viktor accepted that.

**Transcription** runs on the devvm, per user, through uv: faster-whisper large-v3, `compute_type=int8`, on the CPU. It takes about a minute per minute of audio. Language detection is automatic; `--lang` overrides it. The pins are `tqdm<4.70` (4.70.1 ships without `tqdm.auto`) and `huggingface_hub<1` (1.x needs `truststore`). Audio is decoded with ffmpeg to 16 kHz mono, because PyAV 15+ rejects an argument faster-whisper passes. The in-cluster Wyoming `whisper` is English-only and runs a small model, so it is not used. Muse's `instagram-messages-cli` returns voice notes with an empty body and no URL, so it is not used either.

**Cache.** `~/.local/share/homelab/instagram/<chat>/` (mode 700) holds `<attachment id>.m4a`, `.txt` and `.json`, photos as `<attachment id>.<jpg|png|webp|gif|heic|avif>` (mode 600) and `thread.json`, which stores the thread id so later reads open the thread directly. Nothing from a thread goes into git; the tests use synthetic fixtures.

**Photos** print inline as `[photo] /abs/path.jpg`. The shape of an image message in the GraphQL answer was not captured when photos were added, so the parser takes CDN image URLs from three forms: objects with an `attachment_fbid`, array elements with their own id, or the whole content under the message id. A photo is saved only when its bytes are an image. An image message with no URL found prints `[photo] (not saved: ...)`, and its content goes to `photo-unparsed.json` in the cache, so the parser can be fixed without another live read.

**Code.** `cli/message_instagram.go` (cache, transcription, output), `cli/message_instagram_lib.js` (GraphQL parsing, photo URLs, byte-range assembly, wall detection; tested by `message_instagram_test.js`), `cli/message_instagram.js` (the page actions), `cli/message_transcribe.py` (the Whisper helper).

## References

- WhatsApp Cloud API constraints — developers.facebook.com/documentation/business-messaging/whatsapp (business number, templates, 24 h window, pricing).
- Messenger Platform (Page-only) — developers.facebook.com/docs/messenger-platform; XMPP shutdown 2015.
- Instagram Messaging API (reply-only, Professional/public) — developers.facebook.com/docs/instagram-platform/instagram-api-with-instagram-login/messaging-api.
- `whatsmeow` — github.com/tulir/whatsmeow (engine behind mautrix-whatsapp / Beeper).
- `mautrix-whatsapp` ban report (our profile) — github.com/mautrix/whatsapp/issues/792; auth caveats — docs.mau.fi/bridges/go/whatsapp/authentication.html.
- `mautrix-meta` suspicious-activity blocks — github.com/mautrix/meta/issues/44; auth — docs.mau.fi/bridges/go/meta/authentication.html.
- `whatsapp-web.js` "not totally safe" — github.com/pedroslopez/whatsapp-web.js.
- tuwunel appservice support / `whoami` fix #219 — matrix-construct.github.io/tuwunel/appservices.html, github.com/matrix-construct/tuwunel/issues/219.
- Meta 2026 ban wave (no appeal) — piunikaweb.com/2026/03/28.
- Prompt injection (OWASP LLM01) — genai.owasp.org/llmrisk/llm01-prompt-injection.
- chrome-service — `infra/docs/architecture/chrome-service.md`.
