// Backup Manager page: a front end over data/ (see docs/DESIGN.md). Tabs: Drives, Health.

const BRIDGE = window.webkit?.messageHandlers?.api;
async function api(method, path, body) {
  if (!BRIDGE) throw new Error("Open this page in the Backup Manager app.");
  if (method === "POST" && /\/job(s\/[^/]+)?$/.test(path)) JOB_OPENED = true;
  return JSON.parse(await BRIDGE.postMessage({ method, path, body: body ? JSON.stringify(body) : null }));
}

let UPDATE = null;   // checked once per launch: { current, latest, newer, url, notes }
let D = null, GIT = null, CONTENT = [], FOLDERS = [], ERR = "", BUSY = "", POLL = null;
let VIEW = {};
let CHANGES = {};   // volume → changed since its last scan, or not (/api/changes)
let EMPTY = {};     // connected volume → { at, list }: its empty folders (/api/volumes/<uuid>/empty)
let CACHES = {};    // connected volume → { at, list }: caches in its video libraries (/api/volumes/<uuid>/caches)
let DUP_PICKS = {};   // drive → { group id: [positions of the folders to remove its duplicates from] }
let PICKED = {};      // volume → { folder: bytes } chosen in Volume content, to move
let DRAFT = [];       // moves being planned [{source, dest, folders}]: only in this page, kept across launches
try { DRAFT = JSON.parse(localStorage.getItem("moveDraft") || "[]"); } catch {}
let PREVIEW = { key: "", at: 0, v: null };   // what the draft would do
let TRASH = { at: 0, v: null };              // connected volume → its Trash (/api/moves/trash)
let MOVES_LOOKED = 0;
const KEPT = {};      // last answers, shown while a new one loads (keptView)
let SUPER_FILTER = "all";
let ARRANGE = false, MOVING = null;
const EXPANDED = new Set();
let PENDING = [];   // layout changes waiting to be applied together [{op, text, path, target}]
let SUPER_SORT = { key: "name", dir: 1 };   // Super drive column sort; by name unless another column is clicked
const SORT_KEYS = {
  name: x => (x.name || "").toLowerCase(), files: x => x.files ?? 0, bytes: x => x.bytes ?? x.size ?? 0,
  one: x => x.bucket_files ? x.bucket_files[0] : (x.copies <= 1 ? 1 : 0), two: x => x.bucket_files ? x.bucket_files[1] : (x.copies === 2 ? 1 : 0),
  three: x => x.bucket_files ? x.bucket_files[2] : (x.copies >= 3 ? 1 : 0), volumes: x => typeof x.volumes === "number" ? x.volumes : (x.holders || []).length,
  newest: x => x.newest ?? x.mtime ?? 0,
};
/// Sort rows by the chosen column; names in natural order (2 before 10) also break ties.
function sortRows(list) {
  const byName = (a, b) => (a.name || "").localeCompare(b.name || "", undefined, { numeric: true, sensitivity: "base" });
  const k = SORT_KEYS[SUPER_SORT.key], d = SUPER_SORT.dir;
  return list.slice().sort((a, b) => {
    if (SUPER_SORT.key === "name") return byName(a, b) * d;
    const x = k(a), y = k(b); return (x < y ? -1 : x > y ? 1 : 0) * d || byName(a, b);
  });
}

/// Queue a layout change (applied with "Apply changes").
function queue(op, text, path, target) { PENDING.push({ op, text, path, target }); MOVING = null; render(); }

/// Apply layout changes, then refresh only the Super drive (not drives, scans, health).
async function applyLayout(ops) {
  BUSY = `Applying ${ops.length} change${ops.length === 1 ? "" : "s"}`; render();
  try { await api("POST", "/api/layout", ops.length === 1 ? ops[0] : { op: "batch", ops }); ERR = ""; PENDING = []; }
  catch (e) { ERR = e.message; }
  BUSY = "";
  for (const k of Object.keys(VIEW)) if (/^(super|supersearch|layout)/.test(k)) delete VIEW[k];
  render();
}
const describeTarget = t => t ? t : "top level";
const parentOf = p => p.includes("/") ? p.slice(0, p.lastIndexOf("/")) : "";
/// Queue showing folder `path` inside `to`, or with `merge` its contents straight in it.
function queueMove(path, to, merge) {
  if (path === to || (!merge && parentOf(path) === to)) return;
  queue({ op: merge ? "merge" : "move", path, to }, `${path} → ${describeTarget(to)}${merge ? " (merged)" : ""}`, path, to);
}
let RULES_EDIT = null, RULES_PREVIEW = null, RULES_FROM = "";   // the rules being edited (#/super/rules), and what they would change

// ---------- formatting ----------
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const bytes = b => { if (b == null) return "–"; const u = ["B", "KB", "MB", "GB", "TB"]; let i = 0; while (b >= 1000 && i < 4) { b /= 1000; i++; } return (i ? b.toFixed(b < 10 ? 2 : b < 100 ? 1 : 0) : b) + " " + u[i]; };
const when = iso => iso ? new Date(iso).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" }) : "–";
const day = iso => iso ? new Date(iso).toLocaleDateString(undefined, { dateStyle: "medium" }) : "–";
const kind = d => d.solid_state === true || d.medium_type === "Solid State" ? "SSD" : d.solid_state === false || d.medium_type === "Rotational" ? "HDD" : "–";
const last = a => a[a.length - 1];
const pct = (u, t) => t ? Math.round(u / t * 100) : 0;
const DAY = 864e5;
const daysSince = iso => iso ? Math.floor((Date.now() - new Date(iso)) / DAY) : null;
const years = d => d / 365.25;
const num = (n, d = 0) => n == null ? "–" : Number(n).toLocaleString(undefined, { maximumFractionDigits: d });
const median = a => { const s = a.slice().sort((x, y) => x - y); return s.length ? s[Math.floor(s.length / 2)] : null; };
const msPerOp = io => io && io.read_ops > 0 && io.read_time_ns != null ? io.read_time_ns / io.read_ops / 1e6 : null;
const speedAvg = c => c.speed ? c.speed.zones.reduce((a, z) => a + z.mbps, 0) / c.speed.zones.length : null;
const dur = s => { if (s == null || !isFinite(s)) return "–"; s = Math.max(0, Math.round(s)); if (s < 60) return s + " s"; const m = Math.round(s / 60); if (m < 60) return m + " min"; const h = Math.floor(m / 60); return h + " h" + (m % 60 ? " " + (m % 60) + " min" : ""); };
const pill = (cls, text) => `<span class="pill ${cls}">${esc(text)}</span>`;

/// The drive's volumes that still exist. Obsolete ones (marked by the user after a reformat) are only history.
const live = v => v.volumes.filter(x => !x.obsolete);

// ---------- verdict ----------
// All rules in one place. Levels: bad (At risk), warn (Watch), info (shown, does not change the verdict).
const RULES = {
  latencyFactor: 2,        // read time per operation vs the drive's own median of earlier readings
  speedDrop: 0.8,          // speed test below 80 % of the drive's first test
  randomRise: 1.5,         // random access 50 % slower than the first test
  hddAgeWatch: 5, hddAgeInfo: 3,  // years since purchase
  powerOnWatch: 40000,     // SMART hours
  notReadDays: 365,        // not powered / read for a year (HDD lubrication, SSD charge retention)
  fsckDays: 365, surfaceDays: 730,
  symptomDays: 365, tempWatch: 50,
};

function verdict(v) {
  const out = [], add = (level, text, group) => out.push({ level, text, group });
  const d = v.disk, r = last(v.readings), checks = v.checks;
  if (!r) return { level: "unknown", reasons: [{ level: "info", text: "Never read" }] };
  const io = r.io || {}, sm = r.smart;

  // A. at the last reading
  const errs = (io.read_errors || 0) + (io.write_errors || 0), retries = (io.read_retries || 0) + (io.write_retries || 0);
  if (/fail/i.test(r.smart_status || "") || sm?.passed === false) add("bad", "SMART reports the drive as failing", "C");
  if (errs) add("bad", `${errs} I/O error${errs > 1 ? "s" : ""} since connected (last reading)`, "A");
  if (retries) add("warn", `${retries} I/O retr${retries > 1 ? "ies" : "y"} since connected (last reading)`, "A");
  if (r.log?.count) add("warn", `${r.log.count} disk error message${r.log.count > 1 ? "s" : ""} in the macOS log`, "A");
  if (r.connection?.below_capability) add("warn", "Connected below the enclosure's USB speed (cable, port or hub)", "A");
  else if (r.connection?.hubs) add("info", `Connected through ${r.connection.hubs} hub${r.connection.hubs > 1 ? "s" : ""}`, "A");
  // A size change means another disk in the enclosure (or a misread), not damage: Watch, not At risk.
  for (const c of r.changes || []) add(/not mounted/.test(c) ? "info" : "warn", c, "A");
  const nr = daysSince(r.read_at);
  if (nr > RULES.notReadDays) add("warn", `Not powered on (read) for ${nr} days`, "D");

  // C. SMART details
  if (sm?.available) {
    if (sm.reallocated_sectors > 0) add("bad", `${sm.reallocated_sectors} reallocated sectors`, "C");
    if (sm.pending_sectors > 0) add("bad", `${sm.pending_sectors} sectors pending reallocation`, "C");
    if (sm.uncorrectable_sectors > 0) add("bad", `${sm.uncorrectable_sectors} uncorrectable sectors`, "C");
    if (sm.media_errors > 0) add("bad", `${sm.media_errors} media errors`, "C");
    if (sm.percent_used >= 90) add("bad", `SSD wear ${sm.percent_used} %`, "C");
    if (sm.available_spare_percent != null && sm.available_spare_percent <= 10) add("bad", `SSD spare ${sm.available_spare_percent} %`, "C");
    if (sm.crc_errors > 0) add("warn", `${sm.crc_errors} interface (CRC) errors: cable or enclosure`, "C");
    if (sm.temperature_c >= RULES.tempWatch) add("warn", `Temperature ${sm.temperature_c} °C`, "C");
    if (sm.power_on_hours >= RULES.powerOnWatch) add("warn", `${num(sm.power_on_hours)} power-on hours`, "C");
  }

  // Found by the last complete scan: names whose file cannot be read
  for (const vol of live(v)) {
    const n = CONTENT.find(c => c.volume.uuid === vol.uuid)?.damaged_count;
    if (n) add("bad", `${vol.name}: ${num(n)} file${n > 1 ? "s" : ""} in the folders cannot be read: the filesystem is damaged. Do not write to it; run a filesystem check`, "B");
  }

  // B. checks you started
  const latest = t => last(checks.filter(c => c.type === t));
  for (const vol of live(v)) {
    const f = last(checks.filter(c => c.type === "fsck" && c.volume_uuid === vol.uuid));
    if (f?.status === "problems") add("bad", `Filesystem check found problems on ${vol.name}`, "B");
    else if (!f) add("info", `${vol.name}: filesystem never checked`, "B");
    else if (daysSince(f.finished_at) > RULES.fsckDays) add("info", `${vol.name}: filesystem last checked ${daysSince(f.finished_at)} days ago`, "B");
  }
  const sf = latest("surface");
  if (sf?.surface?.unreadable?.length) add("bad", `Surface read found ${sf.surface.unreadable.length} unreadable MiB`, "B");
  if (sf?.status === "failed") add("bad", `Surface read stopped: ${sf.surface?.message || sf.summary}`, "B");
  if (/read error/.test(sf?.surface?.message || "")) add("warn", `The drive stopped responding after a read error during the surface read (${day(sf.finished_at)})`, "B");
  if (sf?.surface?.slow?.length > 10) add("warn", `Surface read found ${sf.surface.slow.length} slow spots`, "B");
  for (const vol of live(v)) {
    const ck = last(checks.filter(c => c.type === "checksum" && c.volume_uuid === vol.uuid && c.checksum));
    if (ck?.checksum?.mismatch_count) add("bad", `${vol.name}: ${num(ck.checksum.mismatch_count)} files changed content without a new date (checksums)`, "B");
    if (ck?.checksum?.unreadable_count) add("bad", `${vol.name}: ${num(ck.checksum.unreadable_count)} files unreadable (checksums)`, "B");
    if (/read error/.test(ck?.checksum?.message || "")) add("warn", `${vol.name}: the drive stopped responding after a read error during checksums (${day(ck.finished_at)}); resume to see if it happens again`, "B");
    const done = last(checks.filter(c => c.type === "checksum" && c.volume_uuid === vol.uuid && ["ok", "problems"].includes(c.status)));
    if (!done) add("info", `${vol.name}: no complete checksum run yet`, "B");
    else if (daysSince(done.finished_at) > 365) add("info", `${vol.name}: checksums last verified ${daysSince(done.finished_at)} days ago`, "B");
  }
  const fullSurface = last(checks.filter(c => c.type === "surface" && c.status === "complete"));
  if (!fullSurface) add("info", "No complete surface read yet", "B");
  else if (daysSince(fullSurface.finished_at) > RULES.surfaceDays) add("info", `Last complete surface read ${daysSince(fullSurface.finished_at)} days ago`, "B");
  const speeds = checks.filter(c => c.type === "speed" && c.status === "ok");
  if (speeds.length >= 2) {
    const a = speeds[0], b = last(speeds);
    if (speedAvg(b) < speedAvg(a) * RULES.speedDrop) add("warn", `Read speed down ${Math.round((1 - speedAvg(b) / speedAvg(a)) * 100)} % since the first test`, "D");
    if (b.speed.random_ms_avg > a.speed.random_ms_avg * RULES.randomRise) add("warn", `Random access ${Math.round((b.speed.random_ms_avg / a.speed.random_ms_avg - 1) * 100)} % slower than the first test`, "D");
  }

  // D. history
  // Damage found in the past keeps the drive at Watch for good, even after a repair or a reformat.
  // The checks of a volume removed from the record are still there, and count the same.
  const removed = [...new Map(checks.filter(c => c.volume_uuid && !v.volumes.some(x => x.uuid === c.volume_uuid)).map(c => [c.volume_uuid, { uuid: c.volume_uuid, name: c.volume_name || "a removed volume", obsolete: true, removed: true }])).values()];
  for (const vol of v.volumes.concat(removed)) {
    const all = checks.filter(c => c.type === "fsck" && c.volume_uuid === vol.uuid), bad = last(all.filter(c => c.status === "problems"));
    const since = vol.removed ? "; that volume no longer exists" : vol.obsolete ? "; that volume is now obsolete" : "";
    if (bad && (vol.obsolete || last(all) !== bad)) add("warn", `Past filesystem damage on ${vol.name} (${day(bad.finished_at)})${since}: keep watching this drive`, "D");
    if (!vol.obsolete) continue;
    const n = CONTENT.find(c => c.volume.uuid === vol.uuid)?.damaged_count;
    if (n) add("warn", `Past damage on ${vol.name}: ${num(n)} file${n > 1 ? "s" : ""} could not be read${since}`, "D");
    const ck = last(checks.filter(c => c.type === "checksum" && c.volume_uuid === vol.uuid && (c.checksum?.mismatch_count || c.checksum?.unreadable_count)));
    if (ck) add("warn", `Past damage on ${vol.name}: files changed silently or unreadable (checksums, ${day(ck.finished_at)})${since}`, "D");
  }
  // Readings made right after a check show the check's large or random reads, not how the drive usually answers.
  const lat = v.readings.filter(x => !x.after && x.io?.read_ops > 1000).map(x => msPerOp(x.io)).filter(x => x != null);
  if (lat.length >= 4) {
    const m = median(lat.slice(0, -1)), now = last(lat);
    if (m && now > m * RULES.latencyFactor) add("warn", `Reads ${(now / m).toFixed(1)}× slower than usual (${now.toFixed(1)} ms vs ${m.toFixed(1)} ms per read)`, "D");
  }
  const prevErr = v.readings.slice(0, -1).filter(x => (x.io?.read_errors || 0) + (x.io?.write_errors || 0) > 0).length;
  if (prevErr >= 2) add("warn", `I/O errors seen in ${prevErr} earlier readings`, "D");
  if (d.purchase_date) {
    const y = years(daysSince(d.purchase_date));
    if (kind(d) !== "SSD" && y >= RULES.hddAgeWatch) add("warn", `${y.toFixed(1)} years old: plan a replacement`, "D");
    else if (y >= RULES.hddAgeInfo) add("info", `${y.toFixed(1)} years old`, "D");
  } else add("info", "Purchase date unknown (age)", "D");
  const recent = (d.symptoms || []).filter(s => daysSince(s.date) <= RULES.symptomDays);
  if (recent.length) add("warn", `You noted: ${recent.map(s => s.text).join("; ")}`, "D");
  for (const o of siblings(v)) add("info", `Same ${o.why} as ${o.label}: copies on these may fail together`, "D");

  const level = out.some(x => x.level === "bad") ? "bad" : out.some(x => x.level === "warn") ? "warn" : "ok";
  const order = { bad: 0, warn: 1, info: 2 };
  return { level, reasons: out.sort((a, b) => order[a.level] - order[b.level]) };
}
/// Space used but not in the file list (Space.swift): what to say about it. Shown under the space, not part of the health verdict.
const placeName = p => p.kind === "trash" ? `Trash of account ${p.name.split("/").pop()}` : p.kind === "library" ? `previews and caches in ${p.name.split("/").pop()}` : p.name;
function spaceNotes(s, uuid) {
  if (!s || !s.large) return [];
  const share = `${pct(s.gap, s.used)} % of the space used`;
  if (!s.places) return [{ level: "warn", text: `${bytes(s.gap)} used but not in the file list (${share}): ${scanJob(uuid)?.measuring != null ? "being measured now" : "rescan to see where"}` }];
  const out = [], sum = k => s.places.filter(p => p.kind === k).reduce((a, p) => a + p.bytes, 0), big = 1e10;
  if (sum("trash") >= big) out.push({ level: "warn", text: `${bytes(sum("trash"))} in the Trash (${s.places.filter(p => p.kind === "trash" && p.bytes >= 1e9).map(p => `account ${p.name.split("/").pop()}: ${bytes(p.bytes)}`).join(", ")})` });
  if (sum("system") >= big) out.push({ level: "warn", text: `${bytes(sum("system"))} in hidden system folders` });
  if (s.unexplained > big && s.unexplained > s.used * 0.05) out.push({ level: "warn", text: `${bytes(s.unexplained)} used that cannot be accounted for: folders that cannot be opened, snapshots, or a filesystem to check` });
  if (!out.length) out.push({ level: "info", text: `${bytes(s.gap)} used but not listed, mostly previews and caches in libraries` });
  return out;
}
const spaceNoteLines = uuid => spaceNotes(CONTENT.find(c => c.volume.uuid === uuid)?.space, uuid)
  .map(x => `<div class="${x.level === "warn" ? "warnt" : "sub"}" style="font-size:12px">${esc(x.text)}</div>`).join("");
const VERDICT = { bad: ["bad", "At risk"], warn: ["warn", "Watch"], ok: ["ok", "Healthy"], unknown: ["", "Not read"] };
const verdictPill = vd => pill(...VERDICT[vd.level]);

/// Other drives of the same model (or same enclosure product when the model is hidden), bought within 90 days of each other.
function siblings(v) {
  const key = x => x.disk.model ? ["model " + x.disk.model, x.disk.model] : x.disk.enclosure?.product ? ["enclosure " + [x.disk.enclosure.vendor, x.disk.enclosure.product].filter(Boolean).join(" "), x.disk.enclosure.product] : null;
  const k = key(v); if (!k) return [];
  return D.disks.filter(o => o !== v && key(o)?.[1] === k[1] && (!v.disk.purchase_date || !o.disk.purchase_date ||
    Math.abs(new Date(v.disk.purchase_date) - new Date(o.disk.purchase_date)) <= 90 * DAY)).map(o => ({ label: o.disk.label, why: k[0] }));
}

// ---------- loading and actions ----------
let LOADS = 0, SYNCS = 0;
async function load() {
  const n = ++LOADS;   // loads can overlap: only the latest one counts, an older answer must not replace it
  try {
    const syncs = SYNCS, got = await Promise.all([api("GET", "/api/drives"), api("GET", "/api/git").catch(() => null), api("GET", "/api/content").catch(() => []), api("GET", "/api/folders").catch(() => [])]);
    if (n !== LOADS) return;
    if (!rulesChanged()) RULES_EDIT = null;   // not edited: show what is saved now
    if (syncs !== SYNCS) got[1] = GIT;
    [D, GIT, CONTENT, FOLDERS] = got; ERR = D.last_error || ""; VIEW = {}; loadChanges(changesDue());
  } catch (e) { if (n !== LOADS) return; ERR = e.message; }
  clearTimeout(POLL);
  if (D?.jobs?.length) POLL = setTimeout(load, 2000);   // follow running checks
  else if (D?.not_responding?.length) POLL = setTimeout(load, 30000);   // clear the notice once it no longer holds
  render();
  if (D?.hidden_trash?.length) setTimeout(offerReconnect, 100);   // once the page is drawn
}
/// Asked for apart: it can take seconds, and the page does not wait for it.
async function loadChanges(fresh = false) {
  if (fresh) CHANGES_ASKED = Date.now();
  const got = await api("GET", "/api/changes", { fresh }).catch(() => null);
  if (!got || JSON.stringify(got) === JSON.stringify(CHANGES)) return;
  CHANGES = got;
  if (!["INPUT", "TEXTAREA", "SELECT"].includes(document.activeElement?.tagName)) render();   // not while typing
}
window.onDrivesChanged = load;
// Once a FreeFileSync job was opened, files can change at any moment: an answer kept from a minute ago is not good enough.
let JOB_OPENED = false, CHANGES_ASKED = 0;
function changesDue() {
  if (!JOB_OPENED || Date.now() - CHANGES_ASKED < 10000) return false;
  CHANGES_ASKED = Date.now(); return true;
}
/// The app is in front again, perhaps after a job in FreeFileSync.
window.onComingBack = () => { if (D && (JOB_OPENED || D.hidden_trash?.length) && !window.pageEditing()) load(); };
const rulesChanged = () => !!RULES_EDIT && JSON.stringify(RULES_EDIT) !== RULES_FROM;
/// After an automatic sync that brought nothing in: only the status line can have changed.
window.onSyncDone = async () => {
  const g = await api("GET", "/api/git").catch(() => null);
  if (!g) return;
  SYNCS++;                                 // a load under way has the status from before
  if (JSON.stringify(g) === JSON.stringify(GIT)) return;
  GIT = g; if (!window.pageEditing()) render();
};
/// Whether a reload would lose something being edited: changes from other Macs wait (asked by the app).
window.pageEditing = () => !!BUSY || PENDING.length > 0 || rulesChanged() && location.hash.startsWith("#/super/rules") ||
  [...document.querySelectorAll("input, textarea, select")].some(e => e.type === "checkbox" ? e.checked !== e.defaultChecked
    : e.tagName === "SELECT" ? e.selectedIndex !== Math.max(0, [...e.options].findIndex(o => o.defaultSelected)) : e.value !== e.defaultValue);
// Check for a newer release once at launch (git tags on the repository), quietly.
api("GET", "/api/update").then(u => { UPDATE = u; render(); }).catch(() => {});
window.addEventListener("hashchange", render);

async function act(label, fn) {
  BUSY = label; render();
  let err = "";
  try { await fn(); } catch (e) { err = e.message; }
  BUSY = ""; await load();
  // load() resets ERR from the server's state: keep this action's error on screen.
  if (err) { ERR = err; render(); }
}

