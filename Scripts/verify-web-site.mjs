#!/usr/bin/env node
// Is a web site serving exactly the web client a Release published?
//
//   tar -xzf haven-web-site.tar.gz -C site/        # the asset of the Release you trust
//   node Scripts/verify-web-site.mjs site/ [https://haven.wemiller.com/]
//
// Checks, against what the host answers to THIS request:
//   1. every file of the unpacked archive is served and byte-identical (SHA-256);
//   2. the page the host serves names no file the archive does not contain (an extra script or a
//      second page would have to be named somewhere to run; a host cannot add one silently);
//   3. every response header the archive's `_headers` promises is present with exactly that value,
//      and every header it detaches (`! Name`) is absent;
//   4. every redirect the archive's `_redirects` promises is answered with that status and target;
//   5. paths the archive does not contain answer 404, not content (a host-added page or file).
// Exit 0 only if all hold; each difference is listed. Anyone can run it, from anywhere.
//
// What it does and does not show: it shows what the site serves to THIS request. A site that
// wanted to could serve something else to one chosen visitor; nothing run from outside can rule
// that out. It is a check on honest drift and on wholesale replacement, not a proof. The deploy
// workflow runs it after every deploy, and weekly (web-verify.yml).
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, statSync, existsSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { pathToFileURL } from "node:url";

export const OFFICIAL = "https://haven.wemiller.com/";
const NOT_SERVED = new Set(["_headers", "_redirects"]);   // host configuration, not content
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

function* walk(d) {
  for (const name of readdirSync(d)) {
    const full = join(d, name);
    if (statSync(full).isDirectory()) yield* walk(full);
    else yield full;
  }
}

/** `_headers`: [{ pattern, set: Map(lower-name → value), detach: Set(lower-name) }] in file order. */
export function parseHeaders(text) {
  const blocks = [];
  for (const raw of text.split(/\r?\n/)) {
    if (!raw.trim() || raw.trim().startsWith("#")) continue;
    if (!/^\s/.test(raw)) { blocks.push({ pattern: raw.trim(), set: new Map(), detach: new Set() }); continue; }
    const line = raw.trim();
    const block = blocks[blocks.length - 1];
    if (!block) continue;
    if (line.startsWith("!")) { block.detach.add(line.slice(1).trim().toLowerCase()); continue; }
    const i = line.indexOf(":");
    block.set.set(line.slice(0, i).trim().toLowerCase(), line.slice(i + 1).trim());
  }
  return blocks;
}

