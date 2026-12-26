# Klipy GIFs (opt-in)

Decided by the owner 2026-12-11; loading by itself, no mark on GIFs, and a pick attached as the GIF itself, 2026-12-25. Machine-readable contract: `docs/klipy-gifs.json` (hosts, API shape, the nine-locale strings).
Every platform has a test that compares its constants to that file.

## What it is
A GIF search backed by Klipy, straight from the device to Klipy. A picked GIF is sent as **the GIF itself**: the sender's device loads it once
from the address the search returned and attaches it to the post, reply or message like a pasted GIF or one from My GIFs, end-to-end encrypted.
The recipient's device never contacts Klipy for it, and needs no consent, key or setting. No request goes through a server of ours, and apart from
the attachment Haven keeps nothing from Klipy: no library, no cache, no history.

Versions before this one sent a plain Klipy **link** in the text instead. Those links, old ones and ones from a friend who has not updated, are still
shown as cards by the rules under "The link" below. Haven no longer sends them.

## Why it is mutual opt-in
Loading or searching contacts Klipy, which sees the device's IP address and what it searched for or viewed (Klipy's privacy
policy also lists ad identifiers). So:
1. A device-local switch **Klipy GIFs** (Settings) is **off until the person accepts a one-time consent** ("Load GIFs from Klipy?").
   The consent appears the first time they open the GIF search or tap a Klipy card. Declining leaves cards unloaded and the search closed.
   The setting is stored on this device only (never synced, never in a backup, never sent to a relay).
2. Once accepted, a card for a link follows **Settings > Motion > Play GIFs**: on Automatically (the default) it loads as it comes on screen,
   the ones already in a conversation too; on Tap to play or Never, and whenever Reduce Motion, a battery saver or a data saver
   quiets animation, it loads when it is tapped. Nothing loads off screen, on receipt, or in a notification. The consequence, which
   the consent text says: with it on Automatically, Klipy sees which GIFs scroll by, not only the tapped ones.
3. Turning the setting off puts every card back to its placeholder and hides the search.

## The link (received only)
The message text is exactly one URL, no other text: `https://<host>/<path>.<ext>#w=<width>&h=<height>`.
- `host` is exactly one of `static.klipy.com`, `static1.klipy.com`, `static2.klipy.com` (exact match; no wildcard, no userinfo, no port).
- `ext` is `gif` or `webp`; path characters are `[A-Za-z0-9/_.-]`; whole URL ≤ 512 characters; `https` only.
- The fragment is optional and carries the size for the placeholder's aspect ratio (`w`,`h` integers 1…4000). The fragment is never sent to Klipy.
Anything else (other host, other scheme, extra text, bad characters) is **not** a Klipy card; it renders as ordinary text exactly as before.
This matters for safety: the sender controls the URL, so a recipient's device is never pointed at a host outside that list.
Versions from before the cards show the URL as text. Receiving never needs the app key and is never paywalled.

## Search (needs the app key)
`GET https://api.klipy.com/api/v1/{app_key}/gifs/search?q=&page=&per_page=24&content_filter=medium&format_filter=gif,webp`
and `/gifs/trending` with the same paging. Response `{"result":true,"data":{"data":[ITEM],"current_page":1,"per_page":24,"has_next":true}}`;
`ITEM.file` is `{hd|md|sm|xs: {gif|webp|jpg|mp4|webm: {url,width,height,size}}}`; `ITEM.id` can exceed 2^53 (read it as a string or int64, or ignore it).
Not sent, by design: `customer_id`, `locale`, the share-trigger call. Apart from the attachment, no response or media is written to disk (ephemeral session, no URL cache).
The search field's placeholder is the literal "Search KLIPY" (Klipy's one required attribution); "Powered by KLIPY" sits under the results
(optional). Klipy's optional mark on a loaded GIF is not drawn.
Results show in the order and set Klipy returned, in a grid of their own, never mixed with My GIFs. Previews move for a moment as they
come on screen (Settings > Motion applies). A pick waits above the text as a removable attachment, and
anything half-typed stays where it was (a desktop message sends it at once with what was typed, as My GIFs does there).
The app key is **not committed**: it comes from the build environment (`KLIPY_APP_KEY`; Android `local.properties`/env; desktop `HAVEN_KLIPY_APP_KEY`)
and, when empty, the search is hidden while received cards still work. Testing keys are limited to 100 requests an hour (debounce typing ~400 ms).

## Attaching a pick
The files tried, in order, are `md` `gif`, `md` `webp`, `sm` `gif`, `sm` `webp`; each address must pass the host, extension and path rules above, redirects are
refused, and at most 16 MB (the attachment limit) is read. The first that loads and that the ordinary GIF attachment path accepts is used, and none is asked
for twice. While that runs the picked result shows progress; closing the search cancels it. If no file works the search stays open and says so. A link is
never sent instead. From there it is an ordinary attached GIF (`docs/GIFS-AND-CUSTOM-EMOJI.md`), animated by Settings > Motion for whoever gets it.
A version from before animated attachments shows its first frame, as it does for any GIF.

## Open items for the owner
- Klipy Partner Panel: request production access for the existing key (three-dot menu on the key, "Request Production": app category, estimated monthly users, and a screen recording of the search in Haven, 25 MB at most). The same key then loses its 100-an-hour limit; until then a build with the key shares that limit across everyone.
- Haven's privacy claims and `docs/GIFS-AND-CUSTOM-EMOJI.md` ("No GIF vendor in the path") are updated: Klipy is now an optional vendor.

## Desktop and browser client notes
- One implementation serves both (`desktop/ui`; the browser build copies it). Link rules and response parsing: `desktop/ui/klipy.js`; tests: `desktop/ui-test/klipy.test.mjs`.
- Desktop CSP (`desktop/src-tauri/tauri.conf.json`): `img-src` adds exactly `https://static.klipy.com https://static1.klipy.com https://static2.klipy.com`, `connect-src` adds exactly `https://api.klipy.com`; the browser client's `web-client/csp.txt` adds the same three image hosts (its `connect-src` already allows `https:`). `app.security.test.mjs` pins both.
- The key is baked in with `option_env!("HAVEN_KLIPY_APP_KEY")` (command `klipy_app_key`); never committed. A pick is loaded by the command `klipy_gif` (a page may show Klipy's images but not read their bytes) and stored by `stage_gif`. The browser client has no key yet, so it shows cards but hides the search.
- Finite play: a loaded GIF moves for a few seconds (Settings > Motion rules), then rests on the frame it reached (drawn to a canvas, which can be shown but not read); tap to replay. "Never" shows one still.
