"use strict";
// The Assistant column. This file and Assistant.swift are the same in PhotoCatalog, BackupManager and AudioManager: change all three together.
// What the model can do in an app is in its assistant-tools.js, which calls Assistant({ … }) once:
//   noun, intro, examples, sent   texts: what it is asked about, the first lines, examples to click, what goes to the service
//   tools       [{ name, description, input_schema, doing(input), run(input, prepared) }]; one that changes something also has
//               prepare(input) (checks it, and counts by itself) and ask(prepared) (html): it runs only after a click on Do it
//   system()    what the model is told; made once for a conversation
//   request(what, body)   asks the app for assistant/<what>, without a time limit
//   ready()     before a message is sent; changed()  after a change; where()  what is open now; keep(on)  saves whether the column is shown
// window.chat is what the page's buttons and the app's menu use.

function Assistant(app) {
  const MAX_STEPS = 30, $ = id => document.getElementById(id);
  const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const CHAT = { on: false, set: null, setup: false, err: "", log: [], msgs: [], system: null, busy: false, run: 0, ask: null, last: Promise.resolve() };

  // ---------- who answers ----------

  // Each: the request, the answer ({ text, calls: [{ id, name, input, bad }], cut, refused }, and what of it is kept), and the results of the tools. Messages are only ever added.
  const SERVICES = {
    // Claude Code takes a text and answers by a schema: the tools are in its instructions, and the conversation goes as JSON, so that nothing in a file's name passes for a message
    cli: {
      body: () => ({ system: `${CHAT.system}\n\nYou get the conversation so far as JSON and give its next message: "say" is what the person reads (empty if there is nothing to say), "calls" the tools to use now, each with its input as JSON text. Their results come in the next request. Without calls, your turn ends. Never say that something was done before its result says so.\n\nThe tools, with the schema of their input:\n${app.tools.map(t => `${t.name}: ${t.description}\n${JSON.stringify(t.input_schema)}`).join("\n\n")}`,
        prompt: JSON.stringify(CHAT.msgs), schema: { type: "object", additionalProperties: false, required: ["say", "calls"], properties: { say: { type: "string" }, calls: { type: "array", items: { type: "object", additionalProperties: false, required: ["name", "input"], properties: { name: { type: "string" }, input: { type: "string", description: "The input, as JSON text" } } } } } } }),
      read: r => ({ keep: { role: "assistant", say: r.say, calls: r.calls }, text: r.say || "", calls: (r.calls || []).map((c, i) => { try { return { id: i, name: c.name, input: JSON.parse(c.input || "{}") }; } catch { return { id: i, name: c.name, bad: true }; } }) }),
      results: l => [{ role: "results", results: l.map(x => ({ call: x.id, error: x.error, result: x.text })) }],
    },
    // A model on this Mac (Ollama, LM Studio…) or another service: OpenAI's chat completions, which most of them take
    openai: {
      body: () => ({ tools: app.tools.map(({ name, description, input_schema }) => ({ type: "function", function: { name, description, parameters: input_schema } })), messages: [{ role: "system", content: CHAT.system }, ...CHAT.msgs] }),
      read: r => { const c = r.choices?.[0], m = c?.message || {};
        return { keep: m.content || m.tool_calls?.length ? { role: "assistant", content: m.content ?? null, ...(m.tool_calls?.length ? { tool_calls: m.tool_calls } : {}) } : null, refused: c?.finish_reason === "content_filter", cut: c?.finish_reason === "length", text: m.content || "",
          calls: (m.tool_calls || []).map(t => { try { return { id: t.id, name: t.function.name, input: JSON.parse(t.function.arguments || "{}") }; } catch { return { id: t.id, name: t.function?.name, bad: true }; } }) }; },
      results: l => l.map(x => ({ role: "tool", tool_call_id: x.id, content: (x.error ? "Error: " : "") + x.text })),
    },
  };

  // ---------- the conversation ----------

  async function send(text) {
    const run = ++CHAT.run, msgs = CHAT.msgs, say = (kind, text) => { const e = { kind, text }; CHAT.log.push(e); draw(); return e; }, gone = () => run !== CHAT.run;
    CHAT.busy = true; say("me", text);
    try {
      await app.ready?.();
      CHAT.system = CHAT.system || app.system();
      const sv = SERVICES[CHAT.set.kind], now = new Date(), two = n => String(n).padStart(2, "0");
      msgs.push({ role: "user", content: `${text}\n\n(Today is ${now.getFullYear()}-${two(now.getMonth() + 1)}-${two(now.getDate())}. ${app.where()})` });
      for (let step = 0; ; step++) {
        if (step === MAX_STEPS) { say("error", "It took too many steps: ask again, more precisely."); break; }
        const r = sv.read(await app.request("send", sv.body()));
        if (gone()) return;
        if (r.refused) { say("error", "The service declined to answer this."); break; }
        if (r.keep) msgs.push(r.keep);
        if (r.text.trim()) say("it", r.text.trim());
        if (!r.calls.length) { if (r.cut) say("error", "The answer was cut off: it was too long."); else if (!r.text.trim()) say("error", "The service gave no answer."); break; }
        const out = [];
        // every call gets a result, also when stopped: the conversation could not go on without
        for (const c of r.calls) out.push({ id: c.id, ...(r.cut || c.bad ? { error: true, text: "The call was cut off or is not valid JSON: it was not run." } : gone() ? { error: true, text: "The user stopped this: it was not run." } : await use(c, say, gone)) });
        msgs.push(...sv.results(out));
        if (gone()) return;
      }
    } catch (e) { if (!gone()) say("error", e.message); }
    finally { if (!gone()) { CHAT.busy = false; draw(); $("chatin")?.focus(); } }
  }

  async function use(c, say, gone) {
    const t = app.tools.find(x => x.name === c.name);
    try {
      if (!t) throw new Error("There is no such tool.");
      const input = c.input && typeof c.input === "object" ? c.input : {}, shown = say("step", t.doing(input));
      let p = null;
      if (t.prepare) {
        p = await t.prepare(input);
        if (gone()) throw new Error("The user stopped this: it was not run.");
        const yes = await new Promise(done => { CHAT.ask = { html: t.ask(p), done }; draw(); });
        CHAT.ask = null;
        if (!yes || gone()) { shown.text += ": not done"; draw(); return { error: true, text: "The user declined: nothing was changed." }; }
      }
      const r = await t.run(input, p);
      if (t.prepare) { if (r.message) shown.text = r.message; await app.changed?.(); }
      draw();
      return { error: false, text: JSON.stringify(r) };
    } catch (e) { CHAT.ask = null; return { error: true, text: e.message }; }
  }

  // ---------- the column ----------

  document.head.append(Object.assign(document.createElement("style"), { textContent: `
#chat { display: none; }
body.chat { --chat: clamp(270px, 34vw, 360px); --c-s: var(--s, var(--panel)); --c-ln: var(--ln, var(--line)); --c-mu: var(--mu, var(--dim)); --c-ink: var(--ink, var(--text)); --c-bad: var(--bad, var(--accent)); padding-right: var(--chat); }
body.chat .dlg { z-index: 60 !important; } body.chat .pendingbar { right: var(--chat); }
body.chat #chat { display: flex; flex-direction: column; gap: 10px; position: fixed; top: 0; right: 0; bottom: 0; width: var(--chat); padding: 14px; background: var(--c-s); color: var(--c-ink); border-left: 1px solid var(--c-ln); z-index: 20; font-size: 13px; line-height: 1.4; }
#chat .c-hd { display: flex; justify-content: space-between; align-items: center; gap: 8px; } #chat .c-hd > b { font-size: 14px; } #chat .c-btns { display: flex; gap: 6px; flex-wrap: wrap; }
#chat button { font: inherit; font-size: 13px; padding: 4px 10px; border: 1px solid var(--c-ln); border-radius: 7px; background: var(--c-s); color: var(--c-ink); cursor: pointer; }
#chat button.c-main { background: var(--accent); border-color: var(--accent); color: var(--on, #fff); } #chat button.c-small { font-size: 12px; padding: 2px 8px; } #chat .c-sub { color: var(--c-mu); font-size: 12px; } #chat a { color: var(--accent); text-decoration: none; cursor: pointer; }
#chatlog { flex: 1; min-height: 0; overflow-y: auto; display: flex; flex-direction: column; gap: 10px; user-select: text; -webkit-user-select: text; } #chatlog > div { overflow-wrap: anywhere; } .c-me, .c-it { white-space: pre-wrap; }
.c-me { align-self: flex-end; max-width: 88%; background: color-mix(in srgb, var(--accent) 14%, transparent); border-radius: 10px; padding: 6px 10px; }
.c-step { color: var(--c-mu); font-size: 12px; border-left: 2px solid var(--c-ln); padding-left: 8px; } .c-error { color: var(--c-bad); font-size: 12px; } .c-ask { border: 1px solid var(--accent); border-radius: 10px; padding: 10px 12px; } .c-ask .c-btns { margin-top: 10px; }
#chat input, #chat select, #chat textarea { display: block; width: 100%; max-width: none; min-height: 0; font: inherit; font-size: 13px; padding: 5px 8px; border: 1px solid var(--c-ln); border-radius: 6px; background: var(--bg); color: var(--c-ink); } #chat textarea { resize: none; margin-bottom: 6px; }
.c-set { overflow-y: auto; } .c-set label { display: block; margin-bottom: 10px; font-size: 12px; color: var(--c-mu); }` }));

  const button = (text, call, cls = "", title = "") => `<button type="button" class="${cls}" title="${esc(title)}" onclick="chat.${call}">${text}</button>`;
  // Plain text, but for the bold that models use all the same.
  const plain = t => esc(t).replace(/\*\*([^*\n]+)\*\*/g, "<b>$1</b>");

  function draw() {
    document.body.classList.toggle("chat", CHAT.on);
    const box = $("chat"); if (!CHAT.on) { box.innerHTML = ""; return; }
    const typed = $("chatin")?.value || "", had = document.activeElement?.id === "chatin", s = CHAT.set, setup = s && (CHAT.setup || !s.ready);
    box.innerHTML = `<div class="c-hd"><b>Assistant</b><span class="c-btns">${CHAT.log.length && !setup ? button("New", "fresh()", "c-small", "Start a new conversation") : ""}${s?.ready ? button(setup ? "Back" : "Settings", "setup()", "c-small", "Who answers") : ""}${button("✕", "toggle()", "c-small", "Hide (⇧⌘A)")}</span></div>
      ${!s ? `<div class="c-sub">${esc(CHAT.err)}</div>` : setup ? settings(s) : `<div id="chatlog">${CHAT.log.map(e => `<div class="c-${e.kind}">${e.kind === "it" ? plain(e.text) : esc(e.text)}</div>`).join("") || `<div class="c-sub">${esc(app.intro)} For instance:${app.examples.map(x => `<p><a onclick="chat.example(this)">${esc(x)}</a></p>`).join("")}</div>`}
          ${CHAT.ask ? `<div class="c-ask">${CHAT.ask.html}<div class="c-btns">${button("Do it", "answer(true)", "c-main")}${button("Don't", "answer(false)")}</div></div>` : CHAT.busy ? `<div class="c-sub">Working…</div>` : ""}</div>
        <div><textarea id="chatin" rows="3" placeholder="Ask…" aria-label="Ask the assistant" onkeydown="event.stopPropagation(); if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); chat.send(); }"></textarea>
          <div class="c-hd"><span class="c-sub">${esc(s.model)}</span>${CHAT.busy ? button("Stop", "stop()") : button("Send", "send()", "c-main")}</div></div>`}`;
    if ($("chatin")) { $("chatin").value = typed; if (had) $("chatin").focus(); }
    if ($("chatlog")) $("chatlog").scrollTop = 1e9;
  }

  function settings(s) {
    const own = s.kind === "cli";
    return `<div class="c-set"><label>Who answers<select id="ckind" onchange="chat.kind(this.value)"><option value="cli" ${own ? "selected" : ""}>Claude on this Mac (your plan)</option><option value="openai" ${own ? "" : "selected"}>A local model or another service</option></select></label>
      <div id="cnet" ${own ? "hidden" : ""}><label>Address<input type="text" id="cbase" value="${esc(s.base)}" placeholder="http://localhost:11434/v1" spellcheck="false"></label></div>
      <label>Model<input type="text" id="cmodel" value="${esc(s.model)}" spellcheck="false"></label>
      <div id="csecret" ${own ? "hidden" : ""}><label>Key, if the service needs one<input type="password" id="ckey" autocomplete="off" placeholder="${s.has_key ? "Saved: type to replace it" : "None for a model on this Mac"}"></label></div>
      <div class="c-btns">${button("Save", "save()", "c-main")}${s.has_key ? button("Forget the key", "save(true)") : ""}${own && s.problem ? button("Try again", "again()") : ""}</div>${CHAT.err || s.problem ? `<p class="c-error">${esc(CHAT.err || s.problem)}</p>` : ""}
      <p class="c-sub"><b>Claude on this Mac</b>: asks through Claude Code, signed in with your claude.ai account${s.plan ? ` (${esc(s.plan)})` : ""}. No key and no extra cost: it counts towards your plan's limits. Without that sign-in, or when going on would cost extra, it stops.</p>
      <p class="c-sub"><b>A local model or another service</b>: anything that takes OpenAI's chat completions. Ollama on this Mac is http://localhost:11434/v1, with a model that can use tools; nothing then leaves the Mac. Another service may bill you. A key is kept in this Mac's Keychain.</p>
      <p class="c-sub">${esc(app.sent)}</p></div>`;
  }

  return window.chat = {
    state: CHAT,
    get on() { return CHAT.on; }, set on(v) { CHAT.on = v; },
    toggle: async () => { CHAT.on = !CHAT.on; app.keep(CHAT.on); draw(); if (CHAT.on) { await chat.open(); $("chatin")?.focus(); } },
    open: async () => { try { CHAT.set = CHAT.set || await app.request("settings"); CHAT.err = ""; } catch (e) { CHAT.err = e.message; } draw(); },
    again: async () => { CHAT.set = null; draw(); await chat.open(); },
    send: () => { const t = $("chatin").value.trim(); if (!t || CHAT.busy) return; $("chatin").value = "";
      // after one that was stopped has put its results in the conversation
      CHAT.last = CHAT.last.then(() => send(t)); },
    example: a => { $("chatin").value = a.textContent; $("chatin").focus(); },
    answer: yes => CHAT.ask?.done(yes),
    stop: () => { CHAT.run++; CHAT.busy = false; CHAT.ask?.done(false); CHAT.ask = null; CHAT.log.push({ kind: "error", text: "Stopped." }); app.request("stop", {}).catch(() => {}); draw(); },
    fresh: () => { if (CHAT.busy) chat.stop(); CHAT.run++; CHAT.log = []; CHAT.msgs = []; CHAT.system = null; draw(); },
    setup: () => { CHAT.setup = !CHAT.setup; CHAT.err = ""; draw(); },
    kind: k => { const own = k === "cli"; $("cnet").hidden = $("csecret").hidden = own; $("cmodel").value = own ? CHAT.set.default_model : ""; },
    save: async forget => {
      const ids = ["ckind", "cbase", "cmodel", "ckey"], [kind, base, model, key] = ids.map(i => $(i).value);
      try { CHAT.set = await app.request("settings", { kind, base, model, key, forget: !!forget }); CHAT.setup = false; CHAT.err = ""; chat.fresh(); }
      catch (e) { CHAT.err = e.message; CHAT.setup = true; draw(); [kind, base, model, key].forEach((v, n) => { $(ids[n]).value = v; }); $("cnet").hidden = $("csecret").hidden = kind === "cli"; }
    },
  };
}
