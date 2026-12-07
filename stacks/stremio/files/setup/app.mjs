// Browser side of the friends' setup page. Talks only to Stremio
// (link.stremio.com, api.strem.io) and to the addons' own manifest URLs.
// The sign-in key lives in this module's memory and is logged out at the end.
import { planApply } from "./logic.mjs";
import { BG, MSG, pickLang } from "./i18n.mjs";

const API = "https://api.strem.io/api";
const LINK = "https://link.stremio.com/api/v2";
const POLL_MS = 3000;
const CODE_LIFETIME_MS = 5 * 60 * 1000;

const $ = (id) => document.getElementById(id);
let authKey = null;
let setup = null;
let plan = null;
let loaded = null; // { theirs, ours } read once per sign-in
let lang = "en";
const EN = {}; // English as written in index.html, read once at start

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

const t = (key, e = "") => MSG[lang][key].replace("{e}", e);

/** Show message `key` in element `id`; an empty key hides it. The key is
 *  kept on the element so a language switch can rewrite the message. */
function say(id, key, tone = "", e = "") {
  const el = $(id);
  el.dataset.key = key;
  el.dataset.e = e;
  el.textContent = key ? t(key, e) : "";
  el.dataset.tone = tone;
  el.hidden = !key;
}

function setLang(next) {
  lang = next;
  document.documentElement.lang = lang;
  document.querySelectorAll("[data-i18n]").forEach((el) => {
    el.innerHTML = (lang === "bg" ? BG : EN)[el.dataset.i18n];
  });
  document.querySelectorAll("[data-lang]").forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.lang === lang)));
  document.querySelectorAll(".msg").forEach((el) => {
    if (el.dataset.key) el.textContent = t(el.dataset.key, el.dataset.e);
  });
  $("qr").alt = t("qrAlt");
  if (loaded) renderPlan();
  try {
    localStorage.setItem("lang", lang);
  } catch {
    // Private browsing can refuse storage; the choice then lasts this visit.
  }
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
    say("signin-msg", "codeFail", "bad", err.message);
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
        say("signin-msg", "signedIn", "good");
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
  say("signin-msg", "codeExpired", "bad");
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
        tag.textContent = t(kind);
        li.append(" ", tag);
      }
      return li;
    }),
  );
}

const mode = () => document.querySelector('input[name="mode"]:checked').value;

const bulgarian = () => $("bg-audio").checked;

function showMode() {
  show("free-box", mode() === "free");
  show("paid-box", mode() === "paid");
  const configure = new URL("/stremio/configure", setup.streamHost);
  configure.searchParams.set("template", bulgarian() ? setup.bulgarianTemplateUrl : setup.templateUrl);
  $("open-aio").href = configure.href;
  if (loaded) renderPlan();
}

function renderPlan() {
  plan = planApply({ setup, ...loaded, mode: mode(), bulgarian: bulgarian() });
  renderList("before", loaded.theirs.map((a) => ({ name: a.manifest.name })));
  renderList("after", plan.rows);
  show("lists");
  show("no-streams", !plan.streamsFound);
}

async function loadPlan() {
  show("apply-box");
  show("apply-wait", false);
  say("apply-msg", "reading");
  $("apply").disabled = true;
  try {
    const urls = [
      ...setup.addons.filter((a) => a.transportUrl).map((a) => a.transportUrl),
      setup.freeStreams.transportUrl,
      setup.freeStreams.bulgarianUrl,
    ];
    const [{ addons: theirs }, ours] = await Promise.all([
      stremio("addonCollectionGet", { type: "AddonCollectionGet", authKey, update: true }),
      Promise.all(urls.map(fetchManifest)),
    ]);
    loaded = { theirs, ours };
    renderPlan();
    say("apply-msg", "");
    $("apply").disabled = false;
  } catch (err) {
    say("apply-msg", "readFail", "bad", err.message);
  }
}

async function apply() {
  $("apply").disabled = true;
  $("recheck").disabled = true;
  say("apply-msg", "applying");
  try {
    await stremio("addonCollectionSet", { type: "AddonCollectionSet", authKey, addons: plan.addons });
    await logout();
    loaded = null;
    show("lists", false);
    show("no-streams", false);
    show("apply-actions", false);
    say("apply-msg", "done", "good");
  } catch (err) {
    say("apply-msg", "refused", "bad", err.message);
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
  say("signin-msg", "cancelled");
}

// --- Tooltips: hover on a computer, tap on a phone ----------------------------

// Delegated, because a language switch replaces the tooltip elements.
function wireTips() {
  const place = (e) => {
    const t = e.target.closest?.(".tip");
    if (t) t.classList.toggle("flip", t.getBoundingClientRect().left + 310 > window.innerWidth);
    return t;
  };
  document.addEventListener("mouseover", place);
  document.addEventListener("focusin", place);
  document.addEventListener("click", (e) => place(e)?.focus());
}

async function main() {
  wireTips();
  document.querySelectorAll("[data-i18n]").forEach((el) => {
    EN[el.dataset.i18n] ??= el.innerHTML;
  });
  let saved = null;
  try {
    saved = localStorage.getItem("lang");
  } catch {
    // No storage: fall back to the link and the browser language.
  }
  setLang(pickLang({ param: new URLSearchParams(location.search).get("lang"), saved, browser: navigator.languages ?? [] }));
  document.querySelectorAll("[data-lang]").forEach((b) => b.addEventListener("click", () => setLang(b.dataset.lang)));
  setup = await (await fetch("./public-setup.json", { cache: "no-cache" })).json();
  $("get-code").addEventListener("click", startSignIn);
  $("apply").addEventListener("click", apply);
  $("recheck").addEventListener("click", loadPlan);
  $("cancel").addEventListener("click", cancel);
  document.querySelectorAll('input[name="mode"]').forEach((r) => r.addEventListener("change", showMode));
  $("bg-audio").addEventListener("change", showMode);
  showMode();
  window.addEventListener("pagehide", logout);
}

main();
