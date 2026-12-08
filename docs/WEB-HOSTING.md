# Hosting the web client on its own origin

The project's browser client is moving from a path on the shared site (`wemiller.com/apps/haven/app/`)
to an origin of its own, **`https://haven.wemiller.com`**, on Cloudflare Pages. A browser keeps a
site's storage per origin; on an origin that serves nothing else, no other page or script can reach
what a linked browser stores, and the host can send the headers a page cannot (`frame-ancestors`,
COOP, a policy that applies to workers). Everything below is prepared in the repository; the steps
that need the Cloudflare account are listed under "Manual steps".

## What is served, and what is not

Exactly the contents of `haven-web-site.tar.gz` from a `web-v*` Release: one page (`index.html`), the
content-addressed code under `r/<id>/`, the notification worker `sw.js` with its icon, and the two
host files `_headers` and `_redirects`. Nothing else may ever be served from this origin: no
marketing page, no `open/` page, no Pages Functions (their responses ignore `_headers`), no
analytics. The deploy job refuses an archive with a second HTML page, and `Scripts/verify-web-site.mjs`
fails when the host serves anything the archive does not contain.

- `_headers` (written by `web-client/build.sh`, one policy string in `web-client/csp.txt`): the
  content policy as a header plus `frame-ancestors 'none'`, COOP/CORP, `nosniff`, `X-Frame-Options`,
  no referrer, a narrow `Permissions-Policy`, HSTS (one year, **no** `includeSubDomains`/`preload`),
  cache rules (`index.html`, `sw.js` always revalidated; `r/*` immutable), and `! Access-Control-Allow-Origin`
  to detach the wildcard CORS header Pages adds to static assets.
- `_redirects`: `/open/*` goes to `https://wemiller.com/apps/haven/open/…` and `/app/*` to `/`, as HTTP
  redirects (they keep the `#fragment`, so an invite link keeps working; nothing needs a script).
