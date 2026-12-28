# Haven — App Store metadata

<!-- Edit, then sync: rocket meta Haven   (preview first: rocket meta Haven --dry-run) -->

## name
Haven Private Circles

## subtitle
Private, encrypted circles

## description
Haven is a private social network for the people who actually matter. No ads. No tracking. No algorithm deciding what you see. No server of ours holding your memories.

Everything you share is end-to-end encrypted with hybrid post-quantum cryptography and travels between your devices over the internet — directly, or through a relay that can't read it — or over Bluetooth and Wi‑Fi when you're together offline. Even we can't read it.

• Private circles — share with family and close friends in separate, invite‑only circles, and always see exactly who a post will reach
• Posts, photos, videos & stories — with a modern camera, easy captions, and a song
• Direct & group messages — with sender names, timestamps, and delivery checks, plus scheduled and screenshot‑protected secret messages
• Group voice & video calls — 1:1 and group, with screen sharing, peer‑to‑peer and end‑to‑end encrypted, with no call server of ours in the middle
• All your devices in sync — start on iPhone, pick up on iPad or Mac; your posts and messages follow you
• Disappearing posts — you decide how long things stick around
• Nearby sharing — works with no internet at all, phone to phone
• Your relay does the heavy lifting — photos and videos go up once to a relay you run and friends fetch them from there, so your phone stays cool; or keep memories on your own S3 bucket
• Stays out of your way — big transfers wait while you're on a call, or when your device is hot or in Low Power Mode
• No account, no phone number, no email — your identity lives only on your device

Haven is a stronghold for the people you love. Everything is end-to-end encrypted between your devices, so advertisers, data brokers and even the people who made it have no way into your circle's content.

HAVEN PLUS (OPTIONAL IN-APP PURCHASE)
Haven is free to use. Haven Plus is an optional upgrade, a yearly subscription or a one-time purchase, with the price shown in the app before you buy. It adds every emoji group, custom emoji and GIF sending, up to 30 photos or videos per post (10 without Plus), higher-quality photos, calls with more than three people, longer video and voice messages, and six more palettes. Everyone can always receive, read and reply. Anyone who bought Haven before it went free keeps Plus for life.

Haven Plus is completely optional. Haven is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find Haven useful, it is appreciated, and the free app stays free either way.

Terms of Use: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
Privacy Policy: https://wemiller.com/privacy/

## keywords
private,encrypted,family,friends,circle,secure,messaging,offline,stories,calls,no ads,quantum

## promotional_text
Free to use. Haven Plus is an optional in-app purchase: custom emoji and GIFs, 30 photos or videos per post, higher-quality photos and bigger calls.

## whats_new
2.4.4 — Keeps your history safe.
• Fixes several ways a device could lose posts, messages, contacts or media. Lost posts are reloaded on their own.
• A post made while many uploads were waiting is no longer dropped.
• A GIF you pick from Klipy is now attached as the GIF itself, not as a link.
• Every direct message shows the person it is with.
• Videos arrive much more reliably when you are away from home.
• Alerts wait until there is something to see.
• Animated custom emoji move again.
• You can unsend your own comments, GIFs too. Unsending no longer alerts anyone.

## whats_new_macos
2.4.4 — Keeps your history safe.
• Fixes several ways a device could lose posts, messages, contacts or media. Lost posts are reloaded on their own.
• A post made while many uploads were waiting is no longer dropped.
• A GIF you pick from Klipy is now attached as the GIF itself, not as a link.
• Every direct message shows the person it is with.
• Videos arrive much more reliably when you are away from home.
• Alerts wait until there is something to see.
• Animated custom emoji move again.
• You can unsend your own comments, GIFs too. Unsending no longer alerts anyone.

## whats_new_windows
2.4.4 — Keeps your history safe.
• Fixes several ways a device could lose posts, messages, contacts or media.
• A post or message made while you have no connection goes out as soon as one is back.
• Videos arrive much more reliably when you are away from home.
• You can unsend your own comments.
• Haven Plus, the optional extras, can now be bought and unlocked inside the app.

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
Haven 2.4.4: fixes that stop history from being lost, more reliable video delivery, and a GIF picked in the Klipy search is now attached as the GIF itself. People can unsend their own comments, and unsending alerts nobody.

IN-APP PURCHASES
Haven is free. Haven Plus is optional: a yearly subscription (haven.plus.yearly) or a one-time purchase (haven.plus.lifetime). Open it from the You tab > Settings (gear) > Appearance > Haven Plus. Everyone can receive, read and reply without it. It adds custom emoji and GIF sending, more photos or videos per post, higher-quality photos, larger calls, longer video and voice messages and more colour palettes.

GIF SEARCH
Optional and off until the user accepts it (attach menu > "GIF search (Klipy)"; sending GIFs is part of Haven Plus). Once accepted, the device contacts Klipy directly, which sees its IP address and what is searched for and viewed; nothing goes through a developer server. A picked GIF is attached and sent end-to-end encrypted. Members can also add custom emoji and paste GIFs. This is user content inside private circles, covered by the Report, hide, remove-member and block controls described below.

Haven is a peer-to-peer, end-to-end encrypted social app for small private circles. There is no central server and no login.

HOW TO EXERCISE IT
First launch creates a local identity (no account, phone or email). Content is shared only between devices that added each other, so use two devices: on device A tap Connect → "Invite a friend" to show a QR/invite link; on device B choose Connect → scan the QR (or open the link). Posts, photos, stories, direct messages and voice calls then travel device-to-device, over the internet or over Bluetooth/Wi-Fi when nearby and offline. One device can still browse the UI.

USER-GENERATED CONTENT & SAFETY (Guideline 1.2)
All content is end-to-end encrypted between members of a private, invite-only circle, on-device, before it leaves. The developer operates no server that can see content, so server-side content scanning is not possible. The app ships user REPORTING: a member can report another member, which files a circle-scoped report visible to that circle and sends the developer a content-free, signed notice carrying only the reported identity key, the action and an offense category. A user approves every person who joins (nothing arrives from strangers) and can BLOCK a member and REMOVE them from a circle at any time. Removal is cryptographically enforced: a removed member is excluded from the circle's new encryption epoch and cannot decrypt anything posted afterward.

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
     free download with optional Plus IAPs — stays in the EU as a non-trader; France (ANSSI crypto filing) and China (ICP filing) are out -->
exclude: france, china
new_territories: yes

## price
<!-- Base-territory (USA) customer price — applied by: rocket price "Haven" --apply -->
free
