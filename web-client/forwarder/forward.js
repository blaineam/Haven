// What the old address of the web client serves instead of the client.
//
// It runs on the OLD origin only. Before anyone is pointed at the new address it erases what the
// client left in this browser here: the push registration and service worker, every Haven
// database, and every Haven key in Web Storage. A linked browser keeps a device key and an
// encrypted copy of the account in that storage; left behind it would sit under whatever page this
// origin serves next.
//
// No query or #fragment is forwarded (the client uses neither, and a hash would write secrets into
// another origin's history), and nothing hops automatically: the person reads the line and clicks.
// The page loads no third-party content.
(function (root) {
  "use strict";

  const HAVEN_DB = /^haven(-session-.*)?$/;
  const HAVEN_KEY = /^haven[-.]/;

  async function unregisterWorkers() {
    const sw = root.navigator && root.navigator.serviceWorker;
    if (!sw || !sw.getRegistrations) return;
    const here = new URL("./", root.location.href);
    for (const reg of await sw.getRegistrations()) {
      // Only a worker registered for this page's own folder (the old client's), never another
      // page's on the same origin.
      if (!reg.scope.startsWith(here.href)) continue;
      try { const sub = await reg.pushManager.getSubscription(); if (sub) await sub.unsubscribe(); } catch (_) { /* none */ }
      await reg.unregister();
    }
  }

  function deleteDatabase(name) {
    return new Promise((resolve) => {
      let blocked = false;
      const req = root.indexedDB.deleteDatabase(name);
      req.onsuccess = () => resolve(!blocked);
      req.onerror = () => resolve(false);
      req.onblocked = () => { blocked = true; };   // another tab holds it open: the delete finishes when it closes
    });
  }

  async function databaseNames() {
    const names = new Set(["haven"]);
    try { for (const n of JSON.parse(root.localStorage.getItem("haven.web.sessions") || "[]")) if (HAVEN_DB.test(n)) names.add(n); } catch (_) { /* none */ }
    try { for (const d of (await root.indexedDB.databases()) || []) if (HAVEN_DB.test(d.name)) names.add(d.name); } catch (_) { /* Firefox before 126 cannot list them */ }
    return [...names];
  }

  function forgetKeys(store) {
    const keys = [];
    for (let i = 0; i < store.length; i++) { const k = store.key(i); if (k && HAVEN_KEY.test(k)) keys.push(k); }
    for (const k of keys) store.removeItem(k);
  }

  /** Erase everything of the old client from this origin. Resolves true when nothing is left. */
  async function erase() {
    let clean = true;
    try { await unregisterWorkers(); } catch (_) { clean = false; }
    try {
      for (const name of await databaseNames()) if (!(await deleteDatabase(name))) clean = false;
    } catch (_) { clean = false; }
    for (const store of [root.localStorage, root.sessionStorage]) { try { forgetKeys(store); } catch (_) { clean = false; } }
    return clean;
  }

  async function run() {
    const note = root.document.getElementById("note");
    const clean = await erase();
    note.textContent = clean
      ? "Done. The old copy is cleared from this address."
      : "Could not clear everything here (is Haven open in another tab?). Close other Haven tabs and reload this page, or clear this site's data in your browser settings.";
  }

  root.__HAVEN_FORWARD__ = { erase };   // for the tests
  if (root.document && root.document.getElementById("note")) run();
})(typeof window !== "undefined" ? window : globalThis);
