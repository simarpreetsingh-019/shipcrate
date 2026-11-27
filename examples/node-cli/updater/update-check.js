// Update notice and `hello-node upgrade` for hello-node (from shipcrate). Node 18+, no dependencies.
//
// Privacy: at most once a day, one anonymous GET of the release manifest (latest.json on GitHub Releases).
// Nothing about the user or machine is sent; no telemetry. Off with HELLO_NODE_NO_UPDATE_CHECK=1; never runs in CI
// or without a terminal.
//
// Require it from where it is (updater/update-check.js) or move it next to your code.
// API: notify(v) · check(v) → release|null · announcement(v) · upgrade(v, rollback) → Promise<string>
// Use:  const update = require("./update-check");
//       await update.notify(version);                        // built-in one-line notice
//       const latest = await update.check(version);          // or feed your own notification system
//       console.log(await update.upgrade(version, rollback));  // `hello-node upgrade [--rollback]`
// Announcements (scripts/announce.sh) print once per message inside notify(); or read them with announcement().
// Beta channel: HELLO_NODE_CHANNEL=beta reads the beta manifest (pre-releases plus every stable release).
// Staged rollouts ("rollout": N), pulled versions ("yanked") and required updates ("min_version") are handled for you.
// A mirror or your own update server: HELLO_NODE_UPDATE_MANIFEST=https://…/latest.json (same format).
"use strict";
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const crypto = require("node:crypto");
const { execFileSync } = require("node:child_process");
const { fileURLToPath } = require("node:url");

const REPO = "you/hello-node";
const PUBLIC_KEY = ""; // shipcrate:public-key  (signed updates: the publisher's Ed25519 key, set by scripts/keygen.sh)
const BINARY = "hello-node";
const OPT_OUT = "HELLO_NODE_NO_UPDATE_CHECK";
const MANIFEST_ENV = "HELLO_NODE_UPDATE_MANIFEST";
const CHANNEL_ENV = "HELLO_NODE_CHANNEL";
const TOKEN = "hello-node";   // User-Agent and cache folder name
let STABLE_MANIFEST = "https://github.com/you/hello-node/releases/latest/download/latest.json";   // the latest stable release (a product's own folder in a monorepo)
let BETA_MANIFEST = "https://github.com/you/hello-node/releases/download/channel/beta.json";   // beta channel (HELLO_NODE_CHANNEL=beta): every release, pre-releases included
let PACKAGE = "hello-node";   // the npm package name (may be scoped: @org/tool), for `npm install -g`
// Your brand on the notice (optional). The template is used for normal updates; security, required and pulled-version
// notices keep fixed wording. Placeholders: {binary} {version} {current} {command} {page}.
let NOTICE_TEMPLATE = "";    // e.g. "✨ {binary} {version} is out (you have {current}) · run {command}"
let NOTICE_COLOR = "";       // "" | red | green | yellow | blue | magenta | cyan (off with NO_COLOR or without a terminal)
const DAY = 86400 * 1000;

function checksAllowed() {
  return !process.env[OPT_OUT] && !process.env.CI && Boolean(process.stderr.isTTY && process.stdout.isTTY);
}

// 1.10.0 > 1.9.3; a leading v is ignored; 1.0.0 > 1.0.0-beta.
function isNewer(a, b) {
  // Semantic-versioning order: 1.10.0 > 1.9.3; 1.0.0 > 1.0.0-rc.1 > 1.0.0-beta.2 > 1.0.0-beta.1; leading v ignored.
  const parse = (s) => {
    const [core, pre = ""] = String(s).trim().replace(/^v/, "").split("+")[0].split(/-(.*)/);
    return [core.split(".").map((p) => parseInt(p, 10) || 0), pre ? pre.split(".") : []];
  };
  const [x, xp] = parse(a), [y, yp] = parse(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const p = x[i] || 0, q = y[i] || 0;
    if (p !== q) return p > q;
  }
  if (!xp.length || !yp.length) return yp.length > 0 && xp.length === 0;
  const num = (s) => /^\d+$/.test(s);
  for (let i = 0; i < Math.min(xp.length, yp.length); i++) {
    const p = xp[i], q = yp[i];
    if (p === q) continue;
    if (num(p) && num(q)) return Number(p) > Number(q);
    if (num(p) !== num(q)) return !num(p);
    return p > q;
  }
  return xp.length > yp.length;
}