const globToRegExp = (pattern) => new RegExp("^" + pattern.split("*").map((s) => s.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$");

/** The headers the host promises for `path`: matching blocks applied in file order. */
export function expectedHeaders(blocks, path) {
  const want = new Map(), absent = new Set();
  for (const b of blocks) {
    if (!globToRegExp(b.pattern).test(path)) continue;
    for (const [k, v] of b.set) { want.set(k, v); absent.delete(k); }
    for (const k of b.detach) { want.delete(k); absent.add(k); }
  }
  return { want, absent };
}

export function parseRedirects(text) {
  return text.split(/\r?\n/).map((l) => l.trim()).filter((l) => l && !l.startsWith("#")).map((l) => {
    const [from, to, status] = l.split(/\s+/);
    return { from, to, status: Number(status || 301) };
  });
}

export async function verify(dir, base, { log = console.log } = {}) {
  const root = base.endsWith("/") ? base : `${base}/`;
  const problems = [];
  const files = new Map();
  for (const file of walk(dir)) files.set(relative(dir, file).split(sep).join("/"), file);
  const fetchNoRedirect = (path, init = {}) => fetch(new URL(path, root), { cache: "no-store", redirect: "manual", ...init });

  // 1. content
  let n = 0;
  for (const [rel, file] of files) {
    if (NOT_SERVED.has(rel)) continue;
    n++;
    try {
      const res = await fetch(new URL(rel, root), { cache: "no-store" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      if (sha(Buffer.from(await res.arrayBuffer())) !== sha(readFileSync(file))) problems.push(`DIFFERS  ${rel}`);
    } catch (e) {
      problems.push(`MISSING  ${rel}  (${e.message})`);
    }
  }

  // 2. nothing the served page names is outside the archive
  try {
    const res = await fetch(new URL("index.html", root), { cache: "no-store" });
    const html = await res.text();
    for (const m of html.matchAll(/\b(?:src|href)="([^"#]+)"/g)) {
      const ref = m[1];
      if (/^(https?:)?\/\//.test(ref) && !ref.startsWith(root)) { problems.push(`EXTERNAL ${ref}  (the page names a file on another host)`); continue; }
      const path = new URL(ref, root).pathname.replace(new URL(root).pathname, "");
      if (path && !files.has(path)) problems.push(`EXTRA    ${ref}  (named by the served page, not in the archive)`);
    }
    if (/<script(?![^>]*\bsrc=)[^>]*>/i.test(html)) problems.push("INLINE   the served page carries an inline script");
  } catch (e) { problems.push(`PAGE     cannot read index.html (${e.message})`); }

  // 3. headers
  if (existsSync(join(dir, "_headers"))) {
    const blocks = parseHeaders(readFileSync(join(dir, "_headers"), "utf8"));
    const sampleUnder = (prefix) => [...files.keys()].find((f) => f.startsWith(prefix.replace(/^\//, "").replace(/\*$/, ""))) || "";
    // (/index.html is not requested: hosts answer it with a redirect to "/", which is checked.)
    const paths = new Set(["/", "/sw.js"]);
    for (const b of blocks) if (b.pattern !== "/*" && b.pattern !== "/index.html") paths.add(b.pattern.includes("*") ? "/" + sampleUnder(b.pattern) : b.pattern);
    const rUnder = sampleUnder("/r/*"); if (rUnder) paths.add("/" + rUnder);
    for (const path of paths) {
      const res = await fetchNoRedirect(path.replace(/^\//, ""));
      const { want, absent } = expectedHeaders(blocks, path);
      for (const [k, v] of want) if (res.headers.get(k) !== v) problems.push(`HEADER   ${path}  ${k}: got ${JSON.stringify(res.headers.get(k))}, want ${JSON.stringify(v)}`);
      for (const k of absent) if (res.headers.get(k) !== null) problems.push(`HEADER   ${path}  ${k} must be absent, got ${JSON.stringify(res.headers.get(k))}`);
    }
  } else problems.push("HEADERS  the archive has no _headers file to check against");

  // 4. redirects
  if (existsSync(join(dir, "_redirects"))) {
    for (const r of parseRedirects(readFileSync(join(dir, "_redirects"), "utf8"))) {
      const probe = r.from.replace(/\*/g, "verify-probe");
      const res = await fetchNoRedirect(probe.replace(/^\//, ""));
      const target = new URL(r.to.replace(":splat", "verify-probe"), root).href;
      const got = res.headers.get("location") ? new URL(res.headers.get("location"), root).href : null;
      if (res.status !== r.status || got !== target) problems.push(`REDIRECT ${probe}: got ${res.status} ${got}, want ${r.status} ${target}`);
    }
  }

  // 5. things that must not exist
  for (const path of ["verify-probe-missing.html", "r/verify-probe-missing/app.js", "_headers", "_redirects"]) {
    if (files.has(path) && !NOT_SERVED.has(path)) continue;
    const res = await fetchNoRedirect(path);
    if (res.status !== 404) problems.push(`UNLISTED ${path} answers ${res.status}, want 404`);
  }

  for (const p of problems) log(p);
  log(problems.length ? `${problems.length} problem(s) in ${n} files checked against the release` : `all ${n} files, the headers and the redirects match the release`);
  return problems;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [dir, base = OFFICIAL] = process.argv.slice(2);
  if (!dir || !/^https?:\/\//.test(base)) {
    console.error("usage: verify-web-site.mjs <unpacked haven-web-site dir> [https://site/path/]   (default " + OFFICIAL + ")");
    process.exit(2);
  }
  process.exit((await verify(dir, base)).length ? 1 : 0);
}
