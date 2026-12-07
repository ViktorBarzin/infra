// Browser side of the friends' setup page. Talks only to Stremio
// (link.stremio.com, api.strem.io) and to the addons' own manifest URLs.
// The sign-in key lives in this module's memory and is logged out at the end.
import { planApply } from "./logic.mjs";

const API = "https://api.strem.io/api";
const LINK = "https://link.stremio.com/api/v2";
const POLL_MS = 3000;
const CODE_LIFETIME_MS = 5 * 60 * 1000;

const $ = (id) => document.getElementById(id);
let authKey = null;
let setup = null;
let plan = null;
let loaded = null; // { theirs, ours } read once per sign-in

async function stremio(method, body) {
  const res = await fetch(`${API}/${method}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    keepalive: method === "logout",
  });
  const json = await res.json();
  if (json.error) throw new Error(json.error.message || `Stremio said no to ${method}`);
  return json.result;
}

async function logout() {
  if (!authKey) return;
  const key = authKey;
  authKey = null;
  try {
    await stremio("logout", { type: "Logout", authKey: key });
  } catch {
    // The key may have expired already; nothing more to do.
  }
}

async function fetchManifest(transportUrl) {
  const res = await fetch(transportUrl, { signal: AbortSignal.timeout(25000) });
  if (!res.ok) throw new Error(`${new URL(transportUrl).host} answered ${res.status}`);
  return {
    transportUrl,
    transportName: "",
    manifest: await res.json(),
    flags: { official: false, protected: false },
  };
}

function show(id, on = true) {
  $(id).hidden = !on;
}

function say(id, text, tone = "") {
  const el = $(id);
  el.textContent = text;
  el.dataset.tone = tone;
  el.hidden = !text;
}

// --- Step 2: sign in with a code -------------------------------------------

async function startSignIn() {
  $("get-code").disabled = true;
  say("signin-msg", "");
  try {
    const res = await fetch(`${LINK}/create?type=Create`);
    const { result } = await res.json();
    if (!result?.success) throw new Error("Stremio did not give a code");
    $("code").textContent = result.code;
    $("qr").src = result.qrcode;
    $("approve").href = result.link;
    show("code-box");
    pollCode(result.code, Date.now() + CODE_LIFETIME_MS);
  } catch (err) {
    say("signin-msg", `Could not get a code: ${err.message}. Try again.`, "bad");
    $("get-code").disabled = false;
  }
}

async function pollCode(code, deadline) {
  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, POLL_MS));
    try {
      const res = await fetch(`${LINK}/read?type=Read&code=${encodeURIComponent(code)}`);
      const json = await res.json();
      if (json.result?.authKey) {
        authKey = json.result.authKey;
        show("code-box", false);
        say("signin-msg", "Signed in. Nothing is changed until you press Apply.", "good");
        $("get-code").hidden = true;
        await loadPlan();
        return;
      }
      // Error 101 means "not approved yet" (and also "expired"): keep waiting.
    } catch {
      // A failed poll is retried on the next tick.
    }
  }
  show("code-box", false);
  say("signin-msg", "The code expired. Press the button for a new one.", "bad");
  $("get-code").disabled = false;
}

// --- Step 3: show the plan, then apply -----------------------------------------

function renderList(listId, rows) {
  const ol = $(listId);
  ol.replaceChildren(
    ...rows.map(({ name, kind }) => {
      const li = document.createElement("li");
      li.textContent = name;
      if (kind) {
        li.className = kind;
        const tag = document.createElement("span");
        tag.className = "tag";
        tag.textContent = { added: "new", ours: "updated", moved: "yours, moved up", kept: "yours, kept" }[kind];
        li.append(" ", tag);
      }
      return li;
    }),
  );
}

const mode = () => document.querySelector('input[name="mode"]:checked').value;

function showMode() {
  show("free-box", mode() === "free");
  show("paid-box", mode() === "paid");
  if (loaded) renderPlan();
}

function renderPlan() {
  plan = planApply({ setup, ...loaded, mode: mode() });
  renderList("before", loaded.theirs.map((a) => ({ name: a.manifest.name })));
  renderList("after", plan.rows);
  show("lists");
  show("no-streams", !plan.streamsFound);
  $("apply").disabled = false;
}

async function loadPlan() {
  show("apply-box");
  show("apply-wait", false);
  say("apply-msg", "Reading your addons...");
  $("apply").disabled = true;
  try {
    const urls = [...setup.addons, setup.freeStreams].filter((a) => a.transportUrl).map((a) => a.transportUrl);
    const [{ addons: theirs }, ours] = await Promise.all([
      stremio("addonCollectionGet", { type: "AddonCollectionGet", authKey, update: true }),
      Promise.all(urls.map(fetchManifest)),
    ]);
    loaded = { theirs, ours };
    renderPlan();
    say("apply-msg", "");
  } catch (err) {
    say("apply-msg", `Could not read your addons: ${err.message}. Press Check again.`, "bad");
  }
}

async function apply() {
  $("apply").disabled = true;
  $("recheck").disabled = true;
  say("apply-msg", "Applying...");
  try {
    await stremio("addonCollectionSet", { type: "AddonCollectionSet", authKey, addons: plan.addons });
    await logout();
    loaded = null;
    show("lists", false);
    show("no-streams", false);
    show("apply-actions", false);
    say(
      "apply-msg",
      "Done. Open Stremio: the new addons show on all your devices within a minute. This page has signed out of your account.",
      "good",
    );
  } catch (err) {
    say("apply-msg", `Stremio refused the change: ${err.message}. Nothing was changed.`, "bad");
    $("apply").disabled = false;
    $("recheck").disabled = false;
  }
}

async function cancel() {
  await logout();
  loaded = null;
  show("apply-box", false);
  show("apply-wait");
  $("get-code").hidden = false;
  $("get-code").disabled = false;
  say("signin-msg", "Cancelled. Nothing was changed, and this page has signed out of your account.");
}

// --- Tooltips: hover on a computer, tap on a phone ----------------------------

function wireTips() {
  document.querySelectorAll(".tip").forEach((t) => {
    const place = () => t.classList.toggle("flip", t.getBoundingClientRect().left + 310 > window.innerWidth);
    t.addEventListener("mouseenter", place);
    t.addEventListener("focus", place);
    t.addEventListener("click", () => {
      place();
      t.focus();
    });
  });
}

async function main() {
  wireTips();
  setup = await (await fetch("./public-setup.json", { cache: "no-cache" })).json();
  const configure = new URL("/stremio/configure", setup.streamHost);
  configure.searchParams.set("template", setup.templateUrl);
  $("open-aio").href = configure.href;
  $("get-code").addEventListener("click", startSignIn);
  $("apply").addEventListener("click", apply);
  $("recheck").addEventListener("click", loadPlan);
  $("cancel").addEventListener("click", cancel);
  document.querySelectorAll('input[name="mode"]').forEach((r) => r.addEventListener("change", showMode));
  showMode();
  window.addEventListener("pagehide", logout);
}

main();
