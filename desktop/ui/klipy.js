// Klipy GIFs — the ONE place that decides what counts as a Klipy link and how Klipy's API answers are
// read (docs/KLIPY-GIFS.md; the constants mirror docs/klipy-gifs.json and a test compares them).
//
// A pure classic script, loaded before app.js (like strings.js): no DOM, no network, no storage. It
// defines `window.HavenKlipy`; the node tests run it in a bare vm context. Everything the app does
// with a Klipy URL (render a card, point an <img> at it, send it) goes through here first, because the
// sender controls the text of a message and a recipient's device must never be pointed at a host
// outside the list below.
(function (root) {
  "use strict";

  const HOSTS = ["static.klipy.com", "static1.klipy.com", "static2.klipy.com"];
  const EXTENSIONS = ["gif", "webp"];
  const MAX_URL_LENGTH = 512;
  const DIMENSION_RANGE = [1, 4000];
  const API = {
    host: "api.klipy.com",
    searchPath: "/api/v1/{app_key}/gifs/search",
    trendingPath: "/api/v1/{app_key}/gifs/trending",
    perPage: 24,
    contentFilter: "medium",
    formatFilter: "gif,webp",
  };
  // Klipy's attribution rules: these two are literal (never translated).
  const LITERALS = { searchPlaceholder: "Search KLIPY", poweredBy: "Powered by KLIPY", watermark: "KLIPY" };

  // https only; host exactly one of HOSTS (no userinfo, no port, no wildcard); path chars
  // [A-Za-z0-9/_.-] ending in .gif / .webp; optional #w=<int>&h=<int> fragment and nothing else.
  // ASCII-only by construction (JS \d is ASCII; no `i` or `u` flag), and `$` without `m` matches only
  // the very end of the string, so a trailing newline does not sneak through.
  const LINK_RE = new RegExp(
    "^https://(" + HOSTS.map((h) => h.replace(/\./g, "\\.")).join("|") + ")" +
    "(/[A-Za-z0-9/_.-]+\\.(?:" + EXTENSIONS.join("|") + "))" +
    "(?:#w=([0-9]{1,4})&h=([0-9]{1,4}))?$");

  function dimOk(n) { return Number.isInteger(n) && n >= DIMENSION_RANGE[0] && n <= DIMENSION_RANGE[1]; }

  /** A message / comment / post body that is EXACTLY one valid Klipy link → `{ src, w, h }`
   *  (`src` is the URL without its fragment; `w`/`h` are 0 when the fragment is absent), else null.
   *  Surrounding whitespace is ignored (composers trim); anything else around it is not a card. */
  function parseLink(text) {
    if (typeof text !== "string") return null;
    const s = text.trim();
    if (!s || s.length > MAX_URL_LENGTH) return null;
    const m = LINK_RE.exec(s);
    if (!m) return null;
    if (m[2].indexOf("..") >= 0) return null;                    // no path tricks, ever
    let w = 0, h = 0;
    if (m[3] !== undefined) {
      if (/^0/.test(m[3]) || /^0/.test(m[4])) return null;
      w = Number(m[3]); h = Number(m[4]);
      if (!dimOk(w) || !dimOk(h)) return null;
    }
    return { src: "https://" + m[1] + m[2], w, h };
  }

  /** The URL to hand an <img>: only for a link that passes `parseLink`; otherwise "". */
  function imageSrc(text) { const l = parseLink(text); return l ? l.src : ""; }

  /** The text a picked item is sent as: the URL plus `#w=&h=`; null if it would not be a valid link. */
  function linkText(url, w, h) {
    const wi = Math.round(Number(w)), hi = Math.round(Number(h));
    if (typeof url !== "string" || !dimOk(wi) || !dimOk(hi)) return null;
    const text = url + "#w=" + wi + "&h=" + hi;
    return parseLink(text) ? text : null;
  }

  /** CSS aspect ratio for the placeholder: `w / h` from the fragment, else a neutral 4 / 3. */
  function aspect(link) { return link && link.w && link.h ? link.w + " / " + link.h : "4 / 3"; }

  /** The app key is spliced into a URL path, so it must be a plain token. */
  function keyOk(key) { return typeof key === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(key); }

  function pageParams(page) {
    const p = Number.isInteger(page) && page >= 1 && page <= 1000 ? page : 1;
    return "page=" + p + "&per_page=" + API.perPage + "&content_filter=" + API.contentFilter + "&format_filter=" + API.formatFilter;
  }
  /** Search URL. No customer_id, no locale: only the query, the page and the fixed filters. */
  function searchUrl(key, q, page) {
    if (!keyOk(key)) return "";
    return "https://" + API.host + API.searchPath.replace("{app_key}", key) + "?q=" + encodeURIComponent(String(q == null ? "" : q).trim().slice(0, 200)) + "&" + pageParams(page);
  }
  function trendingUrl(key, page) {
    if (!keyOk(key)) return "";
    return "https://" + API.host + API.trendingPath.replace("{app_key}", key) + "?" + pageParams(page);
  }

  function fileOf(item, size, ext) {
    const f = item && item.file && item.file[size] && item.file[size][ext];
    return f && typeof f === "object" ? f : null;
  }

  /** What to send for one API item: md gif, then md webp, then sm gif, sm webp. Null if none is a
   *  valid link. `preview` is the smallest valid still-animated file, for the results grid. */
  function pickItem(item) {
    let send = null;
    for (const [size, ext] of [["md", "gif"], ["md", "webp"], ["sm", "gif"], ["sm", "webp"]]) {
      const f = fileOf(item, size, ext);
      const text = f ? linkText(f.url, f.width, f.height) : null;
      if (text) { send = { text, w: Math.round(Number(f.width)), h: Math.round(Number(f.height)) }; break; }
    }
    if (!send) return null;
    let preview = parseLink(send.text).src;
    for (const [size, ext] of [["xs", "gif"], ["xs", "webp"], ["sm", "gif"], ["sm", "webp"]]) {
      const f = fileOf(item, size, ext);
      if (f && imageSrc(f.url + "#w=1&h=1")) { preview = imageSrc(f.url + "#w=1&h=1"); break; }
    }
    return { text: send.text, w: send.w, h: send.h, preview };
  }

  /** Parse a search / trending response BODY (text). Never reads `item.id`: it can exceed 2^53 and
   *  JSON.parse would silently round it. Returns `{ items, hasNext, page }`, or null if it is not the
   *  documented shape. */
  function parseResponse(body) {
    let j;
    try { j = typeof body === "string" ? JSON.parse(body) : body; } catch (_) { return null; }
    const d = j && j.result === true && j.data && Array.isArray(j.data.data) ? j.data : null;
    if (!d) return null;
    const items = [];
    for (const it of d.data) { const p = it && typeof it === "object" ? pickItem(it) : null; if (p) items.push(p); }
    return { items, hasNext: d.has_next === true, page: Number.isInteger(d.current_page) ? d.current_page : 1 };
  }

  root.HavenKlipy = Object.freeze({
    HOSTS: Object.freeze(HOSTS.slice()), EXTENSIONS: Object.freeze(EXTENSIONS.slice()), MAX_URL_LENGTH,
    DIMENSION_RANGE: Object.freeze(DIMENSION_RANGE.slice()), API: Object.freeze(Object.assign({}, API)), LITERALS: Object.freeze(Object.assign({}, LITERALS)),
    parseLink, imageSrc, linkText, aspect, keyOk, searchUrl, trendingUrl, parseResponse, pickItem,
  });
})(typeof window !== "undefined" ? window : globalThis);