function platformKey() {
  const o = { darwin: "macos", win32: "windows", linux: "linux" }[process.platform] || process.platform;
  const a = { arm64: "arm64", x64: "x64" }[process.arch] || process.arch;
  return `${o}-${a}`;
}

// "http://127.0.0.1:8000/" for a loopback http URL (demos, local testing), else null. Never the network.
function loopbackOrigin(url) {
  const m = /^http:\/\/((127\.0\.0\.1|localhost|\[::1\])(:\d+)?)\//.exec(String(url));
  return m ? `http://${m[1]}/` : null;
}

// Where downloads may come from. The default manifest only allows this project's GitHub releases.
function policy(opts = {}) {
  const env = process.env[MANIFEST_ENV] || "";
  const custom = !opts.manifest && env.startsWith("https://");
  const local = !opts.manifest && !custom ? loopbackOrigin(env) : null;
  if (local) return { manifest: env, urlPrefix: local, allowFile: false, local };
  return {
    manifest: opts.manifest || (custom ? env : process.env[CHANNEL_ENV] === "beta"
      ? BETA_MANIFEST
      : STABLE_MANIFEST),
    urlPrefix: opts.urlPrefix || (custom ? "https://" : `https://github.com/${REPO}/releases/download/`),
    allowFile: Boolean(opts.allowFile), // tests only
    // Immutable releases: a release's latest.json may point ("live") to the editable copy on this repo's
    // shipcrate-channel branch. Only that exact place is followed, and only once.
    livePrefix: opts.livePrefix || (opts.urlPrefix || custom ? null : `https://raw.githubusercontent.com/${REPO}/shipcrate-channel/`),
  };
}

async function get(url, p, timeout = 15000) {
  if (url.startsWith("file://") && p.allowFile) return fs.readFileSync(fileURLToPath(url));
  if (!url.startsWith("https://") && !(p.local && url.startsWith(p.local))) throw new Error(`refusing ${url}`);
  const r = await fetch(url, { headers: { "User-Agent": `${TOKEN}-update-check` }, signal: AbortSignal.timeout(timeout) });
  if (!r.ok) throw new Error(`HTTP ${r.status} for ${url}`);
  return Buffer.from(await r.arrayBuffer());
}

// Strip control characters (terminal escape sequences) and cap length: messages come from the network.
const clean = (t, n) => String(t ?? "").replace(/[\n\t]/g, " ").replace(/[\u0000-\u001f\u007f-\u009f]/g, "").slice(0, n);

function parseAnnouncement(a) {
  if (!a || typeof a !== "object") return null;
  const url = String(a.url || "");
  const ann = { id: clean(a.id, 64), level: clean(a.level, 16), message: clean(a.message, 280),
    url: url.startsWith("https://") ? clean(url, 300) : "", below: clean(a.below, 32) };
  return ann.id && ann.message ? ann : null;
}

// Signed updates: Ed25519 (Node's built-in crypto).
function signatureOk(body, sigB64, publicB64) {
  try {
    const raw = Buffer.from(publicB64, "base64");
    if (raw.length !== 32) return false;
    const key = crypto.createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), raw]), format: "der", type: "spki" });
    return crypto.verify(null, Buffer.from(body), key, Buffer.from(String(sigB64).trim(), "base64"));
  } catch { return false; }
}

// Fetch the manifest and, when signed updates are on, its signature; refuse anything unsigned or tampered.
async function signedGet(url, p) {
  const body = await get(url, p);
  if (PUBLIC_KEY && !signatureOk(body, (await get(url + ".sig", p)).toString(), PUBLIC_KEY))
    throw new Error("the release manifest's signature is invalid");
  return body;
}

// The editable manifest a release points to (immutable releases), if it's this repo's channel branch.
function liveUrl(body, p) {
  let live; try { live = JSON.parse(body).live; } catch { return null; }
  return typeof live === "string" && p.livePrefix && live.startsWith(p.livePrefix) && !live.includes("..") ? live : null;
}

async function manifestBody(p) {
  const body = await signedGet(p.manifest, p);
  const live = liveUrl(body, p);
  return live ? signedGet(live, p) : body;   // one hop only
}

