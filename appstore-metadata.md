# Haven — App Store metadata

<!-- Edit, then sync: rocket meta Haven   (preview first: rocket meta Haven --dry-run) -->

## name
Haven Private Circles

## subtitle
Private, encrypted circles

## description
Haven is a private social network for the people who actually matter. No ads. No tracking. No algorithm deciding what you see. No company server holding your memories.

Everything you share is end-to-end encrypted with hybrid post-quantum cryptography and travels between your devices over the internet — directly, or through a relay that can't read it — or over Bluetooth and Wi‑Fi when you're together offline. Even we can't read it.

• Private circles — share with family and close friends in separate, invite‑only circles, and always see exactly who a post will reach
• Posts, photos, videos & stories — with a modern camera, easy captions, and a song
• Direct & group messages — with sender names, timestamps, and delivery checks, plus scheduled and screenshot‑protected secret messages
• Group voice & video calls — 1:1 and group, with screen sharing, peer‑to‑peer, no call server in the middle
• All your devices in sync — start on iPhone, pick up on iPad or Mac; your posts and messages follow you
• Disappearing posts — you decide how long things stick around
• Nearby sharing — works with no internet at all, phone to phone
• Your relay does the heavy lifting — photos and videos go up once to a relay you run and friends fetch them from there, so your phone stays cool; or keep memories on your own S3 bucket
• Stays out of your way — big transfers wait while you're on a call, or when your device is hot or in Low Power Mode
• No account, no phone number, no email — your identity lives only on your device

Haven is a stronghold for the people you love. It's built so that no one — not advertisers, not data brokers, not even the people who made it — can get between you and your circle.

## keywords
private,encrypted,family,friends,circle,secure,messaging,offline,stories,calls,no ads,quantum

## promotional_text
New in 2.0: your relay does the heavy lifting for photos and videos, so your phone stays cool — and you always see exactly who a post reaches. Still free.

## whats_new
2.2.5 — Linked browsers work much better, and relays keep videos whole.
• Friends see a video post once they can play it, and you see how far preparing and uploading it have come.
• A friend nearby with Haven open can get the video straight from your device while it uploads.
• Fixed: Haven could crash, or stall for good, while sending a linked browser its access.
• A linked browser or device now receives your friends’ side of your conversations, and your saved stories open there.
• Haven in a browser is now at wemiller.com/apps/haven/app (link your browser again). It loads what you are looking at first, keeps your place in the feed, shows whether media is still loading or failed, and plays videos, voice notes and songs.
• Re-optimize now includes your saved stories, and one tap works through everything.
• Your contacts now sync reliably between all your own devices, so friends keep their names and pictures.
• A relay’s storage limits no longer delete part of a video, and opening a photo or video keeps it from expiring. Update the device that hosts your relay. Parts already deleted are not restored.
• Fixed: an offline relay could make Haven give up on some older photos and videos for good, or keep the iPhone screen on while it waited.

## whats_new_macos
2.2.5 — Linked browsers work much better, and relays keep videos whole.
• Friends see a video post once they can play it, and you see how far preparing and uploading it have come.
• A friend nearby with Haven open can get the video straight from your device while it uploads.
• Fixed: Haven could crash, or stall for good, while sending a linked browser its access.
• A linked browser or device now receives your friends’ side of your conversations, and your saved stories open there.
• Haven in a browser is now at wemiller.com/apps/haven/app (link your browser again). It loads what you are looking at first, keeps your place in the feed, shows whether media is still loading or failed, and plays videos, voice notes and songs.
• Re-optimize now includes your saved stories, and one tap works through everything.
• Your contacts now sync reliably between all your own devices, so friends keep their names and pictures.
• A relay’s storage limits no longer delete part of a video, and opening a photo or video keeps it from expiring. Update the device that hosts your relay. Parts already deleted are not restored.
• Fixed: an offline relay could make Haven give up on some older photos and videos for good, or keep the iPhone screen on while it waited.
• After updating, open Haven on your iPhone or Mac and keep it open while it sends a linked browser access to your older photos and videos.

## whats_new_windows
2.2.5 — Linked browsers work much better, and relays keep videos whole.
• Friends see a video post once they can play it, and you see how far preparing and uploading it have come.
• A linked browser or device now receives your friends’ side of your conversations, and your saved stories open there.
• Haven in a browser is now at wemiller.com/apps/haven/app (link your browser again). It loads what you are looking at first, keeps your place in the feed, shows whether media is still loading or failed, and plays videos, voice notes and songs.
• Re-optimize now includes your saved story photos, and one click works through everything.
• Your contacts now sync reliably between all your own devices, so friends keep their names and pictures.
• A relay’s storage limits no longer delete part of a video, and opening a photo or video keeps it from expiring. Update the device that hosts your relay. Parts already deleted are not restored.
• Click a photo to open it large, use arrows on photo sets, and swipe through stories.