/// The Finder does not see a Trash made after the drive was connected (TrashFolder.swift).
const reconnectNow = h => act(`Reconnecting ${h.name}`, () => api("POST", `/api/volumes/${h.uuid}/reconnect`));
/// Ask once per drive; after "Cancel" the notice with its button stays.
const RECONNECT_ASKED = new Set();
function offerReconnect() {
  for (const u of [...RECONNECT_ASKED]) if (!(D.hidden_trash || []).some(h => h.uuid === u)) RECONNECT_ASKED.delete(u);
  const h = (D.hidden_trash || []).find(h => !h.blocked && !RECONNECT_ASKED.has(h.uuid));
  if (!h || !document.hasFocus() || window.pageEditing()) return;
  RECONNECT_ASKED.add(h.uuid);
  if (confirm(`Reconnect ${h.name}?\n\nThe files just deleted are in its Trash, but the Finder shows that Trash empty until the drive is connected again. The app can do it now, in a few seconds, without unplugging anything. No file is touched and the Trash is not emptied.`)) reconnectNow(h);
}
const ACTIONS = {
  read: b => act(b.device ? "Reading " + b.device : "Reading all", () => api("POST", "/api/read", b.device ? { device: b.device } : {})),
  sync: () => act("Syncing", () => api("POST", "/api/sync")),
  merge: () => { if (confirm(`Merge GitHub's data into this Mac's?\n\nBoth sides are kept: readings, scans and checks from both, the later of two dates, the newer scan's file list. A value both sides changed in another way keeps this Mac's, and is listed afterwards. Then the result is pushed.`)) act("Merging", () => api("POST", "/api/merge").then(r => alert(r.message))); },
  restore: () => { if (confirm(`Replace this Mac's data with GitHub's?\n\nThis Mac's ${GIT.ahead} unsynced change${GIT.ahead === 1 ? "" : "s"} will be dropped (git keeps a backup of them, but the app won't show them).`)) act("Restoring", () => api("POST", "/api/restore").then(r => alert(r.message))); },
  fsck: b => act("Starting filesystem check", () => api("POST", `/api/disks/${encodeURIComponent(b.id)}/fsck`, { volume: b.volume })),
  speed: b => act("Speed test: enter your password in the macOS dialog", () => api("POST", `/api/disks/${encodeURIComponent(b.id)}/speed`)),
  surface: b => {
    if (b.op === "start" && !confirm("Start a full surface read?\n\nEvery byte of the disk is read once (about 3 hours per TB on a USB hard drive). It only reads. You can pause and resume it; quitting the app pauses it. Keep the drive connected and do not eject it meanwhile. macOS asks for your password."))
      return;
    act(b.op === "pause" ? "Pausing" : "Surface read: enter your password in the macOS dialog", () => api("POST", `/api/disks/${encodeURIComponent(b.id)}/surface`, { action: b.op }));
  },
  forget: b => { if (confirm(`Forget ${b.label}?\n\nIts record, readings and checks are removed from the data (they stay in git history).`)) act("Forgetting", () => api("DELETE", `/api/disks/${encodeURIComponent(b.id)}`).then(() => location.hash = "#/")); },
  obsolete: b => {
    if (b.on && !confirm(`Mark the volume ${b.label} obsolete?\n\nUse this when it no longer exists because the drive was reformatted. Its files stop counting as copies and it leaves its backup (the drive's new volume takes its place). Its checks and scans stay as history, and past damage keeps the drive at Watch. You can undo this; the backup role is then set by hand.`)) return;
    act("Saving", () => api("POST", `/api/volumes/${b.uuid}/obsolete`, { obsolete: !!b.on }));
  },
  volumeRemove: b => {
    const n = CONTENT.find(c => c.volume.uuid === b.uuid)?.damaged_count;
    if (!confirm(`Remove ${b.label} for good?\n\nThe app forgets this obsolete volume: its file list, scans and checksums. No file on any drive is touched. The drive's own checks stay, so damage they found still keeps the drive at Watch.${n ? ` Only the note about ${num(n)} file${n > 1 ? "s" : ""} its last scan could not read goes too.` : ""} You cannot undo this in the app (the old data stays in the git history).`)) return;
    act("Removing", () => api("DELETE", `/api/volumes/${b.uuid}`));
  },
  reconnect: b => reconnectNow({ uuid: b.uuid, name: b.name }),
  scan: b => act("Starting scan", () => api("POST", `/api/volumes/${b.uuid}/scan`)),
  cleanEmpty: b => {
    const l = emptyIn(b.uuid, b.path), junk = l.filter(f => f.junk).length;
    if (!l.length || !confirm(`Move ${num(l.length)} empty folder${l.length === 1 ? "" : "s"} to the Trash?\n\n${b.path ? `In ${b.path}, on` : "On"} ${labelOf(b.uuid)}.${junk ? ` ${num(junk)} of them hold${junk === 1 ? "s" : ""} only leftover system files (.DS_Store, Thumbs.db…), which go too.` : ""} Each folder is checked again first: one that is no longer empty stays.`)) return;
    act("Moving empty folders to the Trash", async () => {
      let r;
      try { r = await api("POST", `/api/volumes/${b.uuid}/empty`, { paths: l.map(f => f.path) }); } finally { delete EMPTY[b.uuid]; }
      if (r.failed.length) throw new Error(`${num(r.moved)} moved to the Trash, ${num(r.failed.length)} could not be moved. ${r.failed.slice(0, 3).join(" · ")}`);
      const kept = r.kept ? ` ${num(r.kept)} left in place: no longer empty, or not there any more.` : "";
      if (kept) alert(`${num(r.moved)} moved to the Trash.${kept}`);
    });
  },
  cleanCaches: b => {
    const l = (CACHES[b.uuid]?.list || []).filter(c => !c.keep), size = l.reduce((n, c) => n + c.bytes, 0);
    if (!l.length || !confirm(`Move ${bytes(size)} of video caches to the Trash?\n\nOn ${labelOf(b.uuid)}, from ${num(l.length)} folder${l.length === 1 ? "" : "s"} inside ${[...new Set(l.map(c => c.library))].join(", ")}. Only render and analysis files: originals, projects, proxies and optimized media stay. Final Cut makes these files again when it needs them, which can take a while. The space is free only after you empty the Trash.`)) return;
    act("Moving caches to the Trash", async () => {
      let r;
      try { r = await api("POST", `/api/volumes/${b.uuid}/caches`, { paths: l.map(c => c.path) }); } finally { delete CACHES[b.uuid]; }
      if (r.failed.length) throw new Error(`${bytes(r.bytes)} moved to the Trash, ${num(r.failed.length)} could not be moved. ${r.failed.slice(0, 3).join(" · ")}`);
      alert(`${bytes(r.bytes)} moved to the Trash.${r.kept ? ` ${num(r.kept)} left in place: changed meanwhile.` : ""} Rescan the drive after emptying the Trash.`);
    });
  },
  scanStop: b => act("Stopping", () => api("POST", `/api/volumes/${b.uuid}/stop`)),
  go: b => { location.hash = b.href; },
  deleteJob: async b => {
    if (!await scansHold()) return render();
    BUSY = b.reveal ? "Writing the job" : "Opening FreeFileSync"; render();
    try { await api("POST", "/api/copies/job", { list: b.list, reveal: !!b.reveal }); ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
  },
  dupPick: b => {
    const picks = DUP_PICKS[b.drive] ||= {}, from = picks[b.group] ||= [], i = +b.from;
    from.includes(i) ? from.splice(from.indexOf(i), 1) : from.push(i);
    if (!from.length) delete picks[b.group];
    render();
  },
  pick: b => {
    const l = PICKED[b.uuid] ||= {};
    if (b.path in l) delete l[b.path];
    else { for (const p of Object.keys(l)) if (!b.path || p.startsWith(b.path + "/")) delete l[p]; l[b.path] = +b.bytes; }
    if (!Object.keys(l).length) delete PICKED[b.uuid];
    render();
  },
  pickClear: b => { delete PICKED[b.uuid]; render(); },
  pickMove: b => { DRAFT.push({ source: b.uuid, dest: "", folders: Object.keys(PICKED[b.uuid] || {}).sort() }); delete PICKED[b.uuid]; draftChanged(); location.hash = "#/content/move"; },
  draftFolder: b => { const m = DRAFT[+b.index]; m.folders = m.folders.filter(f => f !== b.path); if (!m.folders.length) DRAFT.splice(+b.index, 1); draftChanged(); },
  draftSplit: b => { const m = DRAFT[+b.index]; m.folders = m.folders.filter(f => f !== b.path); DRAFT.splice(+b.index + 1, 0, { source: m.source, dest: "", folders: [b.path] }); draftChanged(); },
  draftDrop: b => { DRAFT.splice(+b.index, 1); draftChanged(); },
  draftClear: () => { if (confirm("Clear the draft?\n\nNothing has been copied or deleted for it.")) { DRAFT = []; draftChanged(); } },
  draftStart: async () => {
    if (!await scansHold([...new Set((PREVIEW.v?.drives || []).map(d => d.uuid))])) return render();
    if (!confirm(`Start ${DRAFT.length === 1 ? "this move" : `these ${DRAFT.length} moves`}?\n\nThe app records which files to move, and you then go step by step. Nothing is copied or deleted until you press Synchronize in FreeFileSync.`)) return;
    act("Starting", async () => { await api("POST", "/api/moves", { moves: DRAFT, trash: trashBytes() }); DRAFT = []; draftChanged(); });
  },
  moveLook: () => act("Looking at the drives", async () => { MOVES_LOOKED = Date.now(); TRASH.at = 0; await api("POST", "/api/moves/look"); }),
  moveJob: async b => {
    BUSY = b.reveal ? "Writing the job" : "Looking at the files, then opening FreeFileSync"; render();
    let r; try { r = await api("POST", `/api/moves/${b.id}/job`, { volume: b.volume, reveal: !!b.reveal }); ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
    if (r?.left) alert(`${num(r.left)} file${r.left === 1 ? " was" : "s were"} left out of the job: not on the drives as expected. Press Look again to see where things are.`);
  },
  moveCheck: b => act("Starting the check", () => api("POST", `/api/moves/${b.id}/check`, { volume: b.volume })),
  movePause: b => act("Pausing", () => api("POST", `/api/moves/${b.id}/pause`, { volume: b.volume })),
  moveDrop: b => { if (confirm(`Leave ${num(b.n)} file${b.n === "1" ? "" : "s"} out of this move?\n\nThey stay where they are now, and are not deleted from the source.`)) act("Saving", () => api("POST", `/api/moves/${b.id}/drop`)); },
  moveEnd: b => { if (confirm(b.done ? "Finish this move?\n\nIt leaves this page. Files stay as they are." : "Stop following this move?\n\nThe app forgets it. Files stay where they are now, so those already copied are on both backups.")) act("Saving", () => api("DELETE", `/api/moves/${b.id}`)); },
  dupClear: b => { delete DUP_PICKS[b.drive]; render(); },
  duplicatesJob: async b => {
    if (!await scansHold(CONTENT.filter(c => c.volume.disk_id === b.drive).map(c => c.volume.uuid))) return render();
    const v = VIEW["duplicates:" + b.drive], picks = v?.groups ? dupPicked(b.drive, v).map(p => ({ group: p.g.id, from: p.from })) : [];
    BUSY = b.reveal ? "Writing the job" : "Opening FreeFileSync"; render();
    let left = 0;
    // The choices stay until cleared: after Synchronize and a rescan these groups are gone from the page.
    try { left = (await api("POST", "/api/duplicates/job", { drive: b.drive, picks, reveal: !!b.reveal })).left; ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
    if (left) alert(`${num(left)} file${left === 1 ? " was" : "s were"} left out of the job: they, or their other copies, are not on the drive as in the last scan. Rescan it to see where things are.`);
  },
  finder: async b => {
    try { await api("POST", "/api/finder", { volume: b.volume, path: b.path }); ERR = ""; } catch (e) { ERR = e.message; }
    render();
  },
  folderJob: async b => {
    if (!await scansHold()) return render();
    BUSY = b.reveal ? "Writing the job" : "Opening FreeFileSync"; render();
    try { await api("POST", `/api/folders/${encodeURIComponent(b.id)}/job`, { elsewhere: !!b.elsewhere, reveal: !!b.reveal }); ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
  },
  syncJob: async b => {
    // No full reload afterwards: opening a job changes nothing here.
    if (!await scansHold(b.volumes.split(" "))) return render();
    BUSY = b.reveal ? "Writing the job" : "Opening FreeFileSync"; render();
    try { await api("POST", b.url, { kind: b.kind, reveal: !!b.reveal }); ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
  },
  backupDel: b => { if (confirm(`Remove the backup "${b.name}"?\n\nOnly the pairing is removed; volumes and their content stay.`)) act("Removing", () => api("DELETE", `/api/backups/${b.id}`)); },
  backupSuggest: b => act("Creating backup", () => api("POST", "/api/backups", { name: b.name, primary: b.primary, copies: [b.copy] })),
  superFilter: b => { SUPER_FILTER = b.copies; render(); },
  superSort: b => {
    // First click: sensible direction (names A→Z, numbers biggest first); second: reverse; third: back to names.
    if (SUPER_SORT.key !== b.key) SUPER_SORT = { key: b.key, dir: b.key === "name" ? 1 : -1 };
    else if (SUPER_SORT.dir === (b.key === "name" ? 1 : -1)) SUPER_SORT.dir *= -1;
    else SUPER_SORT = { key: "name", dir: 1 };
    render();
  },
  arrange: () => {
    if (ARRANGE && PENDING.length) {
      if (confirm(`Apply ${PENDING.length} pending change${PENDING.length === 1 ? "" : "s"}?\n\nOK applies them; Cancel keeps arranging.`)) { ARRANGE = false; applyLayout(PENDING.map(p => p.op)); }
      return;
    }
    ARRANGE = !ARRANGE; MOVING = null; render();
  },
  expand: b => { EXPANDED.has(b.path) ? EXPANDED.delete(b.path) : EXPANDED.add(b.path); render(); },
  moveOpen: b => { MOVING = MOVING === b.key ? null : b.key; render(); },
  layoutDel: b => queue({ op: "rmdir", path: b.path }, `Delete folder ${b.path} (what was moved into it goes back)`, b.path, null),
  unmove: b => queue({ op: "unmove", from: b.from }, `${b.from} back in place`, b.path, null),
  layoutClear: () => {
    if (!confirm("Put everything back in place?\n\nEvery moved or renamed folder goes back where the rules put it, and the folders you made are removed. The rules stay. Git keeps the old layout.")) return;
    PENDING = []; applyLayout([{ op: "clear" }]);
  },
  rulesOpen: () => { RULES_EDIT = RULES_PREVIEW = null; location.hash = "#/super/rules"; },
  ruleAdd: () => { RULES_EDIT.unshift({ type: "photo", match: "", to: "" }); RULES_PREVIEW = null; render(); },
  ruleDel: b => { RULES_EDIT.splice(+b.index, 1); RULES_PREVIEW = null; render(); },
  ruleMove: b => { const i = +b.index, j = i + +b.by; if (j < 0 || j >= RULES_EDIT.length) return; [RULES_EDIT[i], RULES_EDIT[j]] = [RULES_EDIT[j], RULES_EDIT[i]]; RULES_PREVIEW = null; render(); },
  rulesPreview: async () => {
    BUSY = "Working out what would change"; render();
    try { RULES_PREVIEW = await api("POST", "/api/layout/preview", { rules: RULES_EDIT }); ERR = ""; } catch (e) { ERR = e.message; }
    BUSY = ""; render();
  },
  rulesSave: async () => { await applyLayout([{ op: "rules", rules: RULES_EDIT }]); if (!ERR) { RULES_EDIT = RULES_PREVIEW = null; location.hash = "#/super"; } },
  rulesCancel: () => { RULES_EDIT = RULES_PREVIEW = null; ERR = ""; location.hash = "#/super"; },
  rulesStandard: async () => {
    if (!confirm("Go back to the standard rules?\n\nYour own rules are removed. Moved folders stay. Git keeps the old layout.")) return;
    await applyLayout([{ op: "rules" }]); RULES_EDIT = RULES_PREVIEW = null; render();
  },
  pendingApply: () => applyLayout(PENDING.map(p => p.op)),
  pendingDiscard: () => { PENDING = []; render(); },
  pendingDrop: b => { PENDING.splice(+b.index, 1); render(); },
  folderAdd: () => act("Choose folders in the macOS dialog", () => api("POST", "/api/folders/add")),
  folderRemove: b => { if (confirm(`Remove ${b.name} from the list?\n\nOnly the entry and its recorded file list are removed (git keeps the history). The folder on your Mac is not touched.`)) act("Removing", () => api("DELETE", `/api/folders/${b.id}`).then(() => location.hash = "#/folders")); },
  installUpdate: () => act("Downloading and installing (Backup Manager will restart)", () => api("POST", "/api/update/install")),
  openUrl: b => api("POST", "/api/open", { url: b.url }).catch(e => { ERR = e.message; render(); }),
  checksum: b => act(b.op === "pause" ? "Pausing" : "Starting checksums", () => api("POST", `/api/volumes/${b.uuid}/checksum`, { action: b.op })),
  symptomDel: b => act("Removing", () => api("DELETE", `/api/disks/${encodeURIComponent(b.id)}/symptoms/${b.index}`)),
};
// Collapsible lists (<details data-k>) stay open or closed across re-renders.
const OPEN_LISTS = new Set();
document.addEventListener("toggle", e => { const k = e.target.dataset?.k; if (k) e.target.open ? OPEN_LISTS.add(k) : OPEN_LISTS.delete(k); }, true);
const fold = (k, title, body) => `<details data-k="${esc(k)}" ${OPEN_LISTS.has(k) ? "open" : ""}><summary style="font-size:17px;font-weight:700;color:var(--ink);margin:28px 0 10px">${title}</summary>${body}</details>`;

document.addEventListener("click", e => {
  const el = e.target.closest("[data-act]");
  if (el && !el.disabled) { e.preventDefault(); ACTIONS[el.dataset.act](el.dataset); return; }
  const row = e.target.closest("tr[data-href]");
  if (row) location.hash = row.dataset.href;
});
// Super drive arrange mode: drag a folder row onto another folder (or a breadcrumb).
document.addEventListener("dragstart", e => { const r = e.target.closest?.("[data-drag]"); if (r) e.dataTransfer.setData("text/plain", r.dataset.drag); });
document.addEventListener("dragover", e => { const t = e.target.closest?.("[data-drop]"); if (t) { e.preventDefault(); t.style.outline = "2px solid var(--accent)"; } });
document.addEventListener("dragleave", e => { const t = e.target.closest?.("[data-drop]"); if (t) t.style.outline = ""; });
document.addEventListener("drop", e => {
  const t = e.target.closest?.("[data-drop]"); if (!t) return;
  e.preventDefault(); t.style.outline = "";
  let it; try { it = JSON.parse(e.dataTransfer.getData("text/plain")); } catch { return; }
  // Hold Option (⌥) while dropping to merge the folder's contents into the target instead of putting it inside.
  queueMove(it.path, t.dataset.drop === "/" ? "" : t.dataset.drop, e.altKey);
});

// Where a move of the draft goes.
document.addEventListener("change", e => { const i = e.target.dataset?.movedest; if (i != null && DRAFT[+i]) { DRAFT[+i].dest = e.target.value; draftChanged(); } });
// The rules being edited: keep what is typed; a preview no longer applies.
document.addEventListener("input", e => {
  const d = e.target.dataset; if (!d?.rule || !RULES_EDIT) return;
  RULES_EDIT[+d.rule][d.field] = e.target.value;
  if (RULES_PREVIEW) { RULES_PREVIEW = null; document.getElementById("rules-preview")?.remove(); }
});
document.addEventListener("submit", e => {
  const f = e.target, id = encodeURIComponent(f.dataset.id);
  e.preventDefault();
  const body = Object.fromEntries(new FormData(f));
  if (f.dataset.form === "edit") act("Saving", () => api("POST", `/api/disks/${id}/edit`, body));
  if (f.dataset.form === "mkdir") {
    const path = (f.dataset.base ? f.dataset.base + "/" : "") + (body.name || "").trim();
    if (body.name?.trim()) queue({ op: "mkdir", path }, `New folder ${path}`, path, null); return;
  }
  if (f.dataset.form === "renamedir") {
    // Renaming changes paths: apply it right away, together with anything pending before it.
    const name = (body.name || "").trim();
    applyLayout(PENDING.map(p => p.op).concat([{ op: "rename", path: f.dataset.path, name }])).then(() => { if (!ERR) location.hash = superHref(f.dataset.path.split("/").slice(0, -1).concat(name).join("/")); }); return;
  }
  if (f.dataset.form === "moveto") {
    queueMove(f.dataset.path, (body.to || "").split("/").map(x => x.trim()).filter(Boolean).join("/"), !!body.merge);
    return;
  }
  if (f.dataset.form === "supersearch") { location.hash = body.q ? "#/super/search/" + encodeURIComponent(body.q) : "#/super"; return; }
  if (f.dataset.form === "search") { location.hash = "#/search/" + encodeURIComponent(body.q || ""); return; }
  if (f.dataset.form === "rename") { act("Renaming", () => api("POST", `/api/backups/${id}/rename`, body)); return; }
  if (f.dataset.form === "backup") {
    const copies = [...f.querySelectorAll("input[name=copy]:checked")].map(x => x.value);
    act("Saving backup", () => api("POST", "/api/backups", { name: body.name, primary: body.primary, copies })); return;
  }
  if (f.dataset.form === "symptom") act("Saving", () => api("POST", `/api/disks/${id}/symptoms`, body));
});
const btn = (label, data, cls = "") => `<button class="${cls}" ${Object.entries(data).map(([k, v]) => `data-${k}="${esc(v)}"`).join(" ")} ${BUSY ? "disabled" : ""}>${esc(label)}</button>`;

// ---------- changed since the scan ----------
const labelOf = uuid => D?.volume_labels?.[uuid] || uuid;
function changePill(uuid) {
  const c = CHANGES[uuid];
  return !c ? "" : c.state === "unchanged" ? pill("ok", "unchanged since the scan") : c.state === "changed" ? pill("warn", "changed since the scan") : pill("", "can't tell if changed: rescan");
}
const changeCounts = c => [[c.added, "added"], [c.removed, "removed"], [c.modified, "modified"]].filter(([n]) => n).map(([n, t]) => `${num(n)} ${t}`).join(", ");
/// Of these volumes (all when not given), the ones whose scan may no longer be right.
const staleVolumes = uuids => Object.keys(CHANGES).filter(u => CHANGES[u].state !== "unchanged" && (!uuids || uuids.includes(u))).sort((a, b) => labelOf(a).localeCompare(labelOf(b)));
function changesNote(uuids) {
  const l = staleVolumes(uuids);
  if (!l.length) return "";
  return `<div class="card" style="margin:12px 0"><b>Rescan first: this page uses the last scans</b><table style="margin-top:6px">${l.map(u => { const c = CHANGES[u], here = CONTENT.find(x => x.volume.uuid === u)?.mount;
    return `<tr><td><a href="#/content/${esc(u)}"><b>${esc(labelOf(u))}</b></a> <span class="${c.state === "changed" ? "warnt" : "sub"}">${c.state === "changed" ? `changed since its scan of ${day(c.scanned_at)}: ${changeCounts(c)}` : `can't tell if it changed since its scan of ${day(c.scanned_at)}`}</span></td>
      <td class="r">${scanJob(u) ? `<span class="sub">scanning…</span>` : here ? btn("Rescan", { act: "scan", uuid: u }) : `<span class="sub">connect it to rescan</span>`}</td></tr>`; }).join("")}</table></div>`;
}
/// Before a job is opened: look at the connected drives again and ask when a scan may be out of date.
async function scansHold(uuids) {
  // A busy drive (its Trash being emptied, just connected) can take a minute to answer: say so, and do not wait that long.
  BUSY = "Checking whether the drives changed since their scans"; render();
  let timer;
  const late = await Promise.race([loadChanges(true).then(() => false), new Promise(r => { timer = setTimeout(() => r(true), 15000); })]);
  clearTimeout(timer);
  BUSY = ""; render();
  if (late) return confirm("A drive is busy\n\nIt has not told yet whether its files changed since the last scan. This happens while a Trash is being emptied, or just after connecting a drive.\n\nPress Cancel and try again in a few minutes, or OK to open the job from the last scans anyway: it may miss files or list wrong ones.");
  const l = staleVolumes(uuids);
  return !l.length || confirm(`Rescan first?\n\n${l.map(u => `${labelOf(u)}: ${CHANGES[u].state === "changed" ? "changed since its last scan (" + changeCounts(CHANGES[u]) + ")" : "can't tell if it changed since its last scan"}`).join("\n")}\n\nThe job is made from the last scans and may miss files or list wrong ones. Press Cancel to rescan first, or OK to open the job anyway.`);
}

// ---------- page ----------
function header(tab) {
  const g = GIT && GIT.repo ? `${GIT.changes ? GIT.changes + " uncommitted · " : ""}${GIT.ahead ? GIT.ahead + " to push · " : ""}${GIT.behind ? GIT.behind + " to pull · " : ""}last commit ${when(GIT.last_commit)}` : "data folder is not a git repository";
  return `<div class="top"><div><h1>Backup Manager</h1>
    <div class="sub">Read from macOS. Files are never changed; only empty folders and video caches can be cleaned, when you ask.</div></div>
    <div class="sync"><span>${esc(g)}${GIT?.sync_error ? `<span class="sub" style="display:block;max-width:360px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(GIT.sync_error)}">Automatic sync: ${esc(GIT.sync_error)}</span>` : ""}</span>${GIT && GIT.repo ? btn("Sync", { act: "sync" }) : ""}${GIT && GIT.repo && GIT.ahead && GIT.behind ? btn("Merge…", { act: "merge" }) + btn("Use GitHub's Data…", { act: "restore" }) : ""}<button onclick="chat.toggle()" title="Ask about your drives, files and backups (⇧⌘A)">Assistant</button><a href="#/help" class="sub">Help</a><span class="sub">v${esc(UPDATE?.current || "")}</span></div></div>
    ${UPDATE?.newer ? `<div class="job" style="margin-top:12px;background:var(--okb)"><div class="hd"><span><b>Backup Manager ${esc(UPDATE.latest)} is available</b> <span class="sub">(you have ${esc(UPDATE.current)})</span>${UPDATE.notes ? `<div class="sub" style="white-space:pre-wrap">${esc(UPDATE.notes)}</div>` : ""}</span>
      ${UPDATE.download ? btn("Download & Install", { act: "installUpdate" }, "primary") : UPDATE.url ? btn("Release page", { act: "openUrl", url: UPDATE.url }) : ""}</div></div>` : ""}
    <nav class="tabs"><a href="#/" class="${tab === "drives" ? "on" : ""}">Drives</a><a href="#/health" class="${tab === "health" ? "on" : ""}">Health</a><a href="#/backups" class="${tab === "backups" ? "on" : ""}">Backups</a><a href="#/content" class="${tab === "content" ? "on" : ""}">Volume content</a><a href="#/folders" class="${tab === "folders" ? "on" : ""}">Mac folders</a><a href="#/super" class="${tab === "super" ? "on" : ""}">Super drive</a><a href="#/copies" class="${tab === "copies" ? "on" : ""}">Copies</a><a href="#/duplicates" class="${tab === "duplicates" ? "on" : ""}">Duplicates</a></nav>
    ${ERR ? `<div class="msg">${esc(ERR)}</div>` : ""}
    ${GIT?.update_app ? `<div class="msg">Update Backup Manager on this Mac: the data on GitHub is from a newer version. Nothing is sent or received until then.</div>` : ""}
    ${GIT?.paused ? `<div class="msg">This Mac and GitHub both changed the same data. Nothing was changed here. Automatic sync is paused: choose <b>Merge…</b> to combine both, or <b>Use GitHub's Data…</b>.</div>` : ""}
    ${D?.read_only ? `<div class="msg">This account cannot write to the data folder ${esc(D.read_only)}: nothing you do here will be saved. See <a href="#/help/accounts">Help: other accounts</a>.</div>` : ""}
    ${(D?.hidden_trash || []).map(h => `<div class="card" style="margin-top:12px;background:var(--wab)"><b>The Finder shows the Trash of ${esc(h.name)} empty, but it is not.</b> The files just deleted are in it and still take space. They appear once the drive is connected again.
      <button data-act="reconnect" data-uuid="${esc(h.uuid)}" data-name="${esc(h.name)}" ${h.blocked || BUSY ? "disabled" : ""}>Reconnect</button>${h.blocked ? ` <span class="sub">${esc(h.blocked)}</span>` : ""}</div>`).join("")}
    ${D?.not_responding?.length ? `<div class="msg">macOS is not answering about ${D.not_responding.map(m => esc(m.replace("/Volumes/", ""))).join(", ")}: the drive probably dropped off.
      Unplug it, wait 30 seconds and connect it again (directly, ideally with another cable); if macOS stays stuck, restart the Mac. The app keeps working meanwhile.</div>` : ""}${BUSY ? `<p class="sub">${esc(BUSY)}…</p>` : ""}`;
}

/// The pending layout changes, fixed at the bottom of the window while arranging.
function pendingBar() {
  const show = ARRANGE && PENDING.length && location.hash.startsWith("#/super");
  try { document.body.classList.toggle("haspending", !!show); } catch {}
  return show ? `<div class="pendingbar"><div class="hd"><b>${PENDING.length} pending change${PENDING.length === 1 ? "" : "s"}</b>
      <div class="btns" style="margin:0">${btn(`Apply ${PENDING.length} change${PENDING.length === 1 ? "" : "s"}`, { act: "pendingApply" }, "primary")}${btn("Discard", { act: "pendingDiscard" })}</div></div>
      <ol>${PENDING.map((p, i) => `<li>${esc(p.text)} <button class="mini" data-act="pendingDrop" data-index="${i}" title="Remove">✕</button></li>`).join("")}</ol></div>` : "";
}

function render() {
  // A mistake while building a page shows up instead of leaving the previous screen (e.g. "Loading…") in place.
  try { renderPage(); }
  catch (e) { console.error(e); document.getElementById("app").innerHTML = `<div class="msg">This page could not be shown: ${esc(e.message)}. Go back or reload (⌘R).</div>`; }
}

function renderPage() {
  const el = document.getElementById("app");
  try { document.body.classList.remove("haspending"); } catch {}
  const h = location.hash;
  const tab = h.startsWith("#/health") ? "health" : h.startsWith("#/content") || h.startsWith("#/search") ? "content" : "drives";
  if (h.startsWith("#/backups")) { el.innerHTML = header("backups") + backupsPage(h); return; }
  if (h.startsWith("#/help")) {
    el.innerHTML = header("help") + helpPage();
    const topic = h.split("/")[2];
    if (topic) document.getElementById("help-" + topic)?.scrollIntoView();
    return;
  }
  if (h.startsWith("#/folders")) { el.innerHTML = header("folders") + foldersPage(h); return; }
  if (h.startsWith("#/super")) { el.innerHTML = header("super") + superPage(h) + pendingBar(); return; }
  if (h.startsWith("#/copies")) { el.innerHTML = header("copies") + copiesPage(h); return; }
  if (h.startsWith("#/duplicates")) { el.innerHTML = header("duplicates") + duplicatesPage(h) + dupBar(h); return; }
  if (tab === "content") { el.innerHTML = header(tab) + contentPage(h) + pickBar(h); return; }
  if (!D) { el.innerHTML = header(tab) + (ERR ? "" : `<p class="sub">Loading…</p>`); return; }
  const find = re => { const m = h.match(re); return m && D.disks.find(x => x.disk.id === decodeURIComponent(m[1])); };
  const disk = find(/^#\/disk\/(.+)$/), hd = find(/^#\/health\/([^/]+)$/), hist = find(/^#\/health\/([^/]+)\/(?:fsck|speed|surface)$/);
  const histType = hist && h.split("/").pop();
  el.innerHTML = header(tab) + (disk ? detail(disk) : hist ? checkHistory(hist, histType) : hd ? healthDetail(hd) : tab === "health" ? healthOverview() : overview());
}

/// Space bar; dark when more than 90 % is used.
const ubar = (used, tot) => `<div class="ubar${tot && used / tot > 0.9 ? " full" : ""}"><i style="width:${pct(used, tot)}%"></i></div>`;
const spaceCell = (r, size) => {
  if (!r) return "–";
  const used = r.volumes.reduce((a, x) => a + x.used_bytes, 0);
  // Volumes sharing an APFS container each count the same free space: together they cannot exceed the drive.
  const tot = Math.min(r.volumes.reduce((a, x) => a + x.total_bytes, 0), size || Infinity);
  return `${ubar(used, tot)}<span class="sub">${bytes(tot - used)} free · ${tot && used < tot && pct(used, tot) === 100 ? (Math.floor(used / tot * 1000) / 10).toFixed(1) : pct(used, tot)}% used</span>`;
};
/// The last reading, with the space as it is now when the drive is connected (e.g. after emptying the Trash).
function withSpaceNow(v) {
  const r = last(v.readings), now = D.connected.find(c => c.disk_id === v.disk.id)?.snapshot.volumes;
  if (!r || !now) return r;
  return { ...r, volumes: r.volumes.map(x => { const n = now.find(y => y.uuid === x.uuid); return n ? { ...x, total_bytes: n.total_bytes, used_bytes: n.used_bytes, free_bytes: n.free_bytes } : x; }) };
}
const serialText = d => d.serial || (d.enclosure?.serial_text ? d.enclosure.serial_text : d.enclosure?.serial) || "not reported";
const encName = e => e ? [e.vendor, e.product].filter(Boolean).join(" ") : "";

function overview() {
  const byId = Object.fromEntries(D.disks.map(v => [v.disk.id, v]));
  const conn = D.connected.map(c => {
    const s = c.snapshot, rec = c.disk_id && byId[c.disk_id];
    return `<div class="card"><div class="hd"><b>${esc(rec ? rec.disk.label : s.volumes.map(x => x.name).join(" · "))}</b>
        ${rec ? verdictPill(verdict(rec)) : pill("warn", "new drive")}</div>
      <div class="sub">${esc(s.model || encName(s.enclosure) || "unknown model")} · ${bytes(s.size_bytes)} · ${kind(s)} · ${esc(s.device)}</div>
      <div class="sub">${s.volumes.map(x => `${esc(x.name)} (${esc(x.filesystem || "?")}, ${bytes(x.free_bytes)} free)`).join("<br>")}</div>
      <div class="sub">${esc(s.connection?.summary || s.bus_protocol || "")}</div>
      <div class="btns">${btn("Read", { act: "read", device: s.device }, "primary")}${rec ? `<a href="#/health/${encodeURIComponent(rec.disk.id)}">Health</a>` : ""}</div></div>`;
  }).join("");
  const rows = D.disks.map(v => {
    const d = v.disk, r = withSpaceNow(v), vd = verdict(v), top = vd.reasons.find(x => x.level !== "info");
    return `<tr class="link" data-href="#/disk/${encodeURIComponent(d.id)}">
      <td><b>${esc(d.label)}</b>${v.connected_as ? ` ${pill("ok", "connected")}` : ""}<div class="sub">${esc(d.location || "")}</div></td>
      <td>${esc(d.model || encName(d.enclosure) || "–")}<div class="sub mono">${esc(serialText(d))}</div></td>
      <td class="r num">${bytes(d.size_bytes)}</td><td>${mediaCell(v)}</td>
      <td>${live(v).length === 1 ? formatCell(live(v)[0].filesystem, media(v).kind) : ""}</td>
      <td class="sub">${live(v).length > 1 ? `${live(v).length} volumes` : ""}</td>
      <td class="num" style="min-width:140px">${spaceCell(r, d.size_bytes)}${live(v).length === 1 ? spaceNoteLines(live(v)[0].uuid) : ""}</td>
      <td><a href="#/health/${encodeURIComponent(d.id)}">${verdictPill(vd)}</a>${top ? `<div class="sub">${esc(top.text)}${vd.reasons.filter(x => x.level !== "info").length > 1 ? " …" : ""}</div>` : ""}</td>
      <td>${live(v).length === 1 ? rolePill(live(v)[0].uuid) : ""}</td>
      <td class="r num">${speedCell(v)}</td>
      <td class="sub">${esc(r?.connection?.summary || r?.bus_protocol || "–")}</td>
      <td class="sub">${day(d.last_read)}</td></tr>${live(v).length > 1 ? live(v).map(x => {
        const rv = r?.volumes.find(y => y.uuid === x.uuid);
        return `<tr class="link" data-href="#/disk/${encodeURIComponent(d.id)}"><td style="padding-left:20px">${esc(x.name)}</td><td></td>
          <td class="r num sub">${bytes(x.size_bytes)}</td><td></td><td>${formatCell(x.filesystem, media(v).kind)}</td><td></td>
          <td class="num">${rv ? `${ubar(rv.used_bytes, rv.total_bytes)}<span class="sub">${bytes(rv.free_bytes)} free</span>` : `<span class="sub">not mounted</span>`}${spaceNoteLines(x.uuid)}</td>
          <td></td><td>${rolePill(x.uuid)}</td><td></td><td></td><td></td></tr>`; }).join("") : ""}`;
  }).join("");
  return `<h2>Connected now ${D.connected.length > 1 ? btn("Read all", { act: "read" }) : ""}</h2>
    ${D.connected.length ? `<div class="grid">${conn}</div>` : `<div class="card empty">No external drive connected.</div>`}
    <h2>All drives <span class="sub">${D.disks.length}</span></h2>
    <div class="tw">${D.disks.length ? `<table><tr><th>Label</th><th>Model / serial</th><th class="r">Size</th><th>Type</th><th>Format</th><th>Volumes</th><th>Space (last read)</th><th>Health</th><th>Backup</th><th class="r">Speed</th><th>Connection</th><th>Last read</th></tr>${rows}</table>`
      : `<div class="empty">No drives recorded yet. Connect a drive and press Read.</div>`}</div>`;
}

/// Hard drive or SSD: reported by the disk, else guessed from random-read timing (speed test, or macOS counters).
function media(v) {
  const d = v.disk, k = kind(d);
  if (k !== "–") return { kind: k, how: "reported" };
  const test = last(v.checks.filter(c => c.type === "speed" && c.status === "ok"));
  if (test) return test.speed.random_ms_avg >= 2 ? { kind: "HDD", how: "speed test" } : test.speed.random_ms_avg < 1 ? { kind: "SSD", how: "speed test" } : { kind: "–" };
  const io = last(v.readings.filter(x => !x.after))?.io, ms = io && io.read_ops > 1000 ? msPerOp(io) : null;
  if (ms != null) return ms >= 2 ? { kind: "HDD", how: "read timing" } : ms < 0.5 ? { kind: "SSD", how: "read timing" } : { kind: "–" };
  return { kind: "–" };
}
const mediaCell = v => { const m = media(v); return m.kind === "–" ? "–" : m.how === "reported" ? m.kind : `${m.kind}<div class="sub">from ${m.how}</div>`; };

/// Whether a volume's format suits the drive: { level: "warn" | "info" | "", short, text }.
function formatAdvice(fs, m) {
  const f = (fs || "").toLowerCase();
  if (/exfat|ms-dos|fat32|fat16/.test(f)) return { level: "warn", short: "not recommended", text: "No journal: easily damaged if unplugged without ejecting. Use Mac OS Extended (Journaled) or APFS for backups." };
  if (/ntfs/.test(f)) return { level: "warn", short: "read-only on Mac", text: "macOS can read NTFS but not write it." };
  if (/apfs/.test(f) && m === "HDD") return { level: "warn", short: "not optimal", text: "APFS on a hard drive is slow with many files (scans, Spotlight, Finder), more so when nearly full. Mac OS Extended (Journaled) is better for hard-drive backups." };
  if (/apfs/.test(f) && m === "–") return { level: "info", short: "check", text: "APFS is slow with many files if this is a hard drive; run a speed test to find out." };
  if (/hfs/.test(f) && m === "SSD") return { level: "info", short: "APFS better", text: "On an SSD, APFS is the better format." };
  return { level: "", short: "", text: "" };
}
const fsShort = fs => (fs || "–").replace("Journaled HFS+", "Mac OS Extended (Journaled)").replace("HFS+", "Mac OS Extended");
const formatCell = (fs, m) => { const a = formatAdvice(fs, m);
  return `${esc(fsShort(fs))}${a.level ? `<div><span class="pill ${a.level === "warn" ? "warn" : ""}" title="${esc(a.text)}">${esc(a.short)}</span></div>` : ""}`; };

/// Read speed of a drive: measured (speed test), observed (macOS counters since connected), estimated (link + type).
function speedInfo(v) {
  const d = v.disk, r = last(v.readings), io = r?.io;
  const test = last(v.checks.filter(c => c.type === "speed" && c.status === "ok"));
  const measured = test ? { mbps: speedAvg(test), date: test.finished_at } : null;
  const observed = io && io.bytes_read > 200e6 && io.read_time_ns > 0 ? { mbps: io.bytes_read / (io.read_time_ns / 1e9) / 1e6, read: io.bytes_read } : null;
  const bps = r?.connection?.link_bps;
  const link = bps == null ? null : bps < 1e9 ? bps / 8e6 * 0.75 : bps < 6e9 ? 420 : bps < 11e9 ? 900 : bps / 8e6 * 0.8;
  const k = media(v).kind, nvme = /pci|nvme/i.test(r?.bus_protocol || "");
  const mediaMbps = k === "SSD" ? (nvme ? 2000 : 500) : 130;
  const why = [k === "–" ? "assuming a portable hard drive (~130 MB/s)" : k === "SSD" ? `${nvme ? "NVMe" : "SATA"} SSD (~${mediaMbps} MB/s)` : "hard drive (~130 MB/s)",
               link != null ? `${r.connection.summary.split(";")[0]} (~${Math.round(link)} MB/s in practice)` : "connection unknown"];
  const estimated = { mbps: link != null ? Math.min(link, mediaMbps) : mediaMbps, why: why.join(", "), limit: link != null && link < mediaMbps ? "connection" : "drive" };
  const best = measured?.mbps || observed?.mbps || estimated.mbps;
  const used = r ? r.volumes.reduce((a, x) => a + x.used_bytes, 0) : null;
  return { measured, observed, estimated, best, used };
}

/// A volume's backup role, from D.backups.
function roleOf(uuid) {
  for (const b of Object.values(D.backups || {})) {
    if (b.primary === uuid) return { role: "primary", backup: b, text: `Primary · ${b.name}${b.copies.length ? "" : " (no copy yet)"}` };
    if (b.copies.includes(uuid)) return { role: "copy", backup: b, text: `Copy of ${D.volume_labels[b.primary] || b.name}` };
  }
  return { role: "none", text: "" };
}
const rolePill = uuid => { const r = roleOf(uuid); return r.role === "none" ? `<span class="sub">–</span>` : pill(r.role === "primary" ? "ok" : "", r.text); };
function roleSelect(uuid) {
  const r = roleOf(uuid);
  const opts = [["none", "", "Not in a backup"], ["primary", "", "Primary"]].concat(Object.values(D.backups || {}).filter(b => b.primary !== uuid)
    .map(b => ["copy", b.id, `Copy of ${b.name} (${D.volume_labels[b.primary] || ""})`]));
  return `<select data-role="${esc(uuid)}" ${BUSY ? "disabled" : ""}>${opts.map(([role, id, t]) =>
    `<option value="${role}|${esc(id)}" ${r.role === role && (role !== "copy" || r.backup.id === id) ? "selected" : ""}>${esc(t)}</option>`).join("")}</select>`;
}
document.addEventListener("change", e => {
  const sel = e.target.closest("select[data-role]");
  if (!sel) return;
  const [role, backup] = sel.value.split("|");
  act("Saving", () => api("POST", `/api/volumes/${sel.dataset.role}/role`, { role, backup }));
});

/// Speed for the drives table: the best figure and where it comes from.
function speedCell(v) {
  if (!v.readings.length) return "–";
  const sp = speedInfo(v);
  const [val, src] = sp.measured ? [sp.measured.mbps, "measured"] : sp.observed ? [sp.observed.mbps, "observed"] : [sp.estimated.mbps, "estimated"];
  const slow = sp.measured && sp.measured.mbps < sp.estimated.mbps * 0.5;
  return `<span class="${slow ? "warnt" : ""}">${src === "estimated" ? "~" : ""}${Math.round(val)} MB/s</span><div class="sub">${src}${slow ? " · slow" : ""}</div>`;
}

function detail(v) {
  const d = v.disk, r = withSpaceNow(v), id = d.id;
  const e = d.enclosure;
  const volRows = list => list.map(x => {
    const rv = r?.volumes.find(y => y.uuid === x.uuid);
    const gone = r && !rv && !x.obsolete;
    return `<tr><td><b>${esc(x.name)}</b>${x.obsolete ? ` ${pill("", "obsolete")}` : ""}<div class="sub mono">${esc(x.uuid)}</div>
        ${gone ? btn("Mark obsolete", { act: "obsolete", uuid: x.uuid, label: x.name, on: "1" }) : x.obsolete ? `<div class="sub">since ${day(x.obsolete)}</div><div class="btns">${btn("Not obsolete", { act: "obsolete", uuid: x.uuid })}${btn("Remove for good…", { act: "volumeRemove", uuid: x.uuid, label: x.name })}</div>` : ""}</td>
      <td>${esc(fsShort(x.filesystem))}${x.case_sensitive ? " · case-sensitive" : ""}${x.encrypted ? " · encrypted" : ""}${(a => a.level ? `<div class="${a.level === "warn" ? "warnt" : "sub"}" style="font-size:12px">${esc(a.text)}</div>` : "")(formatAdvice(x.filesystem, media(v).kind))}</td>
      <td class="r num">${bytes(x.size_bytes)}</td>
      <td class="num" style="min-width:140px">${rv ? `${ubar(rv.used_bytes, rv.total_bytes)}<span class="sub">${bytes(rv.used_bytes)} used · ${bytes(rv.free_bytes)} free</span>` : "<span class='sub'>not in last read</span>"}${x.obsolete ? "" : spaceNoteLines(x.uuid)}</td>
      <td>${x.obsolete ? `<span class="sub">–</span>` : roleSelect(x.uuid)}</td>
      <td class="sub">${day(x.first_seen)}</td></tr>`;
  }).join("");
  const vols = volRows(live(v)), oldVols = v.volumes.filter(x => x.obsolete);
  const hidden = d.identity_source ? "" : "not reported: the USB enclosure answers instead of the disk";
  return `<p class="sub"><a href="#/">← All drives</a></p>
    <div class="hd"><h2 style="margin:6px 0">${esc(d.label)}</h2><a href="#/health/${encodeURIComponent(id)}">${verdictPill(verdict(v))}</a></div>
    <div class="cols">
      <div class="card"><div class="lbl">Disk</div><dl>
        <dt>Model</dt><dd>${esc([d.vendor, d.model].filter(Boolean).join(" ") || hidden)}${d.identity_source === "smart" ? ` <span class="sub">(via SMART)</span>` : ""}</dd>
        <dt>Serial</dt><dd class="mono">${esc(d.serial || hidden)}</dd>
        <dt>Firmware</dt><dd>${esc(d.firmware || "–")}</dd>
        <dt>Size</dt><dd>${bytes(d.size_bytes)} · ${(m => m.kind === "–" ? "HDD or SSD unknown" : m.kind + (m.how !== "reported" ? ` <span class="sub">(from ${m.how})</span>` : ""))(media(v))}${d.block_size ? ` · ${d.block_size}-byte blocks` : ""}</dd>
        <dt>Partition map</dt><dd>${esc(d.partition_scheme || "–")}</dd>
        ${(() => { const sp = speedInfo(v), mb = x => `${Math.round(x)} MB/s`;
          return `<dt>Speed</dt><dd>${sp.measured ? `<b>${mb(sp.measured.mbps)}</b> measured <span class="sub">(speed test ${day(sp.measured.date)})</span>` : sp.observed ? `<b>${mb(sp.observed.mbps)}</b> observed` : `<b>~${mb(sp.estimated.mbps)}</b> estimated`}
            ${sp.measured && sp.observed ? `<div class="sub">${mb(sp.observed.mbps)} observed since connected (${bytes(sp.observed.read)} read)</div>` : !sp.measured && sp.observed ? `<div class="sub">from ${bytes(sp.observed.read)} read since connected</div>` : ""}
            <div class="sub">${sp.measured || sp.observed ? `Estimate ~${mb(sp.estimated.mbps)}: ` : ""}${esc(sp.estimated.why)}; limited by the ${sp.estimated.limit}.</div>
            ${sp.measured && sp.measured.mbps < sp.estimated.mbps * 0.5 ? `<div class="warnt">Measured speed is less than half the estimate: check cable, port or hub (see Health).</div>` : ""}
            <div class="sub">At ${mb(sp.best)}: reading all data (${bytes(sp.used)}) takes about ${dur(sp.used / (sp.best * 1e6))}; a full surface read about ${dur(d.size_bytes / (sp.best * 1e6))}.</div>
            ${!sp.measured ? `<div class="sub"><a href="#/health/${encodeURIComponent(id)}">Run a speed test</a> for a measured value.</div>` : ""}</dd>`; })()}
        <dt>First seen</dt><dd>${when(d.first_seen)}</dd>
        <dt>Last read</dt><dd>${when(d.last_read)}${v.connected_as ? ` · connected now as ${esc(v.connected_as)}` : ""}</dd>
        <dt>Id</dt><dd class="mono">${esc(id)}</dd></dl>
        ${e ? `<div class="lbl" style="margin-top:14px">USB enclosure</div><dl>
          <dt>Product</dt><dd>${esc(encName(e) || "–")}</dd>
          <dt>Serial</dt><dd class="mono">${esc(e.serial || "–")}${e.serial_text ? ` <span class="sub">= ${esc(e.serial_text)}</span>` : ""}</dd>
          <dt>Firmware</dt><dd>${esc(e.firmware || "–")}</dd></dl>` : ""}</div>
      <div class="card"><div class="lbl">Your details</div>
        <form data-form="edit" data-id="${esc(id)}"><dl>
          <dt>Label</dt><dd><input type="text" name="label" value="${esc(d.label)}" placeholder="the disk's label"></dd>
          <dt>Location</dt><dd><input type="text" name="location" value="${esc(d.location || "")}" placeholder="where it is kept"></dd>
          <dt>Purchased</dt><dd><input type="date" name="purchase_date" value="${esc(d.purchase_date || "")}"></dd>
          <dt>Notes</dt><dd><textarea name="notes">${esc(d.notes || "")}</textarea></dd>
          <dt></dt><dd><button class="primary" ${BUSY ? "disabled" : ""}>Save</button></dd></dl></form></div>
    </div>
    <h2>Volumes</h2>
    <div class="tw"><table><tr><th>Volume</th><th>Filesystem</th><th class="r">Size</th><th>Space (last read)</th><th>Backup role</th><th>First seen</th></tr>${vols}</table></div>
    ${oldVols.length ? `<details data-k="obsolete:${esc(id)}" ${OPEN_LISTS.has("obsolete:" + id) ? "open" : ""} style="margin:10px 0"><summary>${num(oldVols.length)} obsolete volume${oldVols.length === 1 ? "" : "s"} hidden</summary><div class="tw"><table>${volRows(oldVols)}</table></div></details>` : ""}
    <h2>Readings <span class="sub">${v.readings.length}</span></h2>
    <div class="tw"><table><tr><th>Read at</th><th class="r">Used</th><th>Connection</th><th>Device</th></tr>${v.readings.slice().reverse().map(x =>
      `<tr><td>${when(x.read_at)}</td><td class="r num">${bytes(x.volumes.reduce((a, y) => a + y.used_bytes, 0))}</td><td class="sub">${esc(x.connection?.summary || x.bus_protocol || "–")}</td><td class="sub mono">${esc(x.device)}</td></tr>`).join("")}</table></div>
    <p class="btns">${btn("Forget this drive", { act: "forget", id, label: d.label }, "danger")}</p>`;
}

// ---------- health ----------
function healthOverview() {
  const rows = D.disks.map(v => {
    const vd = verdict(v), d = v.disk, job = D.jobs.find(j => j.disk_id === d.id && j.type !== "scan");
    const shown = vd.reasons.filter(x => x.level !== "info").slice(0, 4);
    return `<tr class="link" data-href="#/health/${encodeURIComponent(d.id)}">
      <td><b>${esc(d.label)}</b>${v.connected_as ? ` ${pill("ok", "connected")}` : ""}<div class="sub">${esc(d.model || encName(d.enclosure))} · ${kind(d)}</div></td>
      <td>${verdictPill(vd)}${shown.length ? `<ul class="reasons">${shown.map(x => `<li class="${x.level === "bad" ? "badt" : "warnt"}">${esc(x.text)}</li>`).join("")}</ul>` : ""}</td>
      <td class="sub">${lastCheck(v, "fsck")}</td><td class="sub">${lastCheck(v, "speed")}</td><td class="sub">${lastCheck(v, "surface")}</td><td class="sub">${lastCheck(v, "checksum")}</td>
      <td class="sub" style="min-width:180px">${job ? jobBlock(job, v, true) : day(d.last_read)}</td></tr>`;
  }).join("");
  return `<h2>Health <span class="sub">${D.disks.length} drives</span></h2>
    <div class="tw">${D.disks.length ? `<table><tr><th>Drive</th><th>Verdict</th><th>Filesystem check</th><th>Speed test</th><th>Surface read</th><th>Checksums</th><th>Last read / running</th></tr>${rows}</table>`
      : `<div class="empty">No drives recorded yet.</div>`}</div>
    <p class="sub">Healthy / Watch / At risk combine everything below; open a drive for details and to start checks.
    Rules: errors, failing SMART, unreadable areas, filesystem problems or files changed silently (checksums) → At risk; retries, log errors, slow link, slowing down, age, symptoms, long unpowered, filesystem damage in the past (even after a reformat) → Watch.</p>`;
}
/// Progress of a running check: fraction done (null = unknown), time left, how it was estimated.
function jobProgress(job, v) {
  const elapsed = (Date.now() - new Date(job.started_at)) / 1000;
  if (job.type === "surface" && job.surface) {
    const st = job.surface, rate = st.seconds > 0 ? st.bytes_done / st.seconds : 0;
    return { frac: st.size_bytes ? st.bytes_done / st.size_bytes : 0, left: rate ? (st.size_bytes - st.bytes_done) / rate : null, elapsed, how: `${Math.round(rate / 1e6)} MB/s` };
  }
  if (job.type === "checksum" && job.checksum) {
    const st = job.checksum, rate = st.seconds > 0 ? st.bytes_done / st.seconds : 0;
    return { frac: st.bytes_total ? st.bytes_done / st.bytes_total : 0, left: rate ? (st.bytes_total - st.bytes_done) / rate : null, elapsed,
             how: `${num(st.files_done)} of ${num(st.files_total)} files · ${Math.round(rate / 1e6)} MB/s` };
  }
  if (job.type === "movecheck") { const f = job.progress ?? 0; return { frac: f, left: f > 0.01 ? elapsed * (1 - f) / f : null, elapsed, how: job.detail }; }
  if (job.type === "speed") {
    const f = job.progress ?? 0;
    return { frac: f, left: f > 0.05 ? elapsed * (1 - f) / f : Math.max(5, 30 - elapsed), elapsed, how: f > 0.05 ? "" : "usually about 30 s" };
  }
  if (job.type === "scan") {
    if (job.measuring != null) return { frac: null, left: null, elapsed, how: `the scan is saved; measuring what it does not list (libraries, system folders): ${num(job.measuring)} items so far` };
    const prev = (CONTENT.find(c => c.volume.uuid === job.volume_uuid) || FOLDERS.find(f => f.folder.id === job.volume_uuid))?.last_scan;
    const n = job.scan_files || 0, total = prev && prev.status === "complete" ? prev.files : null;
    if (total) { const f = Math.min(0.99, n / total); return { frac: f, left: f > 0.02 ? elapsed * (1 - f) / f : null, elapsed, how: `${num(n)} of about ${num(total)} files`, about: true }; }
    return { frac: null, left: null, elapsed, how: `${num(n)} files so far · first scan: no estimate yet` };
  }
  if (job.type === "fsck") {
    // diskutil reports no progress: estimate from the last check of the same volume.
    const prev = last(v.checks.filter(c => c.type === "fsck" && c.volume_uuid === job.volume_uuid && c.status !== "failed"));
    const took = prev ? (new Date(prev.finished_at) - new Date(prev.started_at)) / 1000 : null;
    if (took > 0) return { frac: Math.min(0.97, elapsed / took), left: Math.max(0, took - elapsed), elapsed, how: `the last check took ${dur(took)}`, about: true };
    return { frac: null, left: null, elapsed, how: "first check of this volume: no estimate yet" };
  }
  return { frac: null, left: null, elapsed, how: "" };
}

function jobBlock(job, v, compact) {
  const p = jobProgress(job, v), name = { scan: "Content scan", fsck: "Filesystem check", speed: "Speed test", surface: "Surface read", checksum: "Checksums", movecheck: "Checking moved files" }[job.type] || job.type;
  const left = p.left == null ? "" : p.left < 1 && p.frac >= 0.97 ? "finishing…" : `${p.about ? "about " : ""}${dur(p.left)} left`;
  const line = [p.frac != null ? `${(p.frac * 100).toFixed(p.frac < 0.1 ? 1 : 0)} %` : null, left, `running for ${dur(p.elapsed)}`, p.how].filter(Boolean).join(" · ");
  const bar = `<div class="prog ${p.frac == null ? "ind" : ""}"><i style="width:${p.frac == null ? 30 : (p.frac * 100).toFixed(1)}%"></i></div>`;
  return compact ? `<b>${esc(name)}</b>${bar}<span class="sub">${esc(line)}</span>`
    : `<div class="job"><div class="hd"><b>${esc(name)} running</b><span class="sub">${esc(job.detail)}</span></div>${bar}<div class="sub">${esc(line)}</div></div>`;
}

/// Speed test rows; each compared with the drive's first successful test.
function speedTable(rows, all) {
  const first = all.find(c => c.status === "ok");
  const vs = c => {
    if (!first || c === first || c.status !== "ok") return "";
    const d = speedAvg(c) / speedAvg(first) - 1, cls = d < RULES.speedDrop - 1 ? "warnt" : "sub";
    return `<div class="${cls}">${d >= 0 ? "+" : ""}${Math.round(d * 100)} % vs first</div>`;
  };
  return `<table><tr><th>Date</th><th>Sequential MB/s (0 · 25 · 50 · 75 · 95 %)</th><th class="r">Random 4 KiB</th></tr>${rows.map(c =>
    `<tr><td>${when(c.finished_at)}<div class="sub mono">${esc(c.device)}</div></td>
      <td>${c.speed ? c.speed.zones.map(z => num(z.mbps)).join(" · ") + vs(c) : `${pill("bad", c.status)} <span class="sub">${esc(c.summary)}</span>`}</td>
      <td class="r">${c.speed ? `${c.speed.random_ms_avg} ms<div class="sub">p90 ${c.speed.random_ms_p90} ms</div>` : ""}</td></tr>`).join("")}</table>`;
}

const CHECK_NAMES = { scan: ["Content scan", "Content scans"], fsck: ["Filesystem check", "Filesystem checks"], speed: ["Speed test", "Speed tests"], surface: ["Surface read", "Surface reads"], checksum: ["Checksum run", "Checksum runs"] };
const histLink = (v, t) => { const n = v.checks.filter(c => c.type === t).length;
  return n > 1 ? `<p class="sub"><a href="#/health/${encodeURIComponent(v.disk.id)}/${t}">All ${CHECK_NAMES[t][1].toLowerCase()} (${n}) →</a></p>` : ""; };
const statusPill = c => pill(["ok", "complete"].includes(c.status) ? "ok" : ["problems", "failed"].includes(c.status) ? "bad" : "warn", c.status);

/// Full history of one kind of check on one drive, newest first.
function checkHistory(v, t) {
  const id = v.disk.id, all = v.checks.filter(c => c.type === t), rows = all.slice().reverse();
  let table, note = "";
  if (t === "checksum") {
    table = `<table><tr><th>Date</th><th>Volume</th><th>Result</th><th class="r">Verified</th><th class="r">New</th><th class="r">Changed silently</th><th class="r">Unreadable</th><th class="r">Took</th></tr>${rows.map(c => { const st = c.checksum || {};
      return `<tr><td>${when(c.finished_at)}</td><td>${esc(c.volume_name || "")}</td><td>${statusPill(c)}</td><td class="r num">${st.verified ? num(st.verified.files) : "–"}</td>
        <td class="r num">${st.baseline ? num(st.baseline.files) : "–"}</td><td class="r num ${st.mismatch_count ? "badt" : ""}">${num(st.mismatch_count || 0)}</td>
        <td class="r num ${st.unreadable_count ? "badt" : ""}">${num(st.unreadable_count || 0)}</td><td class="r sub">${dur(st.seconds)}</td></tr>`; }).join("")}</table>`;
    note = "Each pause is a separate entry; a resumed run continues where it stopped.";
  } else if (t === "speed") {
    table = speedTable(rows, all);
    note = `Each test reads 256 MiB at 0, 25, 50, 75 and 95 % of the disk (hard drives are slower towards the end), then 300 random 4 KiB reads. A drop of more than ${Math.round((1 - RULES.speedDrop) * 100)} % from the first test makes the drive "Watch".`;
  } else if (t === "fsck") {
    table = `<table><tr><th>Date</th><th>Volume</th><th>Result</th><th>Took</th></tr>${rows.map(c => `<tr><td>${when(c.finished_at)}</td><td>${esc(c.volume_name || "–")}</td>
      <td>${statusPill(c)} <span class="sub">${esc(c.summary)}</span>${c.output ? `<details><summary>Report</summary><pre>${esc(c.output)}</pre></details>` : ""}</td>
      <td class="sub">${dur((new Date(c.finished_at) - new Date(c.started_at)) / 1000)}</td></tr>`).join("")}</table>`;
  } else {
    table = `<table><tr><th>Date</th><th>Result</th><th class="r">Done</th><th class="r">Unreadable</th><th class="r">Slow spots</th><th class="r">Speed</th></tr>${rows.map(c => { const st = c.surface || {};
      return `<tr><td>${when(c.finished_at)}<div class="sub mono">${esc(c.device)}</div></td><td>${statusPill(c)} <span class="sub">${esc(c.summary)}</span></td>
      <td class="r">${st.size_bytes ? (st.bytes_done / st.size_bytes * 100).toFixed(1) + " %" : "–"}</td><td class="r">${st.unreadable ? st.unreadable.length + " MiB" : "–"}</td>
      <td class="r">${st.slow ? st.slow.length : "–"}</td><td class="r">${st.seconds ? Math.round(st.bytes_done / st.seconds / 1e6) + " MB/s" : "–"}</td></tr>`; }).join("")}</table>`;
    note = "Each pause is a separate entry; a resumed read continues the same run.";
  }
  return `<p class="sub"><a href="#/health">← Health</a> · <a href="#/health/${encodeURIComponent(id)}">${esc(v.disk.label)}</a></p>
    <h2 style="margin:6px 0 12px">${CHECK_NAMES[t][1]} · ${esc(v.disk.label)} <span class="sub">${all.length}</span></h2>
    <div class="tw">${all.length ? table : `<div class="empty">Never run.</div>`}</div>${note ? `<p class="sub">${note}</p>` : ""}`;
}

const lastCheck = (v, t) => { const c = last(v.checks.filter(x => x.type === t)); return c ? `${day(c.finished_at)}<br>${esc(c.summary)}` : "never"; };

function healthDetail(v) {
  const d = v.disk, id = d.id, r = last(v.readings), vd = verdict(v), io = r?.io || {}, sm = r?.smart;
  const conn = !!v.connected_as, job = D.jobs.find(j => j.disk_id === id && j.type !== "scan");
  const reasons = g => { const l = vd.reasons.filter(x => x.group === g); return l.length ? `<ul class="reasons">${l.map(x => `<li class="${x.level === "bad" ? "badt" : x.level === "warn" ? "warnt" : "sub"}">${esc(x.text)}</li>`).join("")}</ul>` : `<p class="sub okt">Nothing to report.</p>`; };
  const gbRead = (io.bytes_read || 0) / 1e9, errs = (io.read_errors || 0) + (io.write_errors || 0);

  // A
  const A = `<div class="card"><div class="lbl">At each read (automatic)</div>${r ? `<dl>
      <dt>I/O errors (read / write)</dt><dd>${num(io.read_errors)} / ${num(io.write_errors)}</dd>
      <dt>Retries (read / write)</dt><dd>${num(io.read_retries)} / ${num(io.write_retries)}</dd>
      <dt>Read since connected</dt><dd>${bytes(io.bytes_read)}${gbRead >= 1 ? ` · ${(errs / gbRead).toFixed(3)} errors per GB` : ""}</dd>
      <dt>Time per read</dt><dd>${msPerOp(io) != null ? msPerOp(io).toFixed(2) + " ms" : "–"} <span class="sub">(${num(io.read_ops)} reads)</span></dd>
      <dt>macOS log</dt><dd>${r.log ? `${r.log.count} disk error message${r.log.count === 1 ? "" : "s"} since ${when(r.log.since)}` : "–"}</dd>
      <dt>Connection</dt><dd>${esc(r.connection?.summary || r.bus_protocol || "–")}</dd>
      <dt>Connected since</dt><dd>${when(r.volumes.map(x => x.mounted_at).filter(Boolean).sort()[0])}</dd>
      <dt>Last powered (read)</dt><dd>${when(r.read_at)} <span class="sub">(${daysSince(r.read_at)} days ago)</span></dd>
    </dl>${r.log?.lines?.length ? `<details><summary>Log messages</summary><pre>${esc(r.log.lines.join("\n"))}</pre></details>` : ""}
    ${r.changes?.length ? `<div class="lbl" style="margin-top:10px">Changes at this reading</div><ul class="reasons">${r.changes.map(c => `<li>${esc(c)}</li>`).join("")}</ul>` : ""}` : `<p class="sub">Not read yet.</p>`}
    <div class="lbl" style="margin-top:12px">Findings</div>${reasons("A")}</div>`;

  // B
  const vols = live(v).map(x => {
    const f = last(v.checks.filter(c => c.type === "fsck" && c.volume_uuid === x.uuid));
    return `<tr><td>${esc(x.name)}</td><td>${f ? `${pill(f.status === "ok" ? "ok" : f.status === "problems" ? "bad" : "warn", f.status)} <span class="sub">${day(f.finished_at)}</span>` : "<span class='sub'>never</span>"}</td>
      <td class="r">${conn ? btn("Check", { act: "fsck", id, volume: x.uuid }) : ""}</td></tr>`;
  }).join("");
  const speeds = v.checks.filter(c => c.type === "speed");
  const surf = v.checks.filter(c => c.type === "surface");
  const running = job?.type === "surface" ? job.surface : null, pending = v.surface_pending;
  const sstate = running || pending || last(surf)?.surface;
  const zones = st => st ? `<div class="zones">${st.zones.map(z => { const mx = Math.max(...st.zones.filter(Boolean), 1); return z == null ? `<i class="na" style="height:2px"></i>` : `<i style="height:${Math.max(2, z / mx * 100)}%" title="${z} MB/s"></i>`; }).join("")}</div><div class="sub">MB/s across the disk, start → end</div>` : "";
  const B = `<div class="card"><div class="lbl">Checks you start</div>
    ${job ? jobBlock(job, v, false) : ""}
    ${!conn ? `<p class="sub">Connect the drive to start checks.</p>` : ""}
    <h3 style="font-size:14px;margin:10px 0 4px">Filesystem check <span class="sub">diskutil verifyVolume, only checks, minutes</span></h3>
    <table>${vols}</table>
    ${(() => { const f = last(v.checks.filter(c => c.type === "fsck")); return f?.output ? `<details><summary>Last report (${esc(f.volume_name)})</summary><pre>${esc(f.output)}</pre></details>` : ""; })()}
    ${histLink(v, "fsck")}
    <h3 style="font-size:14px;margin:14px 0 4px">Speed test <span class="sub">raw read at 5 places + 300 random reads, ~30 s, admin password</span></h3>
    ${speeds.length ? speedTable([last(speeds)], speeds) + histLink(v, "speed") : `<p class="sub">Never run.</p>`}
    ${conn ? `<div class="btns">${btn("Run speed test", { act: "speed", id }, "")}</div>` : ""}
    <h3 style="font-size:14px;margin:14px 0 4px">Surface read <span class="sub">reads every byte once, resumable, hours, admin password</span></h3>
    ${sstate ? `<div class="prog"><i style="width:${sstate.bytes_done / sstate.size_bytes * 100}%"></i></div>
      <div class="sub">${(sstate.bytes_done / sstate.size_bytes * 100).toFixed(1)} % · ${bytes(sstate.bytes_done)} of ${bytes(sstate.size_bytes)} · ${sstate.bytes_done < sstate.size_bytes && sstate.seconds > 0 ? `${running ? "" : "about "}${dur((sstate.size_bytes - sstate.bytes_done) / (sstate.bytes_done / sstate.seconds))} left${running ? "" : " when resumed"} · ` : ""}${sstate.seconds ? Math.round(sstate.bytes_done / sstate.seconds / 1e6) : 0} MB/s · ${sstate.unreadable.length} unreadable MiB · ${sstate.slow.length} slow spots${running ? "" : " · " + esc(sstate.status)}${sstate.message ? " · " + esc(sstate.message) : ""}</div>${zones(sstate)}` : `<p class="sub">Never run.</p>`}
    ${conn || running ? `<div class="btns">${running ? btn("Pause", { act: "surface", id, op: "pause" }) : pending ? btn("Resume", { act: "surface", id, op: "resume" }, "primary") + btn("Start over", { act: "surface", id, op: "start" }) : btn("Start surface read", { act: "surface", id, op: "start" })}</div>` : ""}
    ${(() => { const c = last(v.checks.filter(k => k.type === "surface")); return c?.output ? `<details><summary>Why the last run stopped: ${esc(c.surface?.message || "")}</summary><pre>${esc(c.output)}</pre></details>` : ""; })()}
    ${histLink(v, "surface")}
    <h3 style="font-size:14px;margin:14px 0 4px">Checksums <span class="sub">SHA-256 of every file of the last scan; about once a year; hours</span></h3>
    <table>${live(v).map(x => { const c = last(v.checks.filter(k => k.type === "checksum" && k.volume_uuid === x.uuid));
      const pend = (v.checksum_pending || []).find(p => p.volume === x.uuid), run = job?.type === "checksum" && job.volume_uuid === x.uuid;
      const scanned = CONTENT.find(k => k.volume.uuid === x.uuid)?.last_scan;
      return `<tr><td>${esc(x.name)}</td><td>${c ? `${statusPill(c)} <span class="sub">${day(c.finished_at)} · ${esc(c.summary.replace(/^[^:]*: /, ""))}</span>` : `<span class="sub">${v.checksums_known?.[x.uuid] ? "baseline recorded" : "never"}</span>`}</td>
        <td class="r">${run ? btn("Pause", { act: "checksum", uuid: x.uuid, op: "pause" })
          : conn && !job ? (pend ? btn("Resume", { act: "checksum", uuid: x.uuid, op: "resume" }, "primary") + btn("Start over", { act: "checksum", uuid: x.uuid, op: "start" })
            : scanned ? btn(c || v.checksums_known?.[x.uuid] ? "Verify" : "Start", { act: "checksum", uuid: x.uuid, op: "start" }) : `<span class="sub">scan first</span>`) : ""}</td></tr>`; }).join("")}</table>
    ${(() => { const c = last(v.checks.filter(k => k.type === "checksum" && k.checksum)); const st = c?.checksum;
      return st && (st.mismatch_count || st.unreadable_count) ? `<details open><summary class="badt">Problems in the last run</summary><div class="tw"><table>${st.mismatches.map(m =>
        `<tr><td>${esc(m.path)}<div class="sub">content changed, size and date did not</div></td><td class="r num">${bytes(m.size)}</td></tr>`).join("")}${st.unreadable.map(m =>
        `<tr><td>${esc(m.path)}<div class="sub">unreadable: ${esc(m.error || "")}</div></td><td class="r num">${bytes(m.size)}</td></tr>`).join("")}</table></div></details>` : ""; })()}
    ${(() => { const c = last(v.checks.filter(k => k.type === "checksum")); return c?.output ? `<details><summary>Why the last run stopped: ${esc(c.checksum?.message || "")}</summary><pre>${esc(c.output)}</pre></details>` : ""; })()}
    ${histLink(v, "checksum")}
    <p class="sub">The first run records a fingerprint of every file; later runs compare. A file whose content changed while its size and date did not has been damaged silently. Edited files simply get a new fingerprint.</p>
    <div class="lbl" style="margin-top:12px">Findings</div>${reasons("B")}</div>`;

  // C
  const row = (k, val) => val == null ? "" : `<dt>${k}</dt><dd>${val}</dd>`;
  const C = `<div class="card"><div class="lbl">SMART</div>
    <dl><dt>macOS status</dt><dd>${esc(r?.smart_status || "–")}</dd></dl>
    ${sm?.available ? `<dl>${row("Overall", sm.passed == null ? null : sm.passed ? "passed" : "FAILING")}${row("Disk", esc([sm.model, sm.serial].filter(Boolean).join(" · ")) || null)}
      ${row("Power-on hours", sm.power_on_hours != null ? num(sm.power_on_hours) + ` <span class="sub">(${(sm.power_on_hours / 8766).toFixed(1)} years)</span>` : null)}${row("Power cycles", num(sm.power_cycles) === "–" ? null : num(sm.power_cycles))}
      ${row("Temperature", sm.temperature_c != null ? sm.temperature_c + " °C" : null)}${row("Reallocated sectors", sm.reallocated_sectors)}${row("Pending sectors", sm.pending_sectors)}
      ${row("Uncorrectable sectors", sm.uncorrectable_sectors)}${row("Interface (CRC) errors", sm.crc_errors)}${row("Head load cycles", sm.load_cycles != null ? num(sm.load_cycles) : null)}
      ${row("Start/stop count", sm.start_stops)}${row("SSD wear used", sm.percent_used != null ? sm.percent_used + " %" : null)}${row("SSD spare left", sm.available_spare_percent != null ? sm.available_spare_percent + " %" : null)}
      ${row("Media errors", sm.media_errors)}${row("Data written", sm.data_written_bytes != null ? bytes(sm.data_written_bytes) : null)}${row("Unsafe shutdowns", sm.unsafe_shutdowns)}</dl>`
      : `<p class="sub">${sm ? "Not available: " + esc(sm.reason) + "." : D.smartctl ? "Not read yet with smartmontools." : "Details need smartmontools (in Terminal: <span class='mono'>brew install smartmontools</span>), then Read again."} Most USB enclosures on macOS do not pass SMART through.</p>`}
    <div class="lbl" style="margin-top:12px">Findings</div>${reasons("C")}</div>`;

  // D
  const lat = v.readings.filter(x => msPerOp(x.io) != null);
  const D_ = `<div class="card"><div class="lbl">Over time</div>
    <dl><dt>Age</dt><dd>${d.purchase_date ? `${years(daysSince(d.purchase_date)).toFixed(1)} years (bought ${day(d.purchase_date)})` : `unknown <a href="#/disk/${encodeURIComponent(id)}">set purchase date</a>`}</dd>
      <dt>First seen</dt><dd>${day(d.first_seen)} · ${v.readings.length} readings</dd></dl>
    ${lat.length ? `<details open><summary>Readings</summary><table><tr><th>Date</th><th class="r">Errors r/w</th><th class="r">Retries r/w</th><th class="r">ms/read</th><th class="r">Log</th></tr>${lat.slice(-12).reverse().map(x => `<tr><td>${day(x.read_at)}</td><td class="r">${x.io.read_errors}/${x.io.write_errors}</td><td class="r">${x.io.read_retries}/${x.io.write_retries}</td><td class="r">${msPerOp(x.io).toFixed(2)}</td><td class="r">${x.log ? x.log.count : "–"}</td></tr>`).join("")}</table></details>` : ""}
    <div class="lbl" style="margin-top:12px">Things you noticed</div>
    ${(d.symptoms || []).length ? `<table>${d.symptoms.map((s, i) => `<tr><td class="sub">${esc(s.date)}</td><td>${esc(s.text)}</td><td class="r">${btn("Remove", { act: "symptomDel", id, index: i })}</td></tr>`).join("")}</table>` : `<p class="sub">Nothing noted.</p>`}
    <form data-form="symptom" data-id="${esc(id)}" class="btns"><input type="date" name="date" style="max-width:150px"><input type="text" name="text" placeholder="e.g. clicking noise, slow to mount, disconnected" style="flex:1;min-width:200px"><button ${BUSY ? "disabled" : ""}>Add</button></form>
    <div class="lbl" style="margin-top:12px">Findings</div>${reasons("D")}</div>`;

  return `<p class="sub"><a href="#/health">← Health</a> · <a href="#/disk/${encodeURIComponent(id)}">Drive details</a></p>
    <div class="hd"><h2 style="margin:6px 0">${esc(d.label)}</h2>${verdictPill(vd)}</div>
    <div class="cols">${A}${C}</div><div style="height:12px"></div><div class="cols">${B}${D_}</div>`;
}


// ---------- volume content ----------
const KINDS = ["image", "raw", "video", "audio", "document", "sidecar", "other"];
const kbar = kinds => { const tot = Object.values(kinds || {}).reduce((a, b) => a + b, 0) || 1;
  return `<div class="kbar">${KINDS.filter(k => kinds?.[k]).map(k => `<i style="width:${kinds[k] / tot * 100}%;background:var(--k-${k})" title="${k}: ${bytes(kinds[k])}"></i>`).join("")}</div>`; };
const legend = () => `<div class="legend">${KINDS.map(k => `<span><i style="background:var(--k-${k})"></i>${k}</span>`).join("")}</div>`;
const mdate = t => t ? new Date(t * 1000).toLocaleDateString(undefined, { dateStyle: "medium" }) : "–";
const segs = p => p ? p.split("/").map(encodeURIComponent).join("/") : "";
const folderHref = (uuid, p) => `#/content/${uuid}${p ? "/f/" + segs(p) : ""}`;

function fetchView(key, path, body) {
  if (VIEW[key] === undefined) {
    VIEW[key] = "loading";
    api("GET", path, body).then(d => { VIEW[key] = d; }).catch(e => { VIEW[key] = { error: e.message }; }).then(render);
  }
  const v = VIEW[key];
  return v === "loading" ? null : v;
}
const loadingOr = (v, fn) => v == null ? `<p class="sub">Loading…</p>` : v.error ? `<div class="msg">${esc(v.error)}</div>` : fn(v);

function contentPage(h) {
  const parts = h.replace(/^#\//, "").split("/");
  if (parts[0] === "search") return searchPage(decodeURIComponent(parts.slice(1).join("/")));
  if (parts.length === 1) return contentList();
  if (parts[1] === "move") return movePage();
  const uuid = parts[1], c = CONTENT.find(x => x.volume.uuid === uuid);
  if (!c) return `<p class="sub">Unknown volume.</p>`;
  if (parts[2] === "scans") return scanHistory(c);
  return volumePage(c, parts[2] === "f" ? parts.slice(3).map(decodeURIComponent).join("/") : "");
}

const searchBox = (q = "") => `<form data-form="search" class="btns" style="margin:12px 0"><input type="search" name="q" value="${esc(q)}" placeholder="Search file and folder names on all volumes"><button>Search</button></form>`;
const changeText = s => s?.added ? `+${num(s.added.files)} · −${num(s.removed.files)} · ~${num(s.modified.files)}` : "first scan";
/// "drive" for a single-volume drive, "drive/volume" otherwise.
const volName = c => c.volume.obsolete || CONTENT.filter(x => x.volume.disk_id === c.volume.disk_id && !x.volume.obsolete).length > 1 ? `${c.disk_label}/${c.volume.name}` : c.disk_label;
const scanJob = uuid => D.jobs.find(j => j.type === "scan" && j.volume_uuid === uuid);

function contentList() {
  const row = (c, role) => {
    const s = c.last_scan, job = scanJob(c.volume.uuid), uuid = c.volume.uuid;
    return `<tr ${s ? `class="link" data-href="#/content/${uuid}"` : ""}>
      <td style="padding-left:20px"><b>${esc(volName(c))}</b>${role ? ` <span class="sub">${role}</span>` : ""}${c.mount ? ` ${pill("ok", "connected")}` : ""}${s && !job ? ` ${changePill(uuid)}${CHANGES[uuid] ? ` <span class="sub">${c.mount ? `checked ${when(CHANGES[uuid].checked_at)}` : `when last connected, ${day(CHANGES[uuid].checked_at)}`}</span>` : ""}` : ""}</td>
      <td class="r num">${s ? num(s.files) : "–"}</td><td class="r num">${s ? bytes(s.bytes) : "–"}</td>
      <td>${s ? kbar(Object.fromEntries(Object.entries(s.by_kind).map(([k, t]) => [k, t.bytes]))) : ""}</td>
      <td class="sub">${s ? `${day(s.scanned_at)}${s.status !== "complete" ? " · " + esc(s.status) : ""}<br>${changeText(s)}` : "never scanned"}</td>
      <td class="r" style="min-width:200px">${job ? jobBlock(job, null, true) + `<div class="btns" style="justify-content:flex-end">${btn(job.measuring != null ? "Skip measuring" : "Stop", { act: "scanStop", uuid })}</div>`
        : c.mount ? btn(s ? "Rescan" : "Scan", { act: "scan", uuid }, s ? "" : "primary") : ""}</td></tr>`;
  };
  // Grouped by backup: primary first, then its copies; volumes in no backup last.
  const byUuid = Object.fromEntries(CONTENT.map(c => [c.volume.uuid, c])), placed = new Set();
  const head = (title, sub) => `<tr><th colspan="6" style="padding-top:14px;color:var(--ink);font-size:13px">${title}${sub ? ` <span class="sub" style="font-weight:400">${sub}</span>` : ""}</th></tr>`;
  let rows = Object.values(D.backups || {}).sort((a, b) => a.name.localeCompare(b.name)).map(b => {
    const members = [[b.primary, "primary"]].concat(b.copies.map(u => [u, "copy"])).filter(([u]) => byUuid[u]);
    members.forEach(([u]) => placed.add(u));
    return head(`<a href="#/backups">${esc(b.name)}</a>`, "backup") + members.map(([u, r]) => row(byUuid[u], r)).join("");
  }).join("");
  const rest = CONTENT.filter(c => !placed.has(c.volume.uuid) && !c.volume.obsolete), old = CONTENT.filter(c => c.volume.obsolete);
  if (rest.length) rows += (placed.size ? head("Not in a backup") : "") + rest.map(c => row(c, "")).join("");
  // Obsolete volumes are out of the way: closed below the list.
  const oldRow = c => { const uuid = c.volume.uuid, s = c.last_scan;
    return `<tr><td>${s ? `<a href="#/content/${uuid}">${esc(volName(c))}</a>` : esc(volName(c))}<div class="sub">obsolete since ${day(c.volume.obsolete)}</div></td><td class="r num">${s ? num(s.files) + " files" : "never scanned"}</td>
      <td class="r"><div class="btns" style="justify-content:flex-end;margin:0">${btn("Not obsolete", { act: "obsolete", uuid })}${btn("Remove for good…", { act: "volumeRemove", uuid, label: volName(c) })}</div></td></tr>`; };
  const going = D?.moving?.length || 0;
  return `${searchBox()}
    <p class="sub"><a href="#/content/move">Move data between drives →</a> ${[going ? `${num(going)} under way` : "", DRAFT.length ? `${num(DRAFT.length)} in the draft` : ""].filter(Boolean).join(" · ") || "open a volume and tick the folders to move"}</p>
    <div class="tw">${CONTENT.length ? `<table><tr><th>Drive / volume</th><th class="r">Files</th><th class="r">Size</th><th>Types</th><th>Last scan</th><th></th></tr>${rows}</table>`
      : `<div class="empty">No volumes recorded yet: read a drive first.</div>`}</div>${legend()}
    ${old.length ? `<details data-k="obsolete" ${OPEN_LISTS.has("obsolete") ? "open" : ""} style="margin:12px 0"><summary>${num(old.length)} obsolete volume${old.length === 1 ? "" : "s"} hidden</summary>
      <p class="sub">They no longer exist, and their files do not count as copies.</p><div class="tw"><table>${old.map(oldRow).join("")}</table></div></details>` : ""}
    <p class="sub">A scan lists every file with size and date (files are not opened). Inside application libraries
    (Photos, Aperture, Lightroom, Final Cut, iMovie) only the originals are listed; thumbnails, previews and caches are counted, not walked.
    Hidden files are listed too; macOS system files and FreeFileSync's own are only counted. Each scan is committed, so git keeps what changed.</p>`;
}

const sinceScan = (c, here) => `${changePill(Object.keys(CHANGES).find(u => CHANGES[u] === c))} <span class="sub">${here ? "checked" : "when last connected,"} ${when(c.checked_at)}</span>${
  c.state === "changed" ? `<details open><summary>${changeCounts(c)}</summary><pre>${esc(c.folders.map(f => f || "(top of the drive)").join("\n"))}${c.folder_count > c.folders.length ? `\n… ${num(c.folder_count)} folders` : ""}</pre></details>`
  : c.state === "unknown" ? `<div class="sub">${esc(c.reason || "")}</div>` : ""}`;

/// The empty folders of a connected volume. Looked for on the drive when its page is shown, again after 15 seconds at the
/// earliest; the page does not wait, and is drawn again only when the answer changed.
function emptyIn(uuid, path) {
  return (EMPTY[uuid]?.list || []).filter(f => !path || f.path.startsWith(path + "/"));
}
const lookForEmpty = uuid => lookFor(EMPTY, "empty", uuid), lookForCaches = uuid => lookFor(CACHES, "caches", uuid);
function lookFor(store, what, uuid) {
  const e = store[uuid] ||= { at: 0, list: [] };
  if (Date.now() - e.at < 15000) return;
  e.at = Infinity;
  api("GET", `/api/volumes/${uuid}/${what}`).catch(() => []).then(l => {
    e.at = Date.now();
    if (store[uuid] !== e || JSON.stringify(l) === JSON.stringify(e.list)) return;
    e.list = l; if (!window.pageEditing()) render();
  });
}
/// What Final Cut and iMovie can make again; what they may not be able to is listed with the reason, and stays.
function cachesCard(c) {
  const uuid = c.volume.uuid;
  if (!c.mount || scanJob(uuid)) return "";
  lookForCaches(uuid);
  const all = CACHES[uuid].list, can = all.filter(x => !x.keep), kept = all.filter(x => x.keep), sum = l => bytes(l.reduce((n, x) => n + x.bytes, 0));
  if (!all.length) return "";
  const table = l => `<table>${l.map(x => `<tr><td>${esc(x.library)} / <b>${esc(x.event)}</b> / ${esc(x.kind)}${x.keep ? `<div class="sub">${esc(x.keep)}</div>` : ""}</td><td class="r num">${num(x.files)} files</td><td class="r num">${bytes(x.bytes)}</td></tr>`).join("")}</table>`;
  const list = (k, t, l) => l.length ? `<details data-k="${k}:${esc(uuid)}" ${OPEN_LISTS.has(k + ":" + uuid) ? "open" : ""}><summary>${t}</summary>${table(l)}</details>` : "";
  return `<div class="card" style="margin:12px 0"><div class="hd"><span><b>${can.length ? sum(can) + " of video caches" : "Video caches"}</b> <span class="sub">Final Cut makes them again${kept.length ? ` · ${sum(kept)} more kept: proxies, or originals missing` : ""}</span></span>
    ${can.length ? btn("Remove caches…", { act: "cleanCaches", uuid }) : ""}</div>
    ${list("caches", "What can go", can)}${list("cacheskept", "What is kept, and why", kept)}</div>`;
}
function emptyCard(c, path) {
  const uuid = c.volume.uuid;
  if (!c.mount || scanJob(uuid)) return "";
  lookForEmpty(uuid);
  const l = emptyIn(uuid, path), junk = l.filter(f => f.junk).length, shown = 1000;
  if (!l.length) return "";
  return `<div class="card" style="margin:12px 0"><div class="hd"><span><b>${num(l.length)} empty folder${l.length === 1 ? "" : "s"}</b>${path ? " in here" : ""}${junk ? ` <span class="sub">${num(junk)} with only leftover system files (.DS_Store, Thumbs.db…)</span>` : ""}</span>
    ${btn("Clean empty folders…", { act: "cleanEmpty", uuid, path })}</div>
    <details data-k="empty:${esc(uuid)}" ${OPEN_LISTS.has("empty:" + uuid) ? "open" : ""}><summary>Show them</summary><pre>${esc(l.slice(0, shown).map(f => f.path + (f.junk ? "   (leftover files)" : "")).join("\n"))}${l.length > shown ? `\n… ${num(l.length - shown)} more` : ""}</pre></details></div>`;
}

function volumePage(c, path) {
  const uuid = c.volume.uuid, s = c.last_scan, job = scanJob(uuid);
  const v = s ? fetchView("folder:" + uuid + ":" + path, `/api/volumes/${uuid}/folder/${segs(path)}`) : null;
  const crumbs = [`<a href="${folderHref(uuid, "")}">${esc(c.volume.name)}</a>`].concat(path ? path.split("/").map((p, i, a) =>
    i === a.length - 1 ? `<span>/ <b>${esc(p)}</b></span>` : `<a href="${folderHref(uuid, a.slice(0, i + 1).join("/"))}">/ ${esc(p)}</a>`) : []).join(" ");
  const sk = s?.skipped || {};
  const skipTxt = s ? [["system", "system"], ["ds_store", ".DS_Store"], ["apple_double", "._ files"], ["other_hidden", "other hidden or FreeFileSync files"], ["links", "links"], ["library_other", "library items that are not originals"]]
    .filter(([k]) => sk[k]?.files).map(([k, n]) => `${num(sk[k].files)} ${n}${sk[k].bytes ? " (" + bytes(sk[k].bytes) + ")" : ""}`).join(" · ") : "";
  const top = !path && s ? `<div class="cols">
      <div class="card"><div class="lbl">Last scan</div><dl>
        <dt>Scanned</dt><dd>${when(s.scanned_at)} · ${dur(s.duration_s)}${s.status !== "complete" ? " · " + pill("warn", s.status) : ""}</dd>
        ${CHANGES[uuid] ? `<dt>Since then</dt><dd>${sinceScan(CHANGES[uuid], c.mount)}</dd>` : ""}
        <dt>Files</dt><dd>${num(s.files)} in ${num(s.folders)} folders · ${bytes(s.bytes)}</dd>
        <dt>Not listed</dt><dd>${skipTxt || "nothing"}</dd>
        ${c.space ? `<dt>Space used</dt><dd>${bytes(c.space.used)}${c.space.large ? ` · <span class="warnt">${bytes(c.space.gap)} not listed</span>` : ""}</dd>` : ""}
        <dt>Unreadable</dt><dd>${s.errors.length ? `<span class="warnt">${s.errors.length} folder(s)</span>` : "none"}</dd>
        ${c.damaged_count ? `<dt>Damaged</dt><dd class="badt">${num(c.damaged_count)} file${c.damaged_count > 1 ? "s" : ""} cannot be read</dd>` : ""}
        <dt>History</dt><dd><a href="#/content/${uuid}/scans">${c.scan_count} scan${c.scan_count === 1 ? "" : "s"} →</a></dd></dl>
        ${c.space?.large ? `<details open><summary>Where the space not listed is</summary>${c.space.places ? `<table>${c.space.places.filter(p => p.bytes >= 1e8 || p.unreadable).map(p =>
          `<tr><td>${esc(placeName(p))}${p.unreadable ? ` <span class="sub">${num(p.unreadable)} folder${p.unreadable === 1 ? "" : "s"} could not be opened</span>` : ""}</td><td class="r num">${bytes(p.bytes)}</td></tr>`).join("")}
          <tr><td>Not accounted for</td><td class="r num">${bytes(c.space.unexplained)}</td></tr></table>
          <p class="sub">Finder shows and empties only your own account's Trash. Look at what is in the others before emptying them.</p>` : `<p class="sub">${job?.measuring != null ? "Being measured now." : "Rescan to measure it."}</p>`}</details>` : ""}
        ${c.damaged_count ? `<details open><summary>Damaged files</summary><p class="sub">Their names are in the folders, but the filesystem has lost the files: they were not deleted, though they count as removed. Recover them from another copy.</p><pre>${esc(c.damaged.join("\n"))}${c.damaged_count > c.damaged.length ? "\n…" : ""}</pre></details>` : ""}
        ${s.errors.length ? `<details><summary>Unreadable folders</summary><pre>${esc(s.errors.join("\n"))}</pre></details>` : ""}</div>
      <div class="card"><div class="lbl">Changed since the previous scan</div>${s.added ? ["added", "removed", "modified"].map(k =>
        `<details><summary>${k}: ${num(s[k].files)} files · ${bytes(s[k].bytes)}</summary>${s[k].examples.length ? `<pre>${esc(s[k].examples.join("\n"))}${s[k].files > s[k].examples.length ? "\n…" : ""}</pre>` : ""}</details>`).join("")
        : `<p class="sub">First scan of this volume.</p>`}
        <div class="lbl" style="margin-top:12px">Types</div>${kbar(Object.fromEntries(Object.entries(s.by_kind).map(([k, t]) => [k, t.bytes])))}
        <div class="sub">${KINDS.filter(k => s.by_kind[k]).map(k => `${k} ${num(s.by_kind[k].files)} · ${bytes(s.by_kind[k].bytes)}`).join("<br>")}</div></div></div>` : "";
  const folder = v => {
    const picked = PICKED[uuid] || {}, inside = p => Object.keys(picked).some(x => x !== p && (!x || p.startsWith(x + "/")));
    const subs = v.subfolders.map(f => { const p = path ? path + "/" + f.name : f.name; return `<tr class="link" data-href="${folderHref(uuid, p)}">
      <td>${c.volume.obsolete ? "" : `<input type="checkbox" style="width:auto;margin-right:8px" aria-label="Move ${esc(f.name)}" title="Choose this folder to move it to another drive" data-act="pick" data-uuid="${esc(uuid)}" data-path="${esc(p)}" data-bytes="${f.bytes}" ${inside(p) ? "checked disabled" : p in picked ? "checked" : ""}>`}📁 ${esc(f.name)}</td><td class="r num">${num(f.files)}</td><td class="r num">${bytes(f.bytes)}</td><td>${kbar(f.kinds)}</td><td class="sub">${mdate(f.newest)}</td></tr>`; }).join("");
    const files = v.files.map(f => `<tr><td><span style="color:var(--k-${f.kind})">●</span> ${esc(f.name)}</td><td></td><td class="r num">${bytes(f.size)}</td><td class="sub">${f.kind}</td><td class="sub">${mdate(f.mtime)}</td></tr>`).join("");
    return `<div class="tw"><table><tr><th>${num(v.folder.files)} files · ${bytes(v.folder.bytes)}</th><th class="r">Files</th><th class="r">Size</th><th>Types</th><th>Newest</th></tr>${subs}${files}</table>
      ${v.files_direct > v.files_shown ? `<div class="empty">Showing the first ${num(v.files_shown)} of ${num(v.files_direct)} files in this folder.</div>` : ""}</div>`;
  };
  return `<p class="sub"><a href="#/content">← Volume content</a></p>
    <div class="hd"><h2 style="margin:6px 0">${esc(volName(c))}</h2>
      <div class="btns">${job ? btn(job.measuring != null ? "Skip measuring" : "Stop scan", { act: "scanStop", uuid }) : c.mount ? btn("Rescan", { act: "scan", uuid }) : `<span class="sub">connect to rescan</span>`}</div></div>
    ${job ? `<div class="job">${jobBlock(job, null, true)}</div>` : ""}
    ${!s ? `<div class="card empty">Not scanned yet.</div>` : `${top}<div class="hd"><h2>Folders</h2>${path || c.volume.obsolete || "" in (PICKED[uuid] || {}) ? "" : btn("Choose everything to move", { act: "pick", uuid, path: "", bytes: s.bytes })}</div><div class="crumbs">${crumbs}</div>${path ? "" : cachesCard(c)}${emptyCard(c, path)}${loadingOr(v, folder)}
      ${!path ? `<details style="margin-top:14px"><summary>Largest files</summary>${loadingOr(fetchView("largest:" + uuid, `/api/volumes/${uuid}/largest`), l =>
        `<div class="tw"><table>${l.map(f => `<tr><td>${esc(f.path)}</td><td class="r num">${bytes(f.size)}</td><td class="sub">${mdate(f.mtime)}</td></tr>`).join("")}</table></div>`)}</details>` : ""}`}`;
}

// ---------- moving data between drives ----------
/// Like fetchView, but shows the last answer while the new one loads (this page is drawn again every 2 s during a check).
function keptView(key, path) { const v = fetchView(key, path); if (v) KEPT[key] = v; return v || KEPT[key] || null; }
function draftChanged() { try { localStorage.setItem("moveDraft", JSON.stringify(DRAFT)); } catch {} render(); }
const trashBytes = () => Object.fromEntries(Object.entries(TRASH.v || {}).map(([u, t]) => [u, t.bytes]));
/// The folders chosen on this volume, fixed at the bottom of the window.
function pickBar(h) {
  const uuid = h.split("/")[2], l = PICKED[uuid], n = Object.keys(l || {}).length;
  if (!n) return "";
  try { document.body.classList.add("haspending"); } catch {}
  return `<div class="pendingbar"><div class="hd"><b>${"" in l ? "Everything" : `${num(n)} folder${n === 1 ? "" : "s"}`} on ${esc(labelOf(uuid))} · ${bytes(Object.values(l).reduce((a, b) => a + b, 0))}</b>
    <div class="btns" style="margin:0">${btn("Move to another drive…", { act: "pickMove", uuid }, "primary")}${btn("Clear", { act: "pickClear", uuid })}</div></div></div>`;
}
/// The Trash of the connected drives, measured apart (it can take a while); again after a minute.
function lookForTrash() {
  if (Date.now() - TRASH.at < 60000) return;
  TRASH.at = Infinity;
  api("GET", "/api/moves/trash").catch(() => null).then(v => { TRASH = { at: Date.now(), v: v || TRASH.v || {} }; if (!window.pageEditing()) render(); });
}
function draftPreview() {
  const key = JSON.stringify([DRAFT, trashBytes(), CONTENT.map(c => [c.volume.uuid, c.mount, c.last_scan?.scanned_at]), D?.moving]);
  if (PREVIEW.key !== key || Date.now() - PREVIEW.at > 60000) {
    PREVIEW = { key, at: Date.now(), v: PREVIEW.key === key ? PREVIEW.v : null };
    api("POST", "/api/moves/preview", { moves: DRAFT, trash: trashBytes() }).catch(e => ({ error: e.message })).then(v => { if (PREVIEW.key === key) { PREVIEW.v = v; render(); } });
  }
  return PREVIEW.v;
}
const trashCell = u => { const t = TRASH.v?.[u];
  if (!TRASH.v) return `<span class="sub">looking…</span>`;
  if (!t) return `<span class="sub">connect to see</span>`;
  const o = t.owners.filter(x => x.bytes || x.unreadable).map(x => `${x.mine ? "yours" : x.name}: ${x.unreadable ? (x.bytes ? "over " + bytes(x.bytes) : "unknown") : bytes(x.bytes)}`);
  return `${t.unknown ? (t.bytes ? "over " + bytes(t.bytes) : "unknown") : bytes(t.bytes)}${o.length ? `<div class="sub">${esc(o.join(" · "))}</div>` : ""}`; };
const folderName = p => p || "Everything on the volume";

function movePage() {
  if (!D) return `<p class="sub">Loading…</p>`;
  lookForTrash();
  // Once when the page is opened: jobs may have run since. "Look again" does it any time.
  if (D.moving?.length && Date.now() - MOVES_LOOKED > 300000 && !BUSY) {
    MOVES_LOOKED = Date.now();
    api("POST", "/api/moves/look").then(r => { if (r.changed) load(); }).catch(() => {});
  }
  const V = keptView("moves", "/api/moves");
  return `<p class="sub"><a href="#/content">← Volume content</a></p><h2 style="margin:6px 0">Move data between drives</h2>
    <p class="sub">A move takes folders from a backup (its primary and its copies) to another backup, in the same folders. You decide what goes where and how full each drive gets.
      FreeFileSync copies the files and later deletes the old ones; in between, the app checks the content of every new copy.</p>
    ${loadingOr(V, v => `${v.active.map(moveCard).join("")}${draftCard(v)}`)}`;
}

function draftCard(V) {
  if (!DRAFT.length) return `<h2>Draft</h2><div class="card empty">To plan a move, open a volume in <a href="#/content">Volume content</a> and tick the folders, or choose everything. You can plan several moves together and see their effect before anything happens.</div>`;
  const P = draftPreview(), moves = P?.moves || [];
  const state = m => {
    if (!m) return `<span class="sub">working it out…</span>`;
    const short = m.short.map(s => `${esc(s.label)}: needs ${bytes(s.need)}, ${bytes(s.free)} free`).join("; ");
    return { choose: `<span class="sub">choose where it goes</span>`, fits: pill("ok", "fits now"), error: `<span class="badt">${esc(m.error)}</span>`,
      after: `${pill("warn", `fits after move ${m.after.map(i => i + 1).join(", ")}`)} <span class="sub">${short}. First finish ${m.after.length === 1 ? "that move" : "those moves"} and empty the Trash there.</span>`,
      trash: `${pill("warn", "fits only after emptying the Trash")} <span class="sub">${short}</span>`,
      no: `${pill("bad", "does not fit")} <span class="sub">${short}</span>` }[m.state] || "";
  };
  const left = m => {
    if (!m) return "";
    const rows = [["library", "inside photo, video or Lightroom libraries: scans list only their originals, so the app cannot prove a whole library arrived"], ["name", "names FreeFileSync could confuse with other files"],
      ["conflict", "a different file has the same place on the destination: never replaced"], ["twice", "already in another move"]].filter(([k]) => m.left[k].files);
    return rows.map(([k, t]) => `<details><summary class="warnt">${num(m.left[k].files)} file${m.left[k].files === 1 ? " stays" : "s stay"} (${bytes(m.left[k].bytes)}): ${t}</summary><pre>${esc((m.left.examples[k] || []).join("\n"))}${m.left[k].files > 100 ? "\n…" : ""}</pre></details>`).join("");
  };
  const ready = P && !P.error && moves.length === DRAFT.length && moves.every(m => ["fits", "after", "trash"].includes(m.state));
  const order = moves.filter(m => m.order != null).length > 1 ? moves.map((m, i) => [m.order, i + 1]).filter(([o]) => o != null).sort((a, b) => a[0] - b[0]).map(x => x[1]) : [];
  return `<div class="hd"><h2>Draft</h2>${btn("Clear draft", { act: "draftClear" })}</div>
    ${changesNote([...new Set(DRAFT.map(m => m.source).concat((P?.drives || []).map(d => d.uuid)))])}
    ${DRAFT.map((m, i) => { const p = moves[i];
      const own = u => V.destinations.find(d => d.volumes.includes(u));
      return `<div class="card" style="margin-bottom:12px"><div class="hd"><span><b>${i + 1}. From ${esc(own(m.source)?.name || labelOf(m.source))}</b> <span class="sub">${p ? `${num(p.files)} files · ${bytes(p.bytes)}${p.already.files ? ` · ${bytes(p.already.bytes)} already there` : ""}` : ""}</span></span>${btn("Remove", { act: "draftDrop", index: i })}</div>
      <table>${m.folders.map(f => `<tr><td>${esc(folderName(f))}</td><td class="r">${m.folders.length > 1 ? `${btn("Send elsewhere", { act: "draftSplit", index: i, path: f }, "mini")} ${btn("✕", { act: "draftFolder", index: i, path: f }, "mini")}` : ""}</td></tr>`).join("")}</table>
      <div class="btns" style="align-items:center"><span>To</span><select data-movedest="${i}" style="width:auto" ${BUSY ? "disabled" : ""}><option value="" ${m.dest ? "" : "selected"}>choose a backup…</option>${V.destinations.filter(d => !d.volumes.includes(m.source)).map(d =>
        `<option value="${esc(d.id)}" ${d.id === m.dest ? "selected" : ""} ${d.note ? "disabled" : ""}>${esc(d.name)}${d.note ? ` (${esc(d.note)})` : ""}</option>`).join("")}</select> <span>${P?.error ? "" : state(p)}</span></div>
      ${left(p)}</div>`; }).join("")}
    ${P?.error ? `<div class="msg">${esc(P.error)}</div>` : ""}
    ${P?.drives?.length ? `<div class="tw"><table><tr><th>Drive</th><th class="r">Free now</th><th class="r">In the Trash</th><th class="r">Free once copied</th><th class="r">Free at the end</th></tr>${P.drives.map(d =>
      `<tr><td><b>${esc(d.label)}</b>${d.live ? "" : `<div class="sub">not connected: ${d.estimated ? "worked out from its scan" : "as read"} on ${day(d.at)}</div>`}</td><td class="r num">${bytes(d.free)}</td><td class="r num">${trashCell(d.uuid)}</td>
        <td class="r num ${d.copied < 0 ? "warnt" : ""}">${d.copied < 0 ? "−" + bytes(-d.copied) : bytes(d.copied)}</td><td class="r num ${d.emptied < 0 ? "badt" : ""}">${d.emptied < 0 ? "−" + bytes(-d.emptied) : bytes(d.emptied)}</td></tr>`).join("")}</table></div>
      <p class="sub">Files in a Trash take space until you empty it, so “Free now” does not include them. “Free at the end”: after the old files are deleted and the Trash is emptied. Moves under way are counted.</p>` : ""}
    ${order.length > 1 ? `<p class="sub">Order that works: ${order.map(n => `move ${n}`).join(", then ")}.</p>` : ""}
    <div class="btns">${btn(DRAFT.length === 1 ? "Start this move…" : `Start these ${DRAFT.length} moves…`, { act: "draftStart" }, "primary").replace("<button", ready ? "<button" : "<button disabled")}</div>`;
}

function moveCard(a) {
  const m = a.move, total = m.files, all = t => t.files >= total, id = m.id;
  const name = D.backups?.[m.dest]?.name || a.to[0]?.label || "?", from = Object.values(D.backups || {}).find(b => b.primary === m.source || b.copies.includes(m.source))?.name || labelOf(m.source);
  const job = u => D.jobs.find(j => j.type === "movecheck" && j.volume_uuid === u), src = a.from[0];
  const safe = total > 0 && a.verified.files === total, copied = a.to.every(p => all(p.files)), gone = a.from.every(p => !p.files.files);
  const count = t => `${num(t.files)} of ${num(total)} files`;
  const off = (html, no) => no ? html.replace(/<button/g, "<button disabled") : html;
  const open = (p, label, no) => `<div class="btns" style="justify-content:flex-end;margin:0">${off(btn(label, { act: "moveJob", id, volume: p.uuid, reveal: "" }) + btn("Show job file", { act: "moveJob", id, volume: p.uuid, reveal: "1" }), no)}</div>`;
  const line = (p, text, right) => `<tr><td><b>${esc(p.label)}</b>${p.connected ? "" : ` <span class="sub">not connected</span>`}<div class="sub">${text}</div></td><td class="r">${right}</td></tr>`;
  const check = p => { const j = job(p.uuid), n = p.checked.files;
    return j ? `<tr><td colspan="2"><b>${esc(p.label)}</b> ${jobBlock(j, null, true)}<div class="btns">${btn("Pause", { act: "movePause", id, volume: p.uuid })}</div></td></tr>`
      : line(p, `${count(p.checked)} read`, n >= total && safe ? pill("ok", "checked") : n >= total && !a.problem_count ? pill("ok", "read") : off(btn(n >= total ? "Check again" : n ? "Check the rest" : "Check", { act: "moveCheck", id, volume: p.uuid }), !p.connected || !p.files.files)); };
  const step = (n, title, done, body) => `<h3 style="margin:14px 0 4px">${n}. ${title} ${done ? pill("ok", "done") : ""}</h3>${body}`;
  return `<div class="card" style="margin-bottom:12px"><div class="hd"><span><b>${esc(from)} → ${esc(name)}</b> <span class="sub">${num(total)} files · ${bytes(m.bytes)} · started ${day(m.created)}</span></span>
      <div class="btns" style="margin:0">${btn("Look again", { act: "moveLook" })}${btn(gone ? "Finish" : "Stop following…", { act: "moveEnd", id, done: gone ? "1" : "" }, gone ? "primary" : "")}</div></div>
    <details><summary>${num(m.folders.length)} folder${m.folders.length === 1 ? "" : "s"}</summary><pre>${esc(m.folders.map(folderName).join("\n"))}</pre></details>
    <p class="sub">After each Synchronize in FreeFileSync, press <b>Look again</b>.</p>
    ${a.problem_count ? `<details ${a.problem_count < 20 ? "open" : ""}><summary class="badt">${num(a.problem_count)} file${a.problem_count === 1 ? "" : "s"} with a problem: nothing is deleted until ${a.problem_count === 1 ? "it is" : "they are"} solved or left out</summary>
      <table>${a.problems.map(p => `<tr><td>${esc(p.path)}</td><td class="sub">${esc(p.why)}</td></tr>`).join("")}</table><div class="btns">${btn("Leave them out of the move…", { act: "moveDrop", id, n: a.problem_count })}</div></details>` : ""}
    ${step(1, "Copy", copied, `<table>${a.to.map(p => line(p, `${count(p.files)} there`, all(p.files) ? pill("ok", "copied") : open(p, "Open in FreeFileSync", !p.connected || !src.connected))).join("")}</table>`)}
    ${step(2, "Check the content", safe, `<p class="sub">Reads every file of the move (SHA-256) on the source and on each new copy: ${num(a.verified.files)} of ${num(total)} are the same everywhere. Drives can be checked one at a time or together.</p><table>${check(src)}${a.to.map(check).join("")}</table>`)}
    ${step(3, "Delete the old files", safe && gone, safe ? `<p class="sub">They go to the Trash of each drive. All the new copies must be connected too: each file is looked at once more.</p>
      <table>${a.from.map(p => line(p, p.files.files ? `${count(p.files)} still there` : "nothing left of this move", p.files.files ? open(p, "Open in FreeFileSync", !p.connected || a.to.some(t => !t.connected)) : pill("ok", "deleted"))).join("")}</table>`
      : `<p class="sub">Not available until every file is checked on every new copy.</p>`)}
    ${step(4, "Empty the Trash", false, `<p class="sub">The space is free only then. The Finder empties only your own account's Trash: empty the others from their accounts. Rescan the drives afterwards, and use Clean empty folders in Volume content for the folders left behind.</p>
      <table>${a.from.map(p => `<tr><td>${esc(p.label)}</td><td class="r num">${trashCell(p.uuid)}</td></tr>`).join("")}</table>
      <p class="sub">Lightroom and other catalogs still look for these files in the old place: point them to the new one (in PhotoCatalog, <b>Moved…</b>).</p>`)}</div>`;
}
/// On the Backups pages: a move under way makes a primary and its copy differ on purpose.
function movingNote(uuids) {
  const l = (D?.moving || []).filter(m => m.sources.concat(m.dests).some(u => uuids.includes(u)));
  return l.length ? `<div class="card" style="margin:12px 0"><b>Files are being moved</b> <span class="sub">${esc([...new Set(l.flatMap(m => m.sources.concat(m.dests)).filter(u => uuids.includes(u)).map(labelOf))].join(", "))}: differences can be part of the move. Do not copy files back with the jobs here; <a href="#/content/move">follow the move</a> instead.</span></div>` : "";
}

function scanHistory(c) {
  const uuid = c.volume.uuid, v = fetchView("scans:" + uuid, `/api/volumes/${uuid}/scans`);
  const mac = uuid.startsWith("MAC-");
  return `<p class="sub">${mac ? `<a href="#/folders">← Mac folders</a> · <a href="#/folders/${encodeURIComponent(uuid)}">${esc(c.volume.name)}</a>`
    : `<a href="#/content">← Volume content</a> · <a href="#/content/${uuid}">${esc(volName(c))}</a>`}</p>
    <h2 style="margin:6px 0 12px">Content scans · ${esc(c.volume.name)}</h2>${loadingOr(v, list => `<div class="tw"><table>
      <tr><th>Date</th><th>Result</th><th class="r">Files</th><th class="r">Size</th><th>Changes</th><th class="r">Took</th></tr>
      ${list.slice().reverse().map(s => `<tr><td>${when(s.scanned_at)}<div class="sub mono">${esc(s.device)}</div></td><td>${statusPill(s)}${s.message ? `<div class="sub">${esc(s.message)}</div>` : ""}</td>
        <td class="r num">${num(s.files)}</td><td class="r num">${bytes(s.bytes)}</td><td class="sub">${s.added ? `+${num(s.added.files)} (${bytes(s.added.bytes)}) · −${num(s.removed.files)} (${bytes(s.removed.bytes)}) · ~${num(s.modified.files)}` : "–"}</td>
        <td class="r sub">${dur(s.duration_s)}</td></tr>`).join("")}</table></div>`)}
    <p class="sub">The full list of changed files for any scan is in git history (data/files/).</p>`;
}

function searchPage(q) {
  const v = q ? fetchView("search:" + q, `/api/search/${encodeURIComponent(q)}`) : { results: [], total: 0 };
  return `${searchBox(q)}${loadingOr(v, r => `<p class="sub">${num(r.total)} match${r.total === 1 ? "" : "es"}${r.total > r.results.length ? `, first ${r.results.length} shown` : ""}</p>
    ${r.results.length ? `<div class="tw"><table><tr><th>File</th><th>Volume</th><th class="r">Size</th><th>Date</th></tr>${r.results.map(f => {
      const dir = f.path.includes("/") ? f.path.slice(0, f.path.lastIndexOf("/")) : "";
      return `<tr class="link" data-href="${folderHref(f.volume, dir)}"><td>${esc(f.name)}<div class="sub">${esc(dir || "/")}</div></td><td class="sub">${esc(f.disk)}</td><td class="r num">${bytes(f.size)}</td><td class="sub">${mdate(f.mtime)}</td></tr>`; }).join("")}</table></div>` : ""}`)}`;
}


// ---------- backups ----------
/// What is wrong with the libraries of a copy, apart from their originals ("" = nothing).
function libraryNotes(c) {
  const L = c.libraries || [], of = s => L.filter(l => l.state === s), n = (l, w) => `${num(l.length)} librar${l.length === 1 ? "y" : "ies"} ${w}`;
  const inc = of("incomplete"), dif = of("differs"), un = of("unreadable");
  const short = inc.reduce((a, l) => a + l.missing.bytes, 0);
  return { bad: inc.length ? n(inc, `incomplete on the copy (${num(inc.reduce((a, l) => a + l.missing.files, 0))} files, about ${bytes(short)} missing)`) : "",
    warn: [dif.length ? n(dif, "with different contents besides the originals") : "", un.length ? n(un, "could not be read completely") : "",
      c.libraries_unchecked ? `libraries checked only for their originals: rescan the ${c.libraries_unchecked.join(" and the ")}` : ""].filter(Boolean).join(", ") };
}
function copyVerdict(c) {
  if (!c) return { cls: "", text: "not compared: scan both volumes" };
  if (c.content_differs?.files) return { cls: "bad", text: `${num(c.content_differs.files)} files have the same name, size and date but different content (checksums)` };
  const lib = libraryNotes(c);
  if (c.only_primary.files || lib.bad) return { cls: "bad", text: "Incomplete: " + [c.only_primary.files ? `${num(c.only_primary.files)} files (${bytes(c.only_primary.bytes)}) missing on the copy` : "", lib.bad].filter(Boolean).join(", ") };
  // Every yellow reason is named, so that a large one does not hide a small one.
  const extra = c.only_copy.files ? `${num(c.only_copy.files)} only on the copy` : "", moved = c.moved.files ? `${num(c.moved.files)} in other folders` : "";
  if (c.different.files) return { cls: "warn", text: [`${num(c.different.files)} files differ (size or date)`, moved, extra, lib.warn].filter(Boolean).join(", ") };
  const ver = c.verified && c.verified.files === c.identical.files && c.identical.files ? ", verified by checksums" : "";
  if (moved || extra) return { cls: "warn", text: `${lib.warn ? "Not identical" : "Complete, but not identical"}: ${[moved, extra, lib.warn].filter(Boolean).join(", ")}${ver}` };
  if (lib.warn) return { cls: "warn", text: `All listed files are identical, but ${lib.warn}${ver}` };
  return { cls: "ok", text: "Identical copy" + ver };
}
const tallyTxt = t => `${num(t.files)} · ${bytes(t.bytes)}`;

function backupsPage(h) {
  const B = fetchView("backups", "/api/backups");
  const parts = h.replace(/^#\//, "").split("/");
  if (parts.length >= 3) return loadingOr(B, b => compareView(b, decodeURIComponent(parts[1]), decodeURIComponent(parts[2])));
  const every = Object.values(D?.backups || {}).flatMap(b => [b.primary, ...b.copies]);
  return movingNote(every) + changesNote(every) + loadingOr(B, b => {
    const cards = b.backups.map(x => `<div class="card" style="margin-bottom:12px"><div class="hd">
        <form data-form="rename" data-id="${esc(x.backup.id)}" class="btns" style="margin:0;flex:1"><input type="text" name="name" value="${esc(x.backup.name)}" style="font-size:16px;font-weight:600;max-width:360px" aria-label="Backup name"><button ${BUSY ? "disabled" : ""}>Rename</button></form>
        ${btn("Remove", { act: "backupDel", id: x.backup.id, name: x.backup.name }, "danger")}</div>
      <div class="sub">Primary: <b>${esc(x.primary.label)}</b> · scanned ${day(x.primary.scanned)}</div>
      ${x.copies.length ? "" : `<p class="sub">No copy yet: mark a volume as its copy on the Drives page, or below.</p>`}
      <table style="margin-top:8px">${x.copies.map(c => { const v = copyVerdict(c.comparison), m = c.comparison;
        const gap = x.primary.scanned && c.volume.scanned ? Math.abs(new Date(x.primary.scanned) - new Date(c.volume.scanned)) / DAY : 0;
        return `<tr class="${m ? "link" : ""}" ${m ? `data-href="#/backups/${encodeURIComponent(x.backup.id)}/${encodeURIComponent(c.volume.uuid)}"` : ""}>
          <td>Copy: <b>${esc(c.volume.label)}</b><div class="sub">scanned ${day(c.volume.scanned)}${gap > 30 ? ` · <span class="warnt">${Math.round(gap)} days apart from the primary's scan</span>` : ""}</div></td>
          <td>${pill(v.cls, v.text)}${m ? `<div class="sub">identical ${tallyTxt(m.identical)}${m.moved.files ? ` · <span class="warnt">moved ${tallyTxt(m.moved)}</span>` : ""}${m.only_copy.files ? ` · <span class="warnt">only on copy ${tallyTxt(m.only_copy)}</span>` : ""}</div>` : ""}</td>
          <td class="r">${m ? "Compare →" : ""}</td></tr>`; }).join("")}</table></div>`).join("");
    const label = Object.fromEntries(b.volumes.map(v => [v.uuid, v.label]));
    const sugg = b.suggestions.map(x => `<tr><td><b>${esc(label[x.primary])}</b> → ${esc(label[x.copy])}<div class="sub">${esc(x.reason)}</div></td>
      <td class="r">${btn("Create backup", { act: "backupSuggest", primary: x.primary, copy: x.copy, name: (label[x.primary] || "").split("/").pop() }, "primary")}</td></tr>`).join("");
    const free = b.volumes.filter(v => !v.backup);
    return `${b.backups.length ? cards : `<div class="card empty">No backups defined yet.</div>`}
      ${sugg ? `<h2>Suggested</h2><div class="tw"><table>${sugg}</table></div>` : ""}
      <h2>New backup</h2>
      ${free.length >= 2 ? `<div class="card"><form data-form="backup"><dl>
        <dt>Name</dt><dd><input type="text" name="name" placeholder="e.g. Ansel Adams archive"></dd>
        <dt>Primary</dt><dd><select name="primary">${free.map(v => `<option value="${esc(v.uuid)}">${esc(v.label)}</option>`).join("")}</select></dd>
        <dt>Copies</dt><dd>${free.map(v => `<label style="display:block"><input type="checkbox" name="copy" value="${esc(v.uuid)}"> ${esc(v.label)}${v.scanned ? "" : ` <span class="sub">(not scanned)</span>`}</label>`).join("")}</dd>
        <dt></dt><dd><button class="primary" ${BUSY ? "disabled" : ""}>Create</button></dd></dl></form></div>`
        : `<p class="sub">Read at least two drives that are not yet in a backup.</p>`}
      <p class="sub">A copy is compared file by file with its primary (path, size and date, from the last scans). Moved = same name, size and date in another folder.</p>`;
  });
}

/// FreeFileSync jobs for one copy: what each is for, what it does, and buttons to open it.
function syncJobs(id, copy, m) {
  const url = `/api/backups/${encodeURIComponent(id)}/jobs/${encodeURIComponent(copy)}`;
  return `<h2>FreeFileSync jobs</h2>${loadingOr(fetchView(`syncjobs:${id}:${copy}`, url), v => {
    if (!v.jobs.length) {
      // Differences without a job are named: "no job needed" is only for a copy with none.
      const why = [m.different.files ? `${num(m.different.files)} files differ but are not newer on the primary.` : "",
        m.moved.files ? `${num(m.moved.files)} files are in other folders on the copy, with special characters in their names that FreeFileSync could confuse with other files.` : "",
        m.only_copy.files ? `${num(m.only_copy.files)} files are only on the copy, inside application libraries or with special characters in their names.` : "",
        m.libraries?.some(l => l.state === "incomplete") ? "Libraries are incomplete: quit the app that uses them, then mirror the whole primary to the copy in FreeFileSync (it skips what is already there) and check the deletions it lists before you start." : "",
        m.libraries?.some(l => ["differs", "unreadable"].includes(l.state)) ? "Some libraries differ or could not be read completely: see the table above." : "",
        m.libraries_unchecked ? "Libraries were checked only for their originals: rescan both drives to compare the rest." : ""].filter(Boolean);
      return `<p class="sub">${why.length ? `No job for these differences; look at them yourself. ${why.join(" ")}` : "No job needed: the copy has everything the primary has."}</p>`;
    }
    let free = v.free_bytes;
    return `<p class="sub">Open a job and FreeFileSync compares the two drives and lists every action. <b>Nothing is copied or deleted until you press Synchronize there.</b> Run numbered jobs in this order, then rescan the drives that changed.
      FreeFileSync will probably warn that the folders are "significantly different": that is expected, because a job contains only the files that differ. Check that the two drives are the right ones and go on.</p>
    ${v.blocked ? `<p class="warnt">${esc(v.blocked)}</p>` : `<p class="sub">In FreeFileSync the primary is on the left (<span class="mono">${esc(v.from)}</span>), the copy on the right (<span class="mono">${esc(v.to)}</span>).</p>`}
    ${v.jobs.map((j, n) => {
      // Files only on the copy: two alternatives. "keep" fills the primary, "remove" needs no space.
      const keep = j.kind === "keep", choice = keep || j.kind === "remove";
      const before = keep ? v.primary_free_bytes : choice ? null : free, live = keep ? v.primary_free_is_live : v.free_is_live;
      if (!choice && free != null) free -= j.bytes;
      const head = choice && !["keep", "remove"].includes(v.jobs[n - 1]?.kind) ? `<h3>Files only on the copy: keep or remove</h3>
        <p class="sub">Use the job that fits. To keep some and remove others, open one and exclude the rows you do not want in FreeFileSync; then rescan and use the other for the rest.</p>` : "";
      const tight = before != null && j.bytes > before * 0.9;
      const go = (label, reveal, cls) => btn(label, { act: "syncJob", url, kind: j.kind, reveal, volumes: `${id} ${copy}` }, cls).replace("<button", v.blocked ? "<button disabled" : "<button");
      return `${head}<div class="card" style="margin-bottom:12px"><div class="hd"><b>${choice ? "" : `${n + 1}. `}${esc(j.title)}</b><span class="num">${num(j.files)} files · ${bytes(j.bytes)}</span></div>
        <p style="margin:6px 0">${esc(j.intent)}</p>
        <ul class="reasons">${j.effects.map(x => `<li>${esc(x)}</li>`).join("")}${j.warnings.map(x => `<li class="warnt">${esc(x)}</li>`).join("")}
          ${before != null ? `<li class="${j.bytes > before ? "badt" : tight ? "warnt" : "sub"}">Needs ${bytes(j.bytes)}; ${bytes(before)} free on the ${keep ? "primary" : "copy"}${n && !keep ? " after the jobs above" : ""}${live ? "" : " (at its last reading)"}.${j.bytes > before ? " It does not fit." : tight ? " Tight." : ""}</li>` : ""}</ul>
        <details style="margin:6px 0"><summary>Where (largest folders)</summary><table>${j.places.map(x => `<tr><td>${esc(x.path || "(top of the drive)")}</td><td class="r num">${num(x.files)} files</td><td class="r num">${bytes(x.bytes)}</td></tr>`).join("")}</table></details>
        <div class="btns">${go("Open in FreeFileSync", "", "primary")}${go("Show job file", "1", "")}</div></div>`; }).join("")}`; })}`;
}

function compareView(b, id, copy) {
  const x = b.backups.find(y => y.backup.id === id), c = x?.copies.find(y => y.volume.uuid === copy);
  if (!c) return `<p class="sub">Unknown backup.</p>`;
  const m = fetchView(`compare:${id}:${copy}`, `/api/backups/${encodeURIComponent(id)}/compare/${encodeURIComponent(copy)}`);
  return `<p class="sub"><a href="#/backups">← Backups</a></p>
    <h2 style="margin:6px 0">${esc(x.backup.name)}</h2>
    <div class="sub">${esc(x.primary.label)} (scanned ${day(x.primary.scanned)}) → ${esc(c.volume.label)} (scanned ${day(c.volume.scanned)})</div>
    ${movingNote([id, copy])}${changesNote([id, copy])}
    ${loadingOr(m, m => { const v = copyVerdict(m);
      if (m.content_differs) m.content_differs.files = m.content_differs.files || 0;
      const catsAll = [["content_differs", "Same name, size, date but different content", "bad"]];
      const cats = [["identical", "Identical", "ok"], ["only_primary", "Missing on the copy", "bad"], ["different", "Different size or date", "warn"], ["moved", "In another folder on the copy", "warn"], ["only_copy", "Only on the copy", "warn"]];
      const list = (k, rows) => rows.length ? `<details><summary>${cats.concat(catsAll).find(c => c[0] === k)[1]}: ${num(m[k].files)} files${m[k].files > rows.length ? ` (first ${rows.length} shown)` : ""}</summary><div class="tw"><table>${rows.map(f =>
        `<tr><td>${esc(f.path)}${f.other_path ? `<div class="sub">→ ${esc(f.other_path)}</div>` : ""}</td><td class="r num">${bytes(f.size)}${f.other_size != null ? `<div class="sub">copy ${bytes(f.other_size)}</div>` : ""}</td>
          <td class="sub">${mdate(f.mtime)}${f.other_mtime != null ? `<br>copy ${mdate(f.other_mtime)}` : ""}</td></tr>`).join("")}</table></div></details>` : "";
      return `<p>${pill(v.cls, v.text)}</p>
      <p class="sub">${m.verified ? `Checksums: ${tallyTxt(m.verified)} verified identical${m.content_differs?.files ? `, <span class="badt">${tallyTxt(m.content_differs)} with different content</span>` : ""}${m.unverified?.files ? `, ${tallyTxt(m.unverified)} not yet fingerprinted on both drives` : ""}.`
        : "Checksums: run them on both volumes (Health) to verify the copy by content, not just name, size and date."}</p>
      <div class="tw"><table><tr><th></th>${cats.map(c => `<th class="r">${c[1]}</th>`).join("")}</tr>
        <tr><td><b>Whole volume</b></td>${cats.map(c => `<td class="r num ${m[c[0]].files && c[2] === "bad" ? "badt" : m[c[0]].files && c[2] === "warn" ? "warnt" : ""}">${m[c[0]].files ? tallyTxt(m[c[0]]) : "–"}</td>`).join("")}</tr>
        ${m.folders.map(f => `<tr><td>${esc(f.name || "(root files)")}</td>${cats.map(c => `<td class="r num ${f[c[0]].files && c[2] === "bad" ? "badt" : f[c[0]].files && c[2] === "warn" ? "warnt" : "sub"}">${f[c[0]].files ? tallyTxt(f[c[0]]) : "–"}</td>`).join("")}</tr>`).join("")}</table></div>
      ${m.libraries?.length ? `<h2>Libraries, apart from the originals</h2><p class="sub">Databases, edited versions, previews: compared by number of files and size, not file by file.
        Lightroom's previews and helper files, and the render, proxy, thumbnail and cache files of Final Cut, iMovie and Photos, are not needed on a copy: the apps make them again.</p>
        <div class="tw"><table><tr><th>Library</th><th class="r">Primary</th><th class="r">Copy</th><th></th></tr>${m.libraries.map(l => `<tr><td>${esc(l.name)}</td><td class="r num">${tallyTxt(l.primary)}</td>
          <td class="r num">${l.copy ? tallyTxt(l.copy) : "–"}</td><td>${pill(...({ same: ["ok", "Same"], cache: ["", l.copy ? "Only previews or caches differ" : "Not needed on the copy"], incomplete: ["bad", "Incomplete"], differs: ["warn", "Different"], unreadable: ["warn", "Not fully readable"] }[l.state]))}</td></tr>`).join("")}</table></div>` : ""}
      ${syncJobs(id, copy, m)}
      <h2>Files</h2>${["content_differs", "only_primary", "different", "moved", "only_copy"].map(k => list(k, m.examples[k] || [])).join("") || `<p class="sub">No differences in the listed files.</p>`}`; })}`;
}

// ---------- super drive ----------
const superFilterBar = buckets => `<div class="btns" style="margin:0 0 10px">${[["all", `All · ${num(buckets.reduce((a, b) => a + b.files, 0))}`]].concat(buckets.map(b =>
  [b.copies, `${b.copies === "1" ? "Only one copy" : b.copies + " copies"} · ${num(b.files)}`])).map(([k, t]) =>
  btn(t, { act: "superFilter", copies: k }, SUPER_FILTER === k ? (k === "1" ? "danger primary" : "primary") : "")).join("")}</div>`;
const superSearchBox = (q = "") => `<form data-form="supersearch" class="btns" style="margin:12px 0"><input type="search" name="q" value="${esc(q)}" placeholder="Search the super drive: words in the path, e.g. 2019 .cr2"><button>Search</button>${q ? `<a href="#/super">Clear</a>` : ""}</form>`;
const copiesPill = n => n <= 1 ? pill("bad", "1 copy") : pill("ok", `${n} copies`);
const superHref = p => `#/super${p ? "/f/" + segs(p) : ""}`;
function superFileCells(f) {
  const vers = new Set(f.holders.map(x => x.size + ":" + x.mtime)).size;
  return `${esc(f.name)} ${copiesPill(f.copies)}${vers > 1 ? ` ${pill("warn", "versions differ")}` : ""}
    <div class="sub">${f.holders.map(x => `${esc(x.label)}${x.physical ? `: ${esc(x.physical)}` : ""}${vers > 1 ? ` (${bytes(x.size)}, ${mdate(x.mtime)})` : ""}`).join(" · ")}${f.elsewhere.length ? `<br>also: ${f.elsewhere.map(esc).join(" · ")}` : ""}</div>`;
}

function superSearchPage(q) {
  const v = fetchView(`supersearch:${SUPER_FILTER}:${q}`, "/api/super/search", { q, copies: SUPER_FILTER });
  return `${superSearchBox(q)}${loadingOr(v, r => `${superFilterBar(r.buckets)}
    <p class="sub">${num(r.total)} file${r.total === 1 ? "" : "s"} · ${bytes(r.bytes)}${r.total > r.results.length ? ` · first ${r.results.length} shown` : ""}</p>
    ${r.results.length ? `<div class="tw"><table><tr><th>File</th><th>Folder</th><th class="r">Size</th><th>Date</th></tr>${r.results.map(f => {
      const dir = f.path.includes("/") ? f.path.slice(0, f.path.lastIndexOf("/")) : "";
      return `<tr><td>${superFileCells(f)}</td><td class="sub"><a href="${superHref(dir)}">${esc(dir || "/")}</a></td><td class="r num">${bytes(f.size)}</td><td class="sub">${mdate(f.mtime)}</td></tr>`; }).join("")}</table></div>` : ""}`)}`;
}

/// The rules that sort the files (Super drive → Rules…).
const TYPE_NAMES = { audio: "Audio", book: "Books", photo: "Photos", video: "Videos", project: "Video projects", document: "Documents", other: "Other", any: "Any file" };
function rulesPage() {
  return loadingOr(fetchView("layout", "/api/layout"), L => {
    if (!RULES_EDIT) { RULES_EDIT = L.rules.map(r => ({ ...r })); RULES_FROM = JSON.stringify(RULES_EDIT); }
    const field = (i, k, ph) => `<input type="text" data-rule="${i}" data-field="${k}" value="${esc(RULES_EDIT[i][k])}" placeholder="${ph}" style="width:100%;box-sizing:border-box">`;
    const P = RULES_PREVIEW;
    return `<div class="crumbs"><a href="#/super">Super drive</a> <span>/ <b>Rules</b></span></div>
    <p class="sub">Each file goes where the first rule that fits it says. A new kind of content is a new rule. Nothing on the drives changes.</p>
    <div class="tw"><table><tr><th>Files</th><th>In a folder named</th><th>Go to</th><th></th></tr>
      ${RULES_EDIT.map((r, i) => `<tr><td><select data-rule="${i}" data-field="type">${L.types.map(t => `<option value="${t}" ${t === r.type ? "selected" : ""}>${TYPE_NAMES[t] || t}</option>`).join("")}</select></td>
        <td>${field(i, "match", "any folder")}</td><td>${field(i, "to", "Photos/{year}/{month}")}</td>
        <td class="r" style="white-space:nowrap">${btn("↑", { act: "ruleMove", index: i, by: -1 }, "mini")} ${btn("↓", { act: "ruleMove", index: i, by: 1 }, "mini")} ${btn("✕", { act: "ruleDel", index: i }, "mini")}</td></tr>`).join("")}</table></div>
    <div class="btns">${btn("Add rule", { act: "ruleAdd" })}${btn("Preview", { act: "rulesPreview" }, P ? "" : "primary")}${btn("Save rules", { act: "rulesSave" }, P ? "primary" : "")}${btn("Cancel", { act: "rulesCancel" })}${L.standard ? "" : btn("Standard rules", { act: "rulesStandard" }, "danger")}</div>
    ${P ? `<div class="job" id="rules-preview"><div class="hd"><b>${num(P.changed)} of ${num(P.files)} files would be in another folder</b></div>
      ${P.changed ? `<table><tr><th>Folder</th><th class="r">Now</th><th class="r">With these rules</th></tr>${P.rows.filter(x => x.before !== x.after).map(x => `<tr><td>${esc(x.folder)}</td><td class="r num">${num(x.before)}</td><td class="r num">${num(x.after)}</td></tr>`).join("")}</table>
      <details><summary>Examples</summary><table>${P.examples.map(x => `<tr><td class="sub">${esc(x.file)}</td><td>${esc(x.before)} → <b>${esc(x.after)}</b></td></tr>`).join("")}</table></details>` : ""}</div>` : ""}
    <p class="sub"><b>In a folder named</b>: words or names separated by <b>;</b> — <b>*</b> stands for anything, <b>*.gpx</b> for files with that extension; empty = any folder.<br>
      <b>Fields</b>: {year} {month} {event} · {artist} {album} · {author} {title} · {library} · {path} (all the original folders) · {folder} (the named folder and what is below it) · {inside} (only what is below it). A level whose field is not known is left out.</p>`;
  });
}

function superPage(h) {
  if (h.startsWith("#/super/search/")) return superSearchPage(decodeURIComponent(h.slice(15)));
  if (h.startsWith("#/super/rules")) return rulesPage();
  const path = h.startsWith("#/super/f/") ? h.slice(10).split("/").map(decodeURIComponent).join("/") : "";
  const v = fetchView(`super:${SUPER_FILTER}:${path}`, `/api/super/folder/${segs(path)}`, { copies: SUPER_FILTER });
  const href = superHref;
  const dropAttr = p => ARRANGE ? ` data-drop="${esc(p || "/")}"` : "";
  const crumbs = [`<a href="${href("")}"${dropAttr("")}>Super drive</a>`].concat(path ? path.split("/").map((p, i, a) =>
    i === a.length - 1 ? `<span>/ <b>${esc(p)}</b></span>` : `<a href="${href(a.slice(0, i + 1).join("/"))}"${dropAttr(a.slice(0, i + 1).join("/"))}>/ ${esc(p)}</a>`) : []).join(" ");
  const L = ARRANGE ? fetchView("layout", "/api/layout") : null;
  const pendingNew = PENDING.filter(p => p.op.op === "mkdir").map(p => p.op.path);
  // Suggestions for Move…: your folders, pending new ones, and every folder seen so far.
  const seen = [];
  for (const [k, val] of Object.entries(VIEW)) {
    if (!k.startsWith("super:") || !val || !val.subfolders) continue;
    const base = val.path || "";
    if (base) seen.push(base);
    for (const f of val.subfolders) seen.push(base ? base + "/" + f.name : f.name);
  }
  const targets = [...new Set((L?.folders || []).concat(pendingNew, seen))].sort();
  const mover = full => MOVING !== full ? "" : `<tr><td colspan="9" style="background:var(--bg)"><form data-form="moveto" data-path="${esc(full)}" class="btns" style="margin:0">
      Move <b>${esc(full.split("/").pop())}</b> to
      <input type="text" name="to" list="layout-targets" placeholder="folder path, empty = top level" style="max-width:320px" autofocus>
      <datalist id="layout-targets">${targets.filter(t => t !== full && !t.startsWith(full + "/")).map(t => `<option value="${esc(t)}">`).join("")}</datalist>
      <label><input type="checkbox" name="merge" value="1"> merge its contents into that folder</label>
      <button class="primary">Move</button> ${btn("Cancel", { act: "moveOpen", key: full })}</form></td></tr>`;
  const sortHead = (k, t, right) => `<th${right ? ' class="r"' : ""}><a href="#" data-act="superSort" data-key="${k}" title="Sort by ${t.toLowerCase()}" style="color:inherit">${t}${SUPER_SORT.key === k ? (SUPER_SORT.dir > 0 ? " ▲" : " ▼") : ""}</a></th>`;
  const pendingMark = full => {
    const out = PENDING.filter(p => p.path === full), into = PENDING.filter(p => p.target != null && p.target === full), o = out[out.length - 1];
    return o ? (o.target != null ? `→ ${describeTarget(o.target)} · pending` : `${o.op.op === "rmdir" ? "delete" : "back in place"} · pending`)
      : into.length ? `+${into.length} pending` : "";
  };
  // Folder rows, with folders opened in place (▾) shown below their row, indented.
  const rows = (v, base, depth) => sortRows(v.subfolders).map(f => {
    const full = base ? base + "/" + f.name : f.name, open = EXPANDED.has(full), mark = pendingMark(full);
    const icon = f.kind === "user" ? "🗂️" : "📁";
    let children = "";
    if (open) {
      const cv = fetchView(`super:${SUPER_FILTER}:${full}`, `/api/super/folder/${segs(full)}`, { copies: SUPER_FILTER });
      children = cv == null ? `<tr><td colspan="9" class="sub" style="padding-left:${(depth + 1) * 22 + 28}px">Loading…</td></tr>`
        : cv.error ? "" : rows(cv, full, depth + 1)
          + (cv.files_direct ? `<tr><td colspan="9" class="sub" style="padding-left:${(depth + 1) * 22 + 28}px">${num(cv.files_direct)} file${cv.files_direct === 1 ? "" : "s"} directly in ${esc(f.name)} · <a href="${href(full)}">open</a></td></tr>` : "");
    }
    return `<tr class="link" data-href="${href(full)}"${ARRANGE ? ` draggable="true" data-drag="${esc(JSON.stringify({ path: full }))}"` : ""}${dropAttr(full)}>
      <td style="padding-left:${depth * 22 + 10}px"><button class="mini" data-act="expand" data-path="${esc(full)}" title="${open ? "Close" : "Open here"}" style="border:0;background:none;padding:0 4px;margin:0;cursor:pointer">${open ? "▾" : "▸"}</button>${icon} ${esc(f.name)}${ARRANGE && f.moved_from ? ` <span class="sub">moved from ${esc(f.moved_from)}</span> ${btn("Put back", { act: "unmove", from: f.moved_from, path: full }, "mini")}` : ""}${ARRANGE ? ` ${btn("Move…", { act: "moveOpen", key: full }, "mini")}` : ""}${ARRANGE && f.kind === "user" ? ` ${btn("Delete", { act: "layoutDel", path: full }, "danger mini")}` : ""}${mark ? ` <span class="pill" style="background:var(--wab);color:var(--wa)">${esc(mark)}</span>` : ""}</td><td class="r num">${num(f.files)}</td><td class="r num">${bytes(f.bytes)}</td>
      ${[0, 1, 2].map(b => `<td class="r num ${f.bucket_files[b] ? (b === 0 ? "badt" : "") : "sub"}">${f.bucket_files[b] ? `${num(f.bucket_files[b])}<div class="sub">${bytes(f.bucket_bytes[b])}</div>` : "–"}</td>`).join("")}<td class="r num">${f.volumes}</td><td class="sub">${mdate(f.newest)}</td></tr>${ARRANGE ? mover(full) : ""}${children}`; }).join("");
  const arrangeBar = () => !ARRANGE ? "" : `<div class="job" style="margin:0 0 10px">
      <div class="hd"><b>Move folders</b><span class="sub">For the exceptions to the rules: drag a folder onto another or onto the path above, or use Move…. Hold ⌥ Option while dropping to merge its contents into the target (e.g. two spellings of an artist). Changes wait at the bottom until you apply them. Nothing on the drives changes.</span></div>
      <form data-form="mkdir" data-base="${esc(path)}" class="btns" style="margin:6px 0 0"><input type="text" name="name" placeholder="New folder${path ? " in " + esc(path) : ""}" style="max-width:260px"><button>Create folder</button></form>
      ${path ? `<form data-form="renamedir" data-path="${esc(path)}" class="btns" style="margin:6px 0 0"><input type="text" name="name" value="${esc(path.split("/").pop())}" style="max-width:260px"><button>Rename this folder</button></form>` : ""}
      ${L?.moves?.length ? `<details style="margin-top:6px"><summary>Moved folders (${L.moves.length})</summary><table>${L.moves.map(x => `<tr><td>${esc(x.from)}</td><td>→ ${esc(x.to)}</td><td class="r">${btn("Put back", { act: "unmove", from: x.from, path: x.to }, "mini")}</td></tr>`).join("")}</table></details>` : ""}
      ${L?.moves?.length || L?.folders?.length ? `<div class="btns" style="margin:6px 0 0">${btn("Put everything back", { act: "layoutClear" }, "danger")}</div>` : ""}</div>`;
  return loadingOr(v, v => `
    <div class="hd"><h2>Folders</h2><div class="btns" style="margin:0">${btn(ARRANGE ? "Done moving" : "Move folders…", { act: "arrange" }, ARRANGE ? "primary" : "")}${btn("Rules…", { act: "rulesOpen" })}</div></div>${superSearchBox()}<div class="crumbs">${crumbs}</div>${arrangeBar()}${superFilterBar(v.buckets)}
    <div class="tw"><table><tr><th><a href="#" data-act="superSort" data-key="name" title="Sort by name">Name${SUPER_SORT.key === "name" ? (SUPER_SORT.dir > 0 ? " ▲" : " ▼") : ""}</a> <span class="sub" style="font-weight:400">· ${num(v.folder.files)} ${SUPER_FILTER === "all" ? "files" : `files with ${SUPER_FILTER === "1" ? "only one copy" : SUPER_FILTER + " copies"}`} · ${bytes(v.folder.bytes)}</span></th>${[["files", "Files", 1], ["bytes", "Size", 1], ["one", "Only one copy", 1], ["two", "2 copies", 1], ["three", "3+ copies", 1], ["volumes", "Volumes", 1], ["newest", "Newest", 0]]
        .map(([k, t, right]) => sortHead(k, t, right)).join("")}</tr>
      ${rows(v, path, 0)}
      ${sortRows(v.files).map(f => {
        return `<tr><td>${superFileCells(f)}</td>
          <td></td><td class="r num">${bytes(f.size)}</td>${[1, 2, 3].map(n => `<td class="r num ${n === 1 ? "badt" : ""}">${Math.min(f.copies, 3) === n ? "●" : ""}</td>`).join("")}<td class="r num">${f.holders.length}</td><td class="sub">${mdate(f.mtime)}</td></tr>`; }).join("")}</table>
      ${v.files_direct > v.files.length ? `<div class="empty">Showing the first ${num(v.files.length)} of ${num(v.files_direct)} files.</div>` : ""}</div>
    <p class="sub">Every scanned volume and Mac folder in one structure, by type of content. <b>Rules…</b> changes how files are sorted; <b>Move folders…</b> is for the exceptions. Each file says where it really is.</p>`);
}


// ---------- Mac folders ----------
function folderVerdict(st) {
  if (!st) return { cls: "", text: "not scanned" };
  if (!st.files.files) return { cls: "", text: "empty" };
  if (st.not_backed.files) return { cls: "bad", text: `${num(st.not_backed.files)} files (${bytes(st.not_backed.bytes)}) have no copy on a drive` };
  if (st.elsewhere?.files) return { cls: "warn", text: `Every file is on a drive; ${num(st.elsewhere.files)} (${bytes(st.elsewhere.bytes)}) only in a different folder` };
  return { cls: "ok", text: "Every file has a copy on a drive" };
}
const driveList = st => Object.entries(st?.drives || {}).sort((a, b) => b[1] - a[1]).map(([d, n]) => `${esc(d)} (${num(n)})`).join(" · ");

function foldersPage(h) {
  const parts = h.replace(/^#\//, "").split("/");
  if (parts[1]) {
    const f = FOLDERS.find(x => x.folder.id === decodeURIComponent(parts[1]));
    if (!f) return `<p class="sub">Unknown folder.</p>`;
    return parts[2] === "scans" ? scanHistory({ volume: { uuid: f.folder.id, name: f.folder.name }, disk_label: f.folder.machine, scan_count: f.scan_count }) : folderDetail(f);
  }
  const groups = {};
  for (const f of FOLDERS) (groups[`${f.folder.machine} · ${f.folder.user}`] ||= []).push(f);
  const rows = Object.entries(groups).map(([g, list]) => `<tr><th colspan="5" style="padding-top:14px;color:var(--ink);font-size:13px">${esc(g)}${` <span class="sub" style="font-weight:400">${!list[0].on_this_mac ? "on another Mac: view only" : list[0].here ? "on this Mac" : "on this Mac, not readable from this account: view only"}</span>`}</th></tr>` +
    list.map(f => { const s = f.last_scan, st = f.status, v = folderVerdict(st), job = scanJob(f.folder.id), id = f.folder.id;
      return `<tr ${s ? `class="link" data-href="#/folders/${encodeURIComponent(id)}"` : ""}><td style="padding-left:20px"><b>${esc(f.folder.name)}</b><div class="sub mono">${esc(f.folder.path)}</div></td>
        <td class="r num">${s ? `${num(s.files)}<div class="sub">${bytes(s.bytes)}</div>` : "–"}</td>
        <td>${pill(v.cls, v.text)}${st?.backed.files ? `<div class="sub">copies on: ${driveList(st)}</div>` : ""}${st?.elsewhere?.files && st.not_backed.files ? `<div class="sub">${num(st.elsewhere.files)} more in a different folder on a drive</div>` : ""}</td>
        <td class="sub">${s ? day(s.scanned_at) : "never scanned"}</td>
        <td class="r" style="min-width:200px">${job ? jobBlock(job, null, true) + `<div class="btns" style="justify-content:flex-end">${btn("Stop", { act: "scanStop", uuid: id })}</div>`
          : `<div class="btns" style="justify-content:flex-end">${f.here ? btn(s ? "Rescan" : "Scan", { act: "scan", uuid: id }, s ? "" : "primary") : ""}${btn("Remove", { act: "folderRemove", id, name: f.folder.name }, "danger")}</div>`}</td></tr>`; }).join("")).join("");
  return `<div class="btns" style="margin:14px 0">${btn("Add folders…", { act: "folderAdd" }, "primary")}<span class="sub">Folders on this Mac that should be backed up.</span></div>
    <div class="tw">${FOLDERS.length ? `<table><tr><th>Folder</th><th class="r">Files</th><th>Backup</th><th>Last scan</th><th></th></tr>${rows}</table>` : `<div class="empty">No folders yet.</div>`}</div>
    <p class="sub">A file counts as backed up when a drive has it with the same name, in a folder with the same name, with the same size and date
    (so a folder "Trip" matches e.g. PHOTOS/Trip on a drive). A file a drive has with the same name, size and date in a folder with another name
    is shown as <b>in a different folder</b>; a renamed file is not counted as a copy. Rescan the drives and the folder before deciding to remove it from the Mac.
    The list is kept in git, so other accounts and Macs see it; a folder can be scanned only from its own Mac and account.
    Each Mac is known by the name you give it (<b>Backup Manager → This Mac's Name…</b>).</p>`;
}

function folderDetail(f) {
  const id = f.folder.id, s = f.last_scan, job = scanJob(id);
  const st = s ? fetchView("folderstatus:" + id, `/api/folders/${encodeURIComponent(id)}/status`) : null;
  return `<p class="sub"><a href="#/folders">← Mac folders</a></p>
    <div class="hd"><h2 style="margin:6px 0">${esc(f.folder.name)}</h2><div class="btns">${job ? btn("Stop scan", { act: "scanStop", uuid: id }) : f.here ? btn("Rescan", { act: "scan", uuid: id }) : ""}${btn("Remove from list", { act: "folderRemove", id, name: f.folder.name }, "danger")}</div></div>
    <div class="sub mono">${esc(f.folder.path)}</div><div class="sub">${esc(f.folder.machine)} · ${esc(f.folder.user)} · added ${day(f.folder.added)}</div>
    ${job ? `<div class="job">${jobBlock(job, null, true)}</div>` : ""}
    ${!s ? `<div class="card empty" style="margin-top:12px">Not scanned yet.</div>` : loadingOr(st, st => { const v = folderVerdict(st);
      return `<p>${pill(v.cls, v.text)}</p>
      <div class="cols"><div class="card"><div class="lbl">Files</div><dl>
          <dt>In the folder</dt><dd>${tallyTxt(st.files)} <span class="sub">(scanned ${when(s.scanned_at)})</span></dd>
          <dt>With a copy on a drive</dt><dd>${tallyTxt(st.backed)}</dd>
          <dt>Only in a different folder</dt><dd class="${st.elsewhere.files ? "warnt" : ""}">${tallyTxt(st.elsewhere)}</dd>
          <dt>No copy on a drive</dt><dd class="${st.not_backed.files ? "badt" : ""}">${tallyTxt(st.not_backed)}</dd>
          <dt>History</dt><dd><a href="#/folders/${encodeURIComponent(id)}/scans">${f.scan_count} scan${f.scan_count === 1 ? "" : "s"} →</a></dd></dl></div>
        <div class="card"><div class="lbl">Copies found on</div>${Object.keys(st.drives).length || Object.keys(st.elsewhere_drives).length ? `<table>${[...new Set([...Object.keys(st.drives), ...Object.keys(st.elsewhere_drives)])].sort((a, b) => (st.drives[b] || 0) - (st.drives[a] || 0) || (st.elsewhere_drives[b] || 0) - (st.elsewhere_drives[a] || 0)).map(d => `<tr><td>${esc(d)}</td><td class="r num">${st.drives[d] ? `${num(st.drives[d])} files` : "–"}</td><td class="r num sub">${st.elsewhere_drives[d] ? `+ ${num(st.elsewhere_drives[d])} in a different folder` : ""}</td></tr>`).join("")}</table>` : `<p class="sub">No drive has any of these files yet.</p>`}</div></div>
      <h2>By subfolder</h2><div class="tw"><table><tr><th>Subfolder</th><th class="r">Files</th><th class="r">Size</th><th class="r">In a different folder</th><th class="r">No copy on a drive</th></tr>
        ${Object.entries(st.subfolders).sort((a, b) => b[1][3] - a[1][3] || b[1][1] - a[1][1]).map(([n, t]) => `<tr><td>${n ? "📁 " + esc(n) : "(files in the folder itself)"}</td><td class="r num">${num(t[0])}</td><td class="r num">${bytes(t[1])}</td>
          <td class="r num ${t[4] ? "" : "sub"}">${t[4] ? `${num(t[4])} · ${bytes(t[5])}` : "–"}</td>
          <td class="r num ${t[2] ? "badt" : "sub"}">${t[2] ? `${num(t[2])} · ${bytes(t[3])}` : "–"}</td></tr>`).join("")}</table></div>
      ${folderJobCard(f, st)}
      ${st.examples.length ? fold("none:" + id, `Files with no copy on a drive <span class="sub" style="font-weight:400">· ${tallyTxt(st.not_backed)}</span>`, `<div class="tw"><table>${st.examples.map(x => `<tr><td>${esc(x.path)}</td><td class="r num">${bytes(x.size)}</td><td class="sub">${mdate(x.mtime)}</td></tr>`).join("")}</table>
        ${st.not_backed.files > st.examples.length ? `<div class="empty">First ${num(st.examples.length)} of ${num(st.not_backed.files)} shown.</div>` : ""}</div>`) : ""}
      ${st.elsewhere_examples.length ? fold("elsewhere:" + id, `Files on a drive only in a different folder <span class="sub" style="font-weight:400">· ${tallyTxt(st.elsewhere)}</span>`, `<p class="sub">Same name, size and date, in a folder with another name. Rename or move the folder on the drive (or rescan after copying) for them to count as backed up.</p>
        <div class="tw"><table><tr><th>In this folder</th><th class="r">Size</th><th>Date</th><th>On the drive</th></tr>${st.elsewhere_examples.map(x => `<tr><td>${esc(x.path)}</td><td class="r num">${bytes(x.size)}</td><td class="sub">${mdate(x.mtime)}</td><td class="sub mono">${esc(x.other_path)}</td></tr>`).join("")}</table>
        ${st.elsewhere.files > st.elsewhere_examples.length ? `<div class="empty">First ${num(st.elsewhere_examples.length)} of ${num(st.elsewhere.files)} shown.</div>` : ""}</div>`) : ""}`; })}`;
}

/// A FreeFileSync job that copies the folder's files with no copy to a new drive (chosen in FreeFileSync).
function folderJobCard(f, st) {
  if (!st.not_backed.files && !st.elsewhere.files) return "";
  const id = f.folder.id, off = f.here ? "" : " disabled";
  const go = (label, elsewhere, reveal, cls) => btn(label, { act: "folderJob", id, elsewhere: elsewhere ? "1" : "", reveal: reveal ? "1" : "" }, cls).replace("<button", "<button" + off);
  const all = { files: st.not_backed.files + st.elsewhere.files, bytes: st.not_backed.bytes + st.elsewhere.bytes };
  return `<h2>Back up with FreeFileSync</h2><div class="card">
    <p style="margin:0 0 6px">A job that copies ${st.not_backed.files ? `the <b>${num(st.not_backed.files)} file${st.not_backed.files === 1 ? "" : "s"} (${bytes(st.not_backed.bytes)})</b> with no copy on a drive` : "these files"} from <span class="mono">${esc(f.folder.path)}</span>
      to <span class="mono">/Volumes/NEW DRIVE/${esc(f.folder.name)}</span>. <b>In FreeFileSync, choose your drive on the right</b> (keep a folder named “${esc(f.folder.name)}” so the copies are recognised), then Compare.</p>
    <ul class="reasons"><li>Only adds files: deletes and replaces nothing. Nothing is copied until you press Synchronize.</li>
      <li>FreeFileSync may warn that the folders are "significantly different": expected, the job lists only the missing files.</li>
      <li>Photos, Lightroom and other libraries are copied whole (FreeFileSync shows the real size): quit the app that uses them first.</li>
      <li>Then rescan the drive here: the files count as backed up.</li>
      ${f.here ? "" : `<li class="warnt">Open it on ${esc(f.folder.machine)}, from the account ${esc(f.folder.user)}.</li>`}</ul>
    <div class="btns">${st.not_backed.files ? go("Open in FreeFileSync", false, false, "primary") + go("Show job file", false, true, "") : ""}
      ${st.elsewhere.files ? go(`${st.not_backed.files ? "Also" : "Copy"} the ${num(st.elsewhere.files)} in a different folder (${num(all.files)} files · ${bytes(all.bytes)})`, true, false, st.not_backed.files ? "" : "primary") : ""}</div></div>`;
}


// ---------- copies ----------
function copiesPage(h) {
  const filter = decodeURIComponent(h.split("/")[2] || "1");
  const v = fetchView("copies:" + filter, "/api/copies", { copies: filter });
  const names = { "1": "Only one copy", "2": "2 copies", "3+": "More than 2 copies" };
  const bar = v && !v.error ? `<div class="btns" style="margin:14px 0">${v.buckets.map(b =>
    btn(`${names[b.copies]} · ${num(b.files)} · ${bytes(b.bytes)}`, { act: "go", href: "#/copies/" + encodeURIComponent(b.copies) }, b.copies === filter ? (b.copies === "1" ? "danger primary" : "primary") : "")).join("")}</div>` : "";
  const fileTable = list => `<div class="tw"><table><tr><th>File</th><th class="r">Size</th><th>Date</th><th>On</th></tr>${list.map(f => `<tr><td>${esc(f.path)}</td><td class="r num">${bytes(f.size)}</td><td class="sub">${mdate(f.mtime)}</td><td class="sub">${f.places.map(esc).join(" · ")}</td></tr>`).join("")}</table></div>`;
  const rowsTable = (head, rows) => `<div class="tw"><table><tr><th>${head}</th><th class="r">Files</th><th class="r">Size</th></tr>${rows.map(r => `<tr><td>${esc(r.name || "(top level)")}</td><td class="r num">${num(r.files)}</td><td class="r num">${bytes(r.bytes)}</td></tr>`).join("")}</table></div>`;
  return `${bar}${changesNote()}${loadingOr(v, v => `
    <p class="sub">Each file once: copies are the different drives holding it (same file name, in a folder with the same name, same size and date, on the drives themselves). A Mac counts as one drive. From the last scans: rescan before acting.</p>
    ${filter === "1" ? `<p class="badt">These files exist on one drive only: losing that drive loses them.</p>` : filter === "2" ? `<p class="sub">Two copies: the usual backup (a primary and its copy), or a Mac folder and one drive.</p>` : ""}
    ${v.plan ? copiesPlan(v.plan) : ""}
    ${fold("cp:" + filter + ":places", `Where they are <span class="sub" style="font-weight:400">· ${tallyTxt(v.total)}</span>`, rowsTable("Drives", v.places))}
    ${fold("cp:" + filter + ":folders", "By folder", rowsTable("Folder (Super drive)", v.folders))}
    ${fold("cp:" + filter + ":files", `Files${v.total.files > v.files.length ? ` <span class="sub" style="font-weight:400">· first ${num(v.files.length)} of ${num(v.total.files)}</span>` : ""}`, fileTable(v.files))}`)}`;

  function copiesPlan(p) {
    const go = (list, t) => t.here ? btn("Open in FreeFileSync", { act: "deleteJob", list }, "primary") + btn("Show job file", { act: "deleteJob", list, reveal: "1" }) : `<span class="sub">${esc(t.note || "")}</span>`;
    const targets = (prefix, list) => `<table>${list.map(t => `<tr><td>${esc(t.label)}</td><td class="r num">${num(t.files)} files</td><td class="r num">${bytes(t.bytes)}</td><td class="r"><div class="btns" style="justify-content:flex-end">${go(prefix + t.place, t)}</div></td></tr>`).join("")}</table>`;
    const card = (title, tally, text, body, examples, k) => `<div class="card" style="margin-bottom:12px"><div class="hd"><b>${title}</b><span class="num">${tallyTxt(tally)}</span></div>
      <p style="margin:6px 0">${text}</p>${body}${examples.length ? fold("cp:ex:" + k, `<span style="font-size:13px">Files (first ${num(examples.length)})</span>`, fileTable(examples)) : ""}</div>`;
    return `<h2>What can go</h2>
      <p class="sub">A <b>complete backup</b> of a file: a backup (Backups tab) whose primary and copy both hold it. Each button writes a FreeFileSync job: an empty folder on the left, the place on the right, only these files listed, and "delete what is only on the right" to the Trash.
      <b>Nothing is deleted until you review the list in FreeFileSync and press Synchronize.</b> Files inside libraries (Photos, Lightroom…) are never listed${p.skipped.files ? ` (${tallyTxt(p.skipped)} left out: inside a library, or a name FreeFileSync cannot filter exactly)` : ""}. Matched by name, size and date, not by content. Rescan after.</p>
      ${p.mac.length ? card("On a Mac and in a complete backup: OK to delete from the Mac", p.mac_tally, "A Mac folder holds them, and a backup's primary and copy hold them too.", targets("mac:", p.mac), p.mac_examples, "mac") : ""}
      ${p.extra.length ? card("In a complete backup and on another drive: free space there", p.extra_tally, "A backup's primary and copy hold them; this drive, outside that backup, holds a third copy.", targets("extra:", p.extra), p.extra_examples, "extra") : ""}
      ${p.choices.map(c => card(`In ${c.backups.length} complete backups: ${c.backups.map(b => esc(b[1])).join(" and ")}`, { files: c.files, bytes: c.bytes },
        `Each of these backups holds them on its primary and its copy. <b>Choose the backup to remove them from</b>; the other keeps them. Run the job on the primary and on the copy.`,
        c.backups.map(([id, name]) => `<div style="margin-top:8px"><b>Remove from ${esc(name)}</b>${targets(`backup:${c.key}:${id}:`, c.targets[id] || [])}</div>`).join(""), c.examples, c.key)).join("")}
      ${p.no_backup.files ? card("More than 2 copies, no complete backup", p.no_backup, "No backup holds them on both its primary and its copy: nothing is suggested. Pair the drives on the Backups tab, or decide yourself.", "", p.no_backup_examples, "nob") : ""}
      ${!p.mac.length && !p.extra.length && !p.choices.length && !p.no_backup.files ? `<p class="sub">Nothing to suggest.</p>` : ""}`;
  }
}

// ---------- duplicates ----------
/// The choices made on a drive's page that still hold: [{ g, from, files, bytes }].
function dupPicked(id, v) {
  return v.groups.filter(g => DUP_PICKS[id]?.[g.id]).map(g => {
    const from = DUP_PICKS[id][g.id].filter(i => g.folders[i]?.here && g.folders[i].removable.files).sort((a, b) => a - b);
    return { g, from, files: from.reduce((n, i) => n + g.folders[i].removable.files, 0), bytes: from.reduce((n, i) => n + g.folders[i].removable.bytes, 0) };
  }).filter(p => p.from.length && p.from.length < p.g.folders.length);
}
/// Fixed at the bottom of the window while folders are chosen.
function dupBar(h) {
  const id = h.split("/")[2] ? decodeURIComponent(h.split("/")[2]) : "", v = VIEW["duplicates:" + id];
  const l = v?.groups ? dupPicked(id, v) : [];
  try { document.body.classList.toggle("haspending", !!l.length); } catch {}
  if (!l.length) return "";
  const files = l.reduce((n, p) => n + p.files, 0), n = l.reduce((n, p) => n + p.from.length, 0);
  return `<div class="pendingbar"><div class="hd"><b>${num(files)} file${files === 1 ? "" : "s"} to remove from ${num(n)} folder${n === 1 ? "" : "s"} · ${bytes(l.reduce((n, p) => n + p.bytes, 0))}</b>
    <div class="btns" style="margin:0">${btn("Open in FreeFileSync", { act: "duplicatesJob", drive: id, reveal: "" }, "primary")}${btn("Show job file", { act: "duplicatesJob", drive: id, reveal: "1" })}${btn("Clear", { act: "dupClear", drive: id })}</div></div></div>`;
}

function duplicatesPage(h) {
  const id = h.split("/")[2] ? decodeURIComponent(h.split("/")[2]) : "";
  if (!id) return changesNote() + loadingOr(fetchView("duplicates", "/api/duplicates"), v => `
    <p class="sub">Files that are more than once on the <b>same physical drive</b> (all its volumes together; a Mac counts as one drive). The same file on another drive is a copy, not a duplicate.
      Same file = same name, in a folder with the same name, same size and date. From the last scans.</p>
    <div class="tw"><table><tr><th>Drive</th><th class="r">Files duplicated</th><th class="r">Extra copies</th><th class="r">Space they take</th></tr>${v.drives.map(d => d.files
      ? `<tr class="link" data-href="#/duplicates/${encodeURIComponent(d.id)}"><td><b>${esc(d.label)}</b></td><td class="r num">${num(d.files)}</td><td class="r num">${num(d.extra.files)}</td><td class="r num">${bytes(d.extra.bytes)}</td></tr>`
      : `<tr><td>${esc(d.label)}</td><td class="r sub">none</td><td></td><td></td></tr>`).join("")}</table></div>`);
  const show = p => btn("Show in Finder", { act: "finder", volume: p.volume, path: p.path }, "mini");
  const name = p => esc(p.shown || "(top of the drive)");
  return `<p class="sub"><a href="#/duplicates">← Duplicates</a></p>${changesNote(CONTENT.filter(c => c.volume.disk_id === id).map(c => c.volume.uuid))}${loadingOr(fetchView("duplicates:" + id, "/api/duplicates", { drive: id }), v => {
    const row = (g, f, i) => {
      const from = DUP_PICKS[id]?.[g.id] || [], on = from.includes(i), last = !on && from.length >= g.folders.length - 1;
      return `<tr><td>${name(f.place)}</td><td class="r"><div class="btns" style="justify-content:flex-end;margin:0">${f.here ? btn("Show in Finder", { act: "finder", volume: f.place.volume, path: f.place.path }) : ""}${
        !f.removable.files ? `<span class="sub">inside a library, hidden, or a name FreeFileSync cannot filter exactly: no job</span>`
        : !f.here ? `<span class="sub">${esc(f.note || "")}</span>`
        : last ? `<span class="sub">keeps its files</span>`
        : btn(`${on ? "✓ " : ""}Remove ${num(f.removable.files)} from here`, { act: "dupPick", drive: id, group: g.id, from: i }, on ? "primary" : "")}</div></td></tr>`;
    };
    return `<h2 style="margin:6px 0">${esc(v.drive.label)}</h2>
    ${!v.drive.files ? `<p class="sub">No file is on this drive more than once.</p>` : `
    <p><b>${num(v.drive.files)} file${v.drive.files === 1 ? "" : "s"}</b> on this drive more than once. The extra copies: ${tallyTxt(v.drive.extra)}.</p>
    <h2>Folders with the same files${v.groups_total > v.groups.length ? ` <span class="sub" style="font-weight:400">· first ${num(v.groups.length)} of ${num(v.groups_total)}</span>` : ""}</h2>
    <p class="sub"><b>Choose the folders to remove the duplicates from</b>, in as many groups as you want; in each, one folder keeps its files. Then <b>Open in FreeFileSync</b>, at the bottom, makes one job for all of them. <b>Nothing is deleted until you review it there and press Synchronize</b>; they go to the Trash.
      Finish one job before opening another: a file whose other copy is already gone is then left out. Matched by name, size and date, not by content. If the drive has a backup, do the same there. Rescan after.</p>
    ${v.groups.map(g => `<div class="card" style="margin-bottom:12px"><div class="hd"><b>${num(g.files)} file${g.files === 1 ? "" : "s"} in ${g.folders.length} places</b><span class="num">${bytes(g.extra.bytes)} extra</span></div>
      <table>${g.folders.map((f, i) => row(g, f, i)).join("")}</table></div>`).join("")}
    ${fold("dup:" + id + ":files", `Files${v.drive.files > v.list.length ? ` <span class="sub" style="font-weight:400">· largest ${num(v.list.length)} of ${num(v.drive.files)}</span>` : ""}`,
      `<div class="tw"><table><tr><th>File</th><th class="r">Size</th><th>Date</th><th>Where</th></tr>${v.list.map(f =>
        `<tr><td>${esc(f.name)}</td><td class="r num">${bytes(f.size)}</td><td class="sub">${mdate(f.mtime)}</td><td class="sub">${f.places.map(p => `<div>${name(p)} ${show(p)}</div>`).join("")}</td></tr>`).join("")}</table></div>`)}`}`; })}`;
}

// ---------- help ----------
function helpPage() {
  const info = fetchView("info", "/api/info") || {};
  const repo = (info.remote || "").replace(/^git@github\.com:/, "https://github.com/").replace(/\.git$/, "");
  const link = (u, t) => u ? `<a href="#" data-act="openUrl" data-url="${esc(u)}">${esc(t || u)}</a>` : esc(t || "");
  const sec = (id, title, body) => `<div class="card" id="help-${id}" style="margin-bottom:12px"><h3 style="font-size:16px;margin:0 0 8px">${title}</h3>${body}</div>`;
  const ol = items => `<ol style="margin:4px 0 0;padding-left:20px">${items.map(i => `<li style="margin:4px 0">${i}</li>`).join("")}</ol>`;
  const ul = items => `<ul style="margin:4px 0 0;padding-left:20px">${items.map(i => `<li style="margin:4px 0">${i}</li>`).join("")}</ul>`;
  const code = t => `<span class="mono" style="font-size:12px">${esc(t)}</span>`;
  return `<h2>Help</h2>
    <p class="sub">Backup Manager ${esc(info.version || "")} · data folder ${code(info.data_folder || "")} (branch ${code(info.branch || "")}) · ${esc(info.machine || "")} · ${esc(info.user || "")}</p>
    ${sec("overview", "What the app does", `<p>Backup Manager keeps a record of your backup drives: what they are, how healthy they are, what is on them,
      and whether every file has a copy. It only <b>reads</b> drives, except for moving empty folders and video caches to the Trash when you ask; copying, deleting and repairing are up to you.</p>${ul([
      "<b>Drives</b>: hardware of every drive read; label, location, purchase date, notes; format advice; speed; backup role per volume.",
      "<b>Health</b>: a verdict per drive (Healthy / Watch / At risk) and the checks you start: filesystem check, speed test, surface read.",
      "<b>Backups</b>: a primary volume and its copies, compared file by file.",
      "<b>Volume content</b>: scans list every file (inside libraries only the originals); folder browser, search, changes per scan. On a connected drive with empty folders, <b>Clean empty folders…</b> moves them to the Trash; <b>Remove caches…</b> does the same for what Final Cut and iMovie can make again.",
      "<b>Move data between drives</b> (Volume content): tick folders, choose another backup, and see what each drive would have free, its Trash included. Then step by step: FreeFileSync copies, the app checks the new copies, FreeFileSync deletes the old files.",
      "<b>Changed since the scan?</b> When a drive is connected, the app checks if its files changed after the last scan, and says so wherever a scan is used.",
      "<b>Mac folders</b>: folders on a Mac that need backing up, and which of their files have no copy on a drive yet.",
      "<b>Copies</b>: files with one copy, two, or more than two; for more than two, FreeFileSync jobs to delete the extra copies (from a Mac, from a drive outside the backup, or from one of two backups).",
      "<b>Duplicates</b>: files that are more than once on the same physical drive, and the folders holding them; Show in Finder, and one FreeFileSync job to remove them from all the folders you choose.",
      "<b>Super drive</b>: everything together, sorted by type (audio, books, photos, videos…), with the number of copies of each file.",
      "<b>Assistant</b> (⇧⌘A): a column where you ask in your own words. It uses Claude through Claude Code on this Mac, within your claude.ai plan and at no extra cost (not signed in, it stops), or a local model or another service chosen in its Settings. It asks before each change, and can't delete, move or copy files. File and folder names it finds are sent to whoever answers."])}`)}
    ${sec("accounts", "Other accounts on this Mac", `<p>The app in <b>Applications</b> serves every account, and all accounts can use <b>one data folder</b>:
      ${code("/Users/Shared/BackupManagerData")}. What one account does, the other sees (press ⌘R to refresh).</p>${ol([
      `<b>Setting it up, once:</b> in one account, choose <b>Clone from GitHub…</b> and put the folder in ${code("/Users/Shared")}. The app makes it writable for the other accounts.`,
      `<b>In the other accounts:</b> just open the app. At its first launch it uses the shared folder by itself; if it already uses another one, choose <b>Backup Manager → Change Data Folder…</b> and pick ${code("/Users/Shared/BackupManagerData")}.`,
      "If the app says this account cannot write there, open the app once in the account that created the folder.",
      "If macOS blocks the app the first time: <b>System Settings → Privacy & Security → Open Anyway</b>. Full Disk Access is also per account (see below)."])}
      <p><b>Both at the same time?</b> That is safe: the app lets one account write at a time, and the last change to the same detail wins. Avoid starting a check on the same drive from both.</p>
      <p><b>GitHub</b> is only for the backup of the data and for other Macs. Any account can press <b>Sync</b>, for everyone's changes, if it is signed in to GitHub:
      in Terminal, ${code("/opt/homebrew/bin/gh auth login")} (GitHub.com, HTTPS, <b>Yes</b> to “Authenticate Git…”; the repository is private, so the GitHub account needs access to it).
      To see who changed what, set a name: ${code('git config --global user.name "Name"')} and ${code('git config --global user.email "name@example.com"')}.</p>`)}
    ${sec("other-mac", "Installing on another Mac", ol([
      `Open the ${link("https://github.com/andreabarsanti-alt/BackupManager/releases/latest", "latest release")} and download <b>BackupManager.zip</b>; unzip it and move <b>Backup Manager</b> to <b>Applications</b>. Later versions install themselves (Download & Install).`,
      "The app is not signed with an Apple Developer ID: the first time macOS blocks it. Open <b>System Settings → Privacy & Security</b> and click <b>Open Anyway</b>.",
      `Install git (Xcode Command Line Tools): ${code("xcode-select --install")}; then ${code("brew install gh")} and ${code("gh auth login")}.`,
      "Open the app → <b>Clone from GitHub…</b>; then set Full Disk Access as below.",
      "Give each Mac its own name when the app asks (or with <b>Backup Manager → This Mac's Name…</b>). The name is kept on the Mac in <code>/Users/Shared/.machine-name</code>, shared by your apps and accounts, and is never synced.",
      "Mac folders added on another Mac or account appear everywhere after Sync, marked “on another Mac”, and can be scanned only from their own Mac and account.",
      "A new Mac that replaces an old one can take the old Mac's name: the old Mac's folders then count as on the new one (same paths)."]))}
    ${sec("permissions", "Full Disk Access", `<p>Speed tests and surface reads read the whole disk directly. macOS allows that only when the app has
      <b>Full Disk Access</b>: <b>System Settings → Privacy & Security → Full Disk Access</b>, turn on <b>Backup Manager</b>
      (add it with <b>+</b> from Applications), then quit and reopen the app. This is per account, and macOS may forget it after
      installing a new version (the app is not signed with an Apple Developer ID): turn it off and on again.
      The app asks for your admin password for each raw read (through Apple's <span class="mono">authopen</span>); it only reads.</p>`)}
    ${sec("data", "Where is my data?", `<p>Everything the app records is plain text in the <b>data</b> folder of your data folder
      ${code((info.data_folder || "") + "/data")}, a checkout of the ${code(info.branch || "backupmanager")} branch of ${link(repo && repo + "/tree/" + (info.branch || "backupmanager") + "/data", "your private data repository")}.
      The code and releases are in a separate, public repository.</p><table>
      ${[["disks.json", "every drive: hardware, label, purchase date, notes"], ["volumes.json", "every volume and the drive it is on"],
         ["backups.json", "primary and copies of each backup"], ["folders.json", "Mac folders to back up"], ["moves.json, moves/", "moves between drives under way: their files, and what the check read"],
         ["readings/", "one line per Read of each drive: space, health counters, connection"], ["checks/", "filesystem checks, speed tests, surface reads"],
         ["scans/", "one line per content scan"], ["files/", "the file lists: path, size, date of every file (most of the size)"]]
         .map(([f, t]) => `<tr><td class="mono" style="font-size:12px">${f}</td><td>${t}</td></tr>`).join("")}</table>
      ${ul(["Every change is committed by the app, so git history shows what changed and when; <b>Sync</b> pulls and pushes it to GitHub. The app also does it by itself (<b>Backup Manager → Automatic Sync</b>).",
            "Only in your account: the app's choice of data folder (per account) and the resume point of a paused surface read (~/Library/Application Support/BackupManager)."])}`)}
    ${sec("privacy", "Privacy", ul([
      "Your data is synced only to your own data repository on GitHub: keep it <b>private</b>, so that only accounts you allow can see it. The app's code and releases are in a separate <b>public</b> repository, which holds none of your data.",
      "The data contains drive details, file and folder <b>names</b>, sizes and dates, and the paths of Mac folders, never file contents.",
      "Drives are only read. The exceptions are <b>Clean empty folders…</b> and <b>Remove caches…</b> (Volume content), which move those to the drive's Trash after you confirm."]))}
    ${sec("updates", "Updates", ul([
      "At launch the app checks GitHub for a newer release and shows a banner with <b>Download & Install</b>: it replaces the app in Applications (for every account on this Mac) and restarts; or use <b>Help → Check for Updates…</b>. The data repository is a setting: <b>Backup Manager → Data Repository…</b>.",
      "If the banner shows <b>Release page</b> instead, it opens in your browser (no sign-in needed): download the zip, unzip it and replace the app in Applications. After any update, check Full Disk Access again.",
      `New releases are made with ${code("scripts/release.sh <version> \"notes\"")} in the code folder.`]))}
    ${sec("formats", "Drive formats", ul([
      "<b>Hard drives</b> used for backups: <b>Mac OS Extended (Journaled)</b> (HFS+) is simple and fast with many files.",
      "<b>APFS on a hard drive</b> works and is safe, but is slow with many files (scans, Spotlight, Finder), more so when nearly full; the Format column marks it “not optimal”. No need to reformat existing drives.",
      "<b>SSDs</b>: APFS. <b>exFAT</b>: avoid for backups (no journal, easily damaged if unplugged). <b>NTFS</b>: read-only on a Mac.",
      "No format checks file contents for silent damage; that is what <b>checksums</b> (Health) are for."]))}
    ${sec("copies", "How copies are counted", ul([
      "<b>Super drive</b>: a file's copies are the number of different <b>physical drives</b> holding it with the same file name, in a folder with the same name, with the same size and date. Duplicates on the same drive do not count.",
      "<b>The Super drive's structure</b> does not change the copies: they are always counted on the real folders of the drives.",
      "<b>Mac folders</b>: a file is backed up when a drive has it by the same rule; the folder's own name counts as the parent of its top-level files (a folder “Trip” matches PHOTOS/Trip on a drive). The same name, size and date in a folder with another name is shown as <b>in a different folder</b>, not as backed up; a renamed file is never a copy.",
      "<b>Backups</b>: a copy is compared path by path with its primary: identical, missing, different (size or date), moved (same name, size and date elsewhere), only on the copy.",
      "<b>Copies tab</b>: each file counted once. A backup is <b>complete</b> for a file when its primary and copy both hold it. With one, the file's copies on a Mac or on drives outside it can go; with two, you choose the backup to remove it from. Jobs list each file by name (never a whole folder), skip files inside libraries, and send them to the Trash.",
      "<b>Changed since the scan</b>: macOS keeps a log of changes on each drive, also when another Mac makes them. The app reads what came after the scan and looks only at those folders. It says <b>can't tell</b> when the log was reset or no longer goes back to the scan, or the space used differs by more than 1 GB. Changes made by Windows or Linux may be missed; what apps change inside libraries, apart from the originals, is not looked at. Mac folders are not checked. A <b>Read</b> does not count as a scan.",
      "<b>Duplicates tab</b>: only files that are more than once on the same physical drive, by the same rule (name, name of the folder they are in, size, date). Volumes on one drive count together. You choose the folders to remove them from, in as many groups as you want, and one job does them all; it lists only files whose other copy is still on the drive when it is written, and sends them to the Trash. Files inside libraries are never listed.",
      "<b>Empty folders</b> (Volume content): folders with nothing inside but other empty folders and leftover system files (.DS_Store, ._ files, .localized, Thumbs.db, desktop.ini, .picasa.ini). Any other hidden file counts as content. Hidden folders, libraries and packages are left alone. Open a folder to clean only what is inside it.",
      "<b>The Trash looks empty after cleaning?</b> The first time your account uses a drive's Trash, the Finder shows it only after the drive is ejected and connected again. Until then, emptying the Trash frees nothing there.",
      "<b>Video caches</b> (Volume content): the render and analysis files in Final Cut and iMovie libraries. They can go only when the event's originals are there; the others are listed with the reason. <b>Proxies and optimized media are never removed</b>: one can be the only copy left of a video. After a scan of the drive.",
      "<b>Moves</b> (Volume content → Move data between drives): a move takes files from a primary and its copies to another primary and its copies. The draft changes nothing. Old files can be deleted only when every new copy has the same content (SHA-256) and is connected. Files inside libraries stay, and so do files whose place is taken by a different one. A destination is refused only when the files do not fit; files in a Trash count as used space until you empty it.",
      "<b>Mac folders → FreeFileSync</b>: a folder's page writes a job that copies its files with no copy to <span class=\"mono\">/Volumes/NEW DRIVE/&lt;folder&gt;</span>; choose the real drive in FreeFileSync.",
      "<b>FreeFileSync jobs</b> (below a backup's comparison): ready-made jobs to copy missing files, update changed ones, match moved ones, and either copy files only on the copy to the primary or remove them. The app only writes the job; FreeFileSync shows every action and starts when you press Synchronize.",
      "<b>Scans</b>: inside Photos, Aperture, Lightroom, Final Cut and iMovie libraries only the originals are listed, and the rest is counted after the scan is saved, so an incomplete library on a copy is reported (previews, renders and caches the apps make again do not count); hidden files are listed like any other. macOS system files (.DS_Store, ._ files, Spotlight, Trash) and FreeFileSync's own files are only counted."]))}`;
}

load();