function parseManifest(body, key, p) {
  const j = JSON.parse(body);
  let asset = null;
  for (const k of [key, key.split("-")[0], "any"]) {
    const a = (j.assets || {})[k];
    if (!a) continue;
    const sha = String(a.sha256 || "").toLowerCase();
    const okUrl = String(a.url || "").startsWith(p.urlPrefix) || (p.allowFile && String(a.url).startsWith("file://"));
    const okName = a.name && !/[\\/]/.test(a.name) && !a.name.startsWith("..");
    if (okUrl && /^[0-9a-f]{64}$/.test(sha) && okName) asset = { name: a.name, url: a.url, sha256: sha };
    break;
  }
  const notes = j.notes || "";
  return { version: String(j.version).replace(/^v/, ""), page: j.page || `https://github.com/${REPO}/releases`, notes,
    security: j.security === true || notes.toLowerCase().includes("[security]"), asset, announcement: parseAnnouncement(j.announcement),
    min_version: typeof j.min_version === "string" ? clean(j.min_version, 32).replace(/^v/, "") : "",
    yanked: (Array.isArray(j.yanked) ? j.yanked : []).filter((v) => typeof v === "string").map((v) => clean(v, 32).replace(/^v/, "")),
    rollout: typeof j.rollout === "number" ? Math.max(0, Math.min(100, Math.floor(j.rollout))) : (j.rollout_days > 0 ? 0 : 100),
    rollout_days: typeof j.rollout_days === "number" && j.rollout_days > 0 ? Math.min(365, Math.floor(j.rollout_days)) : 0,
    published: Number.isFinite(Date.parse(j.published)) ? Math.floor(Date.parse(j.published) / 1000) : 0 };
}

// The rollout percent right now: fixed, or growing linearly to 100% over rollout_days.
function effectiveRollout(l, at = Date.now() / 1000) {
  const start = l.rollout ?? 100;
  if (!l.rollout_days || !l.published) return start;
  const span = l.rollout_days * 86400, done = Math.min(Math.max(0, at - l.published), span);
  return Math.min(100, Math.floor(start + (100 - start) * done / span));
}

const isYanked = (l, current) => (l.yanked || []).includes(String(current).replace(/^v/, ""));

// Below the publisher's minimum version (scripts/min-version.sh): this copy must update.
const isRequired = (l, current) => Boolean(l.min_version) && isNewer(l.min_version, current) && isNewer(l.version, current);

// Yanked → always (if there's somewhere to go); required or security → always; otherwise by rollout bucket.
function offeredTo(l, current, bucket) {
  if (isYanked(l, current)) return l.version !== String(current).replace(/^v/, "");
  return isNewer(l.version, current) && (l.security || isRequired(l, current) || bucket < effectiveRollout(l));
}

// This copy's bucket, 0-99: random once, kept locally, never sent anywhere.
function rolloutBucket() {
  const f = path.join(path.dirname(cacheFile()), "rollout-bucket");
  try { const b = parseInt(fs.readFileSync(f, "utf8"), 10); if (b >= 0 && b < 100) return b; } catch {}
  const b = crypto.randomInt(100);
  try { fs.mkdirSync(path.dirname(f), { recursive: true }); fs.writeFileSync(f, String(b)); } catch {}
  return b;
}

async function fetchLatest(p = policy()) {
  try { return parseManifest(await manifestBody(p), platformKey(), p); } catch { return null; }
}

const cacheFile = () => path.join(process.env.XDG_CACHE_HOME || process.env.LOCALAPPDATA || path.join(os.homedir(), ".cache"), TOKEN, "update-check.json");
const exePath = () => fs.realpathSync(process.argv[1] || process.execPath);
const isHomebrew = () => /\/Cellar\/|\/homebrew\/|\/linuxbrew\//.test(exePath());
const isNpm = () => /node_modules/.test(exePath());
const how = () => (isHomebrew() ? `brew upgrade ${BINARY}` : isNpm() ? `npm install -g ${PACKAGE || BINARY}@latest` : `${BINARY} upgrade`);

// The manifest, fetched at most once a day. null when checks aren't allowed.
async function latestCached() {
  if (!checksAllowed()) return null;
  let cached = {};
  try { cached = JSON.parse(fs.readFileSync(cacheFile(), "utf8")); } catch {}
  if (Date.now() - (cached.checked || 0) < DAY) return cached.latest || null;
  const latest = await fetchLatest();
  try {
    fs.mkdirSync(path.dirname(cacheFile()), { recursive: true });
    fs.writeFileSync(cacheFile(), JSON.stringify({ checked: Date.now(), latest }));
  } catch {}
  return latest;
}