- No `Cross-Origin-Embedder-Policy` (it would block Apple's artwork and previews), no `report-uri`
  (reporting would send page addresses somewhere).

## Manual steps (need the Cloudflare account and repository settings)

Do them in this order. Step 4 before step 5 is not optional.

1. **Create the Pages project** (Workers & Pages, Create, Pages, *Direct Upload*, no Git
   integration). Name it as you like; the name goes into the `PAGES_PROJECT` variable below. Production
   branch: `main`.
2. **Project settings.** Turn off: Web Analytics, Rocket Loader, Auto Minify, Email Address
   Obfuscation, Always Online (anything that rewrites files breaks the page's integrity attributes, or
   injects script the policy would block). Do not add Functions. Preview deployments (`*.pages.dev`)
   are not official origins; do not list them anywhere.
3. **Create an API token** (My Profile, API Tokens, Custom): permission **Account, Cloudflare Pages,
   Edit**, scoped to this one account, nothing else, with an expiry you will remember. This is the
   only credential the deploy holds.
4. **Remove the GitHub Pages custom domain first.** In the repository's Settings, Pages, clear the
   custom domain `haven.wemiller.com` (and retire the `static.yml` deploy for that host: see "Retiring the
   legacy site"). A DNS record still pointing at GitHub Pages after the domain is released can be
   claimed by any GitHub account. Only then change DNS.
5. **Point the host at Pages.** In the Pages project, Custom domains, add `haven.wemiller.com`;
   Cloudflare creates the DNS record when the zone is on Cloudflare. If the zone is elsewhere, replace
   the existing CNAME with the one Pages names. Wait for the certificate to be active.
6. **Repository settings** (Settings, Environments): create `web-production` with the owner as
   required reviewer and deployment branches/tags limited to `web-v*`. Add to it:
   - secret **`CLOUDFLARE_API_TOKEN`**: the token from step 3;
   - variable **`CLOUDFLARE_ACCOUNT_ID`**: the account id (not secret);
   - variable **`PAGES_PROJECT`**: the project name from step 1.
   Also add a tag ruleset for `web-v*` (only maintainers may create or move them).
   Until `CLOUDFLARE_API_TOKEN` and `PAGES_PROJECT` exist the `deploy` job is skipped, green, with a notice.
7. **First deploy.** Tag a web release (`web-vX.Y.Z-N`, see `web-release.yml`). The `deploy` job waits for
   your approval, verifies the archive's build-provenance attestation, unpacks it, runs
   `wrangler pages deploy`, then `Scripts/verify-web-site.mjs` against `https://haven.wemiller.com/`
   (content, headers, redirects, no extra files). Run the same check by hand any time:
   `gh release download web-vX.Y.Z-N -p haven-web-site.tar.gz && mkdir s && tar -C s -xzf haven-web-site.tar.gz && node Scripts/verify-web-site.mjs s`.
   The weekly `web-verify` workflow repeats it.
8. **Cut over the old address** (after step 7 is green): copy `web-client/forwarder/{index.html,forward.js,forward.css}`
   to `web/app/` so the portfolio mirror serves them at `wemiller.com/apps/haven/app/` in place of the
   client (and stop the portfolio's step that unpacks the newest web release there, and its use of
   `PORTFOLIO_DISPATCH_TOKEN` for `haven-web-client`). The forwarder erases the old copy's data
   (push, worker, databases, keys) and then links to the new address; it forwards no query or
   fragment and never redirects by itself. Point the marketing links ("Open in your browser", "Web app")
   in `web/index.html` and `web/features/index.html` at `https://haven.wemiller.com/`. Keep the
   forwarder for at least two releases; afterwards a plain page that still carries the erase script.
9. **Relays.** The relay answers cross-origin requests only for the official web origins
   (a compiled-in list that includes `https://haven.wemiller.com`, plus `HAVEN_WEB_ORIGINS` /
   `--web-origin` for a self-hosted client site); `https://wemiller.com` stays on the list for one
   release cycle so the old page keeps working while people move. Ship that relay release before
   step 7, or the new page cannot reach public relays from the browser.

## Retiring the legacy site

`static.yml` builds the GitHub Pages site for `haven.wemiller.com` (a redirecting copy of `web/`,
plus `.github/web-app-moved.html` at `/app/`). Once the host is on Cloudflare Pages, delete that
workflow, `.github/legacy-site.mjs` and `.github/web-app-moved.html`, and the `github-pages`
environment. `web/.well-known/*` for this host is not needed: the apps claim
`wemiller.com/apps/haven/open`; confirm that before removing it.

## Rules that keep the origin clean

- **No child hostnames** under `haven.wemiller.com`. A child host can set a `Domain=haven.wemiller.com`
  cookie and is a takeover surface. `docs/CLOUDFLARE-TUNNEL.md` Path C (`*.net.haven.wemiller.com`)
  must use a different registrable domain if it is ever built. Do not add `includeSubDomains` to
  HSTS until that is decided.
- The apex `wemiller.com` must never set cookies with `Domain=wemiller.com` that carry a session.
- This host hosted an earlier client. A browser that used it still holds that client's storage; the
  new client erases an unmarked stored link once (`web-client/storage.js`, `STORAGE_GENERATION`).
- The deploy is the only writer: no dashboard uploads, no Functions, no second project on the domain.

## What the client does on its own (all hosts)

A strict content policy in the page itself (`web-client/csp.txt`: no inline or eval script, no frames,
Trusted Types required with one default policy, `connect-src` limited to this origin and https/wss);
integrity attributes on the scripts and styles the page loads by tag; a service worker registered at the
page's own scope in "my computer" mode and removed on unlinking; refusal to run inside a frame;
`window.opener` cleared; no listener for window messages; relay connections refused when they carry
credentials or are plain http to anywhere but this machine. These are guards against injection and
mistakes, **not** a boundary against script that already runs in the page: `connect-src` has to allow
any https relay because a circle's relays are not known when the page is built.