## whats_new_previous
2.0.2 — Optimized for iPhone Duo. Opened flat on a dual-screen phone, and on iPad, the feed and profile now sit in a centered column, so photos and videos are no longer huge and you scroll less.
• A finished call no longer leaves the next one saying "Connected" before the media is flowing.
• Calls over your relay keep playing when a single audio frame is lost, instead of freezing.
• Undo after deleting a relay now puts it back in its circles.
• An Instagram import interrupted by an update picks up where it stopped.

## marketing_url
https://wemiller.com/apps/haven/

## support_url
https://wemiller.com/

## privacy_policy_url
https://wemiller.com/privacy/

## review_notes
WHAT IS NEW IN 2.2.5
iPhone has 2.2.4. This also replaces our 2.2.4 Mac submission still in review (Mac has 2.2.2). Reliability fixes, including an out-of-memory crash while sending the user's own linked browser its access. No new permissions, entitlements or data collection, and no change to who can read anything.
- History sent to the same user's other devices is signed with the account key they already share. What a receiver accepts is unchanged.
- Re-optimize (Settings > Storage) includes saved stories and finishes in one cancellable tap.
- A video post is announced only once recipients can play it; a nearby circle member gets it directly over the existing nearby link, sealed to them. No new permission.
- Contacts sync consistently between a user's devices; the optional relay now expires a video whole.
- The optional web client moved to wemiller.com/apps/haven/app.

STILL NEW SINCE THE LAST APPROVED MAC VERSION (security-relevant, introduced in 2.2.3)
A member's own linked browser, approved by name, never holds the account key. A device that does sends it each older item's own key once, signed and encrypted to that browser only. Removing the browser stops new access.

Haven is a serverless, peer-to-peer, end-to-end encrypted social app for small private circles. There is no central server and no login.

HOW TO EXERCISE IT
First launch creates a local identity (no account, phone or email). Content is shared only between devices that added each other, so use two devices: on device A tap Connect → "Invite a friend" to show a QR/invite link; on device B choose Connect → scan the QR (or open the link). Posts, photos, stories, direct messages and voice calls then travel device-to-device, over the internet or over Bluetooth/Wi-Fi when nearby and offline. One device can still browse the UI.

USER-GENERATED CONTENT & SAFETY (Guideline 1.2)
All content is end-to-end encrypted between members of a private, invite-only circle, on-device, before it leaves. The developer operates no server that can see content and logs nothing, so server-side content scanning is not possible. The app ships user REPORTING: a member can report another member, which files a circle-scoped report visible to that circle and sends the developer a content-free, signed notice carrying only the reported identity key, the action and an offense category. A user approves every person who joins (nothing arrives from strangers) and can BLOCK a member and REMOVE them from a circle at any time. Removal is cryptographically enforced: a removed member is excluded from the circle's new encryption epoch and cannot decrypt anything posted afterward.

ENCRYPTION / EXPORT COMPLIANCE
Haven uses only standard, published cryptographic algorithms (X25519 + ML-KEM-768 key exchange, Ed25519 + ML-DSA signatures, AES-256-GCM, HKDF-SHA256), no proprietary cryptography. Info.plist sets ITSAppUsesNonExemptEncryption = NO; the app qualifies for the standard exemption and no French declaration applies.

NOTIFICATIONS
Push uses our own BLIND relay (a Cloudflare Worker): it forwards an already-encrypted payload it cannot read; a Notification Service Extension decrypts it on-device. No content is stored on any server.

NETWORK SERVER ENTITLEMENT (macOS — com.apple.security.network.server)
Haven is peer-to-peer, so the app must ACCEPT incoming connections:
1. Inbound P2P: a QUIC (UDP) endpoint listens for the user's own devices and invited circle members (posts, messages, call signaling).
2. The built-in circle relay (Settings → Storage → "Host a relay"): the user's Mac can act as their circle's always-on encrypted mailbox, accepting connections from circle members to store and forward end-to-end-encrypted envelopes, and serving an authenticated local HTTP interface (port 8674) for large media.
3. NAT traversal needs unsolicited inbound UDP.
To observe: enable "Host a relay" on the Mac, then post from a second device.

## review_first_name
Blaine

## review_last_name
Miller

## review_phone
+16616177188

## review_email
blaine@wemiller.com

## availability
<!-- Store policy — applied by: rocket territories "Haven" --apply   (_shared/rocket/docs/compliance.md)
     free app, no IAP — stays in the EU as a non-trader; France (ANSSI crypto filing) and China (ICP filing) are out -->
exclude: france, china
new_territories: yes

## price
<!-- Base-territory (USA) customer price — applied by: rocket price "Haven" --apply -->
free