// Cached daily check for interactive use. Resolves to the newer release, or null.
async function check(current) {
  const l = await latestCached();
  return l && offeredTo(l, current, rolloutBucket()) ? l : null;
}

// The publisher's announcement if it applies to this version and wasn't shown yet; marks it shown.
async function announcement(current) {
  const a = (await latestCached())?.announcement;
  if (!a || (a.below && !isNewer(a.below, current))) return null;
  const seen = path.join(path.dirname(cacheFile()), "announcement-seen");
  try { if (fs.readFileSync(seen, "utf8").trim() === a.id) return null; } catch {}
  try { fs.writeFileSync(seen, a.id); } catch {}
  return a;
}

function announcementLine(a) {
  const tag = { security: "⚠️  SECURITY NOTICE", warning: "⚠️  NOTICE" }[a.level] || "ℹ️ ";
  return `${tag} ${BINARY}: ${a.message}` + (a.url ? ` · ${a.url}` : "");
}

function noticeLine(l, current) {
  if (isYanked(l, current)) return `⚠️  ${BINARY} ${current} was pulled by its publisher. Run \`${how()}\` to move to ${l.version} · ${l.page}`;
  if (isRequired(l, current)) return `⚠️  UPDATE REQUIRED: ${BINARY} ${current} is no longer supported (minimum ${l.min_version}). Run \`${how()}\` to get ${l.version} · ${l.page}`;
  return l.security
    ? `⚠️  SECURITY UPDATE: ${BINARY} ${l.version} fixes a security issue (you have ${current}). Run \`${how()}\` · ${l.page}`
    : NOTICE_TEMPLATE ? fillTemplate(NOTICE_TEMPLATE, l, current)
    : `${BINARY} ${l.version} is available (you have ${current}) · \`${how()}\` · what's new: ${l.page}`;
}

function fillTemplate(t, l, current) {
  const v = { binary: BINARY, version: l.version, current: String(current), command: `\`${how()}\``, page: l.page };
  return clean(String(t).replace(/\{(binary|version|current|command|page)\}/g, (_, k) => v[k]), 400);
}

const COLORS = { red: 31, green: 32, yellow: 33, blue: 34, magenta: 35, cyan: 36 };
function paint(text, urgent = false) {
  const c = urgent ? COLORS.red : COLORS[NOTICE_COLOR];
  if (!c || process.env.NO_COLOR || !process.stderr.isTTY) return text;
  return `\u001b[${c}m${text}\u001b[0m`;
}
function theme({ template, color } = {}) {   // or edit the two constants above
  if (template !== undefined) NOTICE_TEMPLATE = String(template);
  if (color !== undefined) { if (color && !COLORS[color]) throw new Error(`theme: color must be one of ${Object.keys(COLORS).join(", ")}`); NOTICE_COLOR = color; }
}

async function notify(current) {
  const l = await check(current);
  if (l) process.stderr.write(`\n${paint(noticeLine(l, current), l.security || isRequired(l, current) || isYanked(l, current))}\n`);
  const a = await announcement(current);
  if (a) process.stderr.write(`${announcementLine(a)}\n`);
}

// For single-file installs (install.sh / release archive). npm and Homebrew installs are told what to run.
async function upgrade(current, rollback = false) {
  if (isHomebrew() || isNpm()) return `Installed with a package manager: run \`${how()}\`.`;
  return upgradeAt(exePath(), current, rollback, policy());
}

// The program at the top of the unpacked archive, or one folder down (dist and others pack NAME-TARGET/NAME).
// Exactly one regular file (never a link), or null.
function unpackedBinary(dir, file) {
  const regular = (p) => { try { return fs.lstatSync(p).isFile(); } catch { return false; } };
  if (regular(path.join(dir, file))) return path.join(dir, file);
  const found = fs.readdirSync(dir, { withFileTypes: true }).filter((e) => e.isDirectory())
    .map((e) => path.join(dir, e.name, file)).filter(regular);
  if (found.length === 1) return found[0];
  // in a bin/ folder (GoReleaser's cli/cli: gh_2.6.0_macOS_arm64/bin/gh)
  // (or usr/bin: fastfetch-macos-universal/usr/bin/fastfetch)
  const subs = fs.readdirSync(dir, { withFileTypes: true }).filter((e) => e.isDirectory()).map((e) => path.join(dir, e.name));
  const inBin = [path.join(dir, "bin", file), path.join(dir, "usr", "bin", file), ...subs.map((d) => path.join(d, "bin", file)),
    ...subs.map((d) => path.join(d, "usr", "bin", file))].filter(regular);
  if (inBin.length === 1) return inBin[0];
  // exactly one file in the archive (named by version or commit): that's the program
  const all = [];
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isFile() && !/\.(zip|gz|xz|tgz)$/.test(e.name)) all.push(p);
    else if (e.isDirectory()) for (const f of fs.readdirSync(p, { withFileTypes: true })) if (f.isFile()) all.push(path.join(p, f.name));
  }
  return all.length === 1 ? all[0] : null;
}

async function upgradeAt(exe, current, rollback, p) {
  const dir = path.dirname(exe), file = path.basename(exe);
  const old = path.join(dir, `.${file}.old`);
  if (rollback) {
    if (!fs.existsSync(old)) return "No previous version kept.";
    fs.renameSync(old, exe);
    return "Rolled back to the previous version.";
  }
  let latest;
  try { latest = parseManifest(await manifestBody(p), platformKey(), p); }
  catch (e) { return /signature/.test(e.message) ? `Refused: ${e.message}.` : "Couldn't read the release manifest."; }
  // An explicit upgrade ignores staged rollout; a pulled (yanked) version may move back to an older good one.
  if (!isNewer(latest.version, current) && !(isYanked(latest, current) && latest.version !== String(current).replace(/^v/, "")))
    return `${BINARY} ${current} is the latest version.`;
  if (!latest.asset) return `Release ${latest.version} has no build for ${platformKey()}.`;
  const tmp = fs.mkdtempSync(path.join(dir, `.${BINARY}-upgrade-`));
  try {
    const data = await get(latest.asset.url, p, 120000);
    if (crypto.createHash("sha256").update(data).digest("hex") !== latest.asset.sha256)
      return "Checksum mismatch: download rejected, nothing changed.";
    const archive = path.join(tmp, latest.asset.name);
    let root = tmp;
    if (latest.asset.name.endsWith(".pkg")) { // a Mac package (hugo): opened with pkgutil, no admin rights, nothing run
      fs.writeFileSync(archive, data);
      root = path.join(tmp, "pkg");
      execFileSync("pkgutil", ["--expand-full", archive, root], { stdio: "ignore" });
    } else if (/\.(tar\.gz|tgz|tar\.xz|zip)$/.test(latest.asset.name)) {
      fs.writeFileSync(archive, data);
      // GNU tar (Linux) can't read .zip: unzip first when it's there; bsdtar on macOS/Windows reads it too
      let done = false;
      if (archive.endsWith(".zip")) try { execFileSync("unzip", ["-qo", archive, "-d", tmp], { stdio: "ignore" }); done = true; } catch {}
      if (!done) execFileSync("tar", ["-xf", archive, "-C", tmp]);
    } else if (latest.asset.name.endsWith(".gz")) { // one compressed program (tree-sitter-macos-arm64.gz)
      fs.writeFileSync(path.join(tmp, file), require("node:zlib").gunzipSync(data));
    } else if (latest.asset.name.endsWith(".bz2")) { // (restic_0.20.0_darwin_arm64.bz2): no bzip2 in Node itself
      fs.writeFileSync(path.join(tmp, file), execFileSync("bzip2", ["-dc"], { input: data, maxBuffer: 1 << 30 }));
    } else fs.writeFileSync(path.join(tmp, file), data); // the release file is the program itself
    const src = unpackedBinary(root, file);
    if (!src) return "Couldn't unpack the release.";
    const staged = path.join(dir, `.${file}.new`);
    fs.copyFileSync(src, staged);
    fs.chmodSync(staged, 0o755);
    fs.rmSync(old, { force: true });
    fs.renameSync(exe, old);   // keep the previous version for --rollback
    try { fs.renameSync(staged, exe); } catch { fs.renameSync(old, exe); return "Swap failed; nothing changed."; }
    return `Upgraded ${BINARY} ${current} → ${latest.version}. Undo with \`${BINARY} upgrade --rollback\`.`;
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

module.exports = { theme, fillTemplate, paint, liveUrl, manifestBody, isRequired, signatureOk, effectiveRollout, loopbackOrigin, isYanked, offeredTo, rolloutBucket, clean, announcement, announcementLine, checksAllowed, isNewer, platformKey, policy, parseManifest, fetchLatest, check, noticeLine, notify, upgrade, upgradeAt };
