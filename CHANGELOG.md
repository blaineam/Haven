# Changelog

All notable changes to Haven are recorded here. Haven is in **alpha**; entries are grouped
by dated waves (a batch of work committed together and rolled into the next build). See
[`PROGRESS.md`](PROGRESS.md) for the live build/shipping status and
[`docs/ROADMAP.md`](docs/ROADMAP.md) for milestones.

Format loosely follows [Keep a Changelog](https://keepachangelog.com/).

## Unreleased

### Added
- **GIFs go on moving when Haven makes them smaller, on every platform.** On iPhone, iPad and Mac a GIF picked from the photo library, dropped from Files,
  shared to Haven or imported became a still, and re-optimizing did the same to GIFs that were shared already (also on Windows, Linux and in the
  browser). Now GIFs, animated WebP and APNG, and HEIC sequences keep every frame and their timing and get 25 to 90% smaller. When a post already
  lost its animation, Recover details finds the GIF in your photo library, or the copy Haven still has, and the same post moves again. GIFs also move
  in stories on iPhone and Mac, and "Save to Photos" saves them as GIFs.
- **Recover details stops looking after 10 seconds** (iPhone, iPad, Mac). When the original wasn't in your photo library, Haven read up to four longer
  videos from start to end, one bar after the other. Now it is one search with one bar: the likeliest first, longer videos are only sampled, and without a
  match it says that no original was found. Recovering everything you shared leaves such a post out until your photo library changes.
- **A way to the plans on the main screen** (iPhone, iPad, Mac): a gem in your own colors until something is paid for, then a quiet outline. The plans screen no longer waits forever on the App Store.
- **Recover details shows what it is doing.** Each video has a bar with a percentage from the encoder itself, the top says how many are done and what they
  weighed before and weigh now, and one that stops moving says so and starts again by itself. A long video goes on where it was after leaving Haven.
  When a new copy isn't used, the row says what was measured, and Compare shows the copy in the post, the new one and the original at the same moment,
  with "Use the new one anyway". Long videos are also compared where they move the most, so one that is only blocky there gets its better copy.
- **Recover details** (iPhone, iPad, Mac). For photos and videos that were compressed too hard: from a post's ⋯ menu, or for everything you shared under
  Settings, Storage. Haven looks for the original (a larger copy it still has, then your photo library, iCloud included), compares the pictures to be sure,
  compresses it again with today's quality and updates the same post: place, date, comments and reactions stay, nobody gets an alert, and friends keep the
  copy they have until the better one is ready for them. A trimmed post is found inside the longer video. When Haven isn't sure it shows both and asks,
  and when an original is gone, or a new copy wouldn't look better, the post stays as it is. Everything is compared on your device.
- **A recovered video is never larger than a new post of its length may be** (iPhone, iPad, Mac). In TestFlight build 744 some came out many times
  too large. Those are replaced by a right-sized copy by themselves, on Wi-Fi or when Recover details is opened, without an alert, and the large ones
  are no longer sent.
- **A profile photo can be moved and zoomed before it is used, on every platform.** Picking a picture opens it behind a round window: drag, pinch,
  scroll, a slider, arrow keys and VoiceOver or TalkBack all work, and Adjust opens it again where you left it (on iPhone, iPad and Mac any time later,
  elsewhere while the screen is open). Before, Haven always used the middle of the picture. The photo friends receive is no bigger than before,
  but all of it is now the part they see, so it looks sharper. Photos already set stay as they are.
- **Your own comments can be unsent, on every platform.** A ⋯ beside a comment of yours offers Unsend (and, on iPhone, iPad and Mac, Edit where
  there are words), and it takes back everything in the comment, a GIF or photo too, for everyone. On iPhone, iPad and Mac a long press already had
  "Delete", now called Unsend, but a picture's own long press hid it, so a comment that was only a GIF could not be taken back; the picture's
  menu now has the same rows. Android and desktop had no way to do it.
- **Haven Plus can be bought and unlocked on Windows, on Linux and in the direct Android download.** The Plus sheet opens Stripe's page, which shows the
  price first, and picks the purchase up when you come back, or at the next start if Haven was closed. A licence code works there too. Before,
  Windows and Linux had no way to buy it and accepted no licence at all, and the Android download took only a code. The licence is checked on the
  device; nothing about it reaches a relay or another person.
- **Tap Post and leave** (iPhone and iPad; the button works at once on Mac too). Post no longer waits for videos to be compressed: the post shows in
  your feed right away as "Still sending", and Haven does the rest. On iOS 26 and later it goes on compressing and uploading after you leave, with
  iOS's own progress display; on earlier versions it uses the half minute iOS allows, then goes on when iOS gives it a moment or you open Haven.
  Leaving, losing the connection or quitting loses nothing: long videos are compressed in pieces that are kept, uploads go on from the last part,
  and nothing is posted twice or at full camera size.
- **Tap Post and leave, on Android too.** Post works at once, the post shows in your feed as "Still sending", and a notification shows how far it is
  while Haven is closed. Before, leaving the Circle tab threw away a video that was still being compressed, and a post sent meanwhile went out
  without it.

### Changed
- **The Haven Plus screen shows what you get** (iPhone, iPad, Mac). A picture for each paid feature, both Plus plans and the Miller Suite bundles in
  one screen, with the price, the renewal terms, Restore and the legal links always in view. It opens saying what you just tried to use. Anyone who
  already has Plus, including people who bought Haven while it was paid, is not offered it again.
- **The "Sending" pill's dot is Haven's accent color** (iPhone, iPad, Mac, Android).
- **Haven in a browser has the same free limits as the apps.** It gave the Plus features away: every emoji group, custom emoji and GIF sending,
  15-minute clips, 30 photos a post, higher-quality photos, all palettes and larger calls. Someone who already used custom emoji or GIFs in a
  browser keeps them, and a palette already chosen stays. Seeing what others send is not limited. Haven Plus can't be bought or used in a
  browser, and its sheet there says so.
- **Tapping someone in your circle opens their profile** (iPhone, iPad, Mac), with their posts and Message on it. The row was not tappable before.
- **Your circle says Online or Offline beside each person** (iPhone, iPad, Mac), the words a conversation already uses, in place of "Connected"
  and "Waiting to connect". The note under the list now explains those words, in every language.
- **A long video plays while the rest of it loads** (iPhone, iPad, Mac). It starts after the first second or two of download instead of after the
  last. A new post says, inside the part its author signs, how each piece of its video must look, and Haven plays only pieces that match; nothing
  about how videos are encrypted, or for whom, has changed, and the finished file is still checked as a whole. Your posts of the last two weeks get
  the same by themselves once your iPhone has updated. Android and desktop still wait for the whole video.

### Fixed
- **Photos, videos and posts load much sooner on Android.** Haven for Android loaded one file at a time, in the same line as its own uploads, and
  oldest and newest alike: a photo on screen waited for a video going up and for every file before it, and one file a relay never answered for held
  up all the rest. Uploads and downloads now have a line each, several files load at once, what is on screen goes first and just-arrived posts next, and an
  older video lets them have the connection. One request that failed closed a relay for two minutes for everything; it is now asked again within seconds,
  and a file that hangs no longer counts against a relay that is answering others. A request the network repeated by itself is signed again instead of being
  taken for a refusal. Posts show as they are fetched, eight at a time and from every relay at once; before, one relay that was away or a long
  absence held them all back until the end.
- **Videos in a post with several photos or videos have their blurred picture around them again** (iPhone, iPad, Mac), not black bars.
- **A post opened from a notification shows what the notification was about** (iPhone, iPad, Mac). Tapping "reacted to your post" opened the post as it
  was a moment before, and the reaction showed only after closing it and opening it again. The post still opens at once, and reactions, comments
  and edits now appear in it as they arrive, for as long as it is open; your own reactions and comments there, too. When the connection was too
  poor to fetch it before the alert, a tap keeps asking for it instead of once.
- **Videos look much better, and still stay small** (iPhone, iPad, Mac; also Android, Windows and Linux). Clips with a lot going on, such as night
  lights, a crowd or a fast camera move, came out blocky: every video got the same few bits a second, and 60 or 120 frames a second shared them.
  A video now gets the size its picture needs, at 30 frames a second: calm ones are as small as before, busy ones get more. Five minutes are
  never more than 200 MB, and the longest video never more than 300 MB.
- **"Higher quality" covers videos too** (Haven Plus). For the posts you choose, videos keep up to 60 frames a second and get a finer picture; 15
  minutes stay under 400 MB. On Android that holds for clips up to a minute; Windows and Linux keep 30 frames a second.
- **Posting a large video no longer needs four times its size in memory**, and naming the song in it no longer reads all of it. In the browser, a
  video over 64 MB is no longer thrown away as damaged. A full Android phone no longer takes a large video for a broken one.
- **A Miller Suite purchase now reaches Haven from the other apps, and Haven's reaches them** (iPhone, iPad, Mac). Haven looked in one shared
  keychain place and not in iCloud, so a Suite bought in an app that keeps it elsewhere, or on another device, was not found. It now reads and
  writes the standard places every Suite app uses, including the Apple-signed purchase record in your own private iCloud. No Haven data goes
  there, and Haven's own keys stay where they are. The note on the Plus sheet now says the app keeps working either way.
- **A friend request always waits for the other person** (iPhone, iPad, Mac, Windows, Linux). A link made by someone with a relay already let you
  ask while they were away, but only one request fit behind each link: when two people used the same link, the second took the first one's
  place, and after the first approval the link stopped working for everyone else. Each person now gets a place of their own, which nobody
  else holding the link can read, replace or answer. Requests you haven't answered are kept when Haven closes. One answered long after the
  link was made is no longer refused by the relay, one a relay lost is sent again, and a large profile photo can't stop a request: it follows
  once you're friends. Someone whose invite comes from a person with no relay still has to be online at the same time as them, once.
- **A friend link set to never expire keeps working.** It takes requests however old it is and however many people have used it. "Open in the
  Haven app" on the website now hands over the whole link, so a request sent from there can wait too.
- **Ignoring a friend request keeps it away.** On iPhone, iPad and Mac there was only Accept and Block; elsewhere an ignored request came
  back within minutes. It now stays away for 30 days, or until that person answers a newer link of yours. They aren't told.
- **Videos no longer go out at full camera size without a word** (iPhone, iPad, Mac). When compressing was cut short, for example by leaving
  Haven or locking the phone, the camera file was posted in its place, often twenty times as large. Haven now starts over when it is open again,
  and if a video really can't be made smaller it says so and lets you try again, send it at full size or leave it out.
  When a video is made smaller after posting, friends keep the old copy until the smaller one is on the relay, nothing is replaced by an
  incomplete video, and the larger file stays on your device until you clean up unused media yourself; the weekly clean-up used to delete it.
- **"The relay isn't accepting files from this device" only when that is so** (iPhone, iPad, Mac). It showed when the circle's own relay missed one try and
  another relay, which doesn't serve the circle, said no; and it stayed until the file was up. Now such a relay is passed over without a word, the
  circle's relay is asked again within seconds, and only a refusal that goes on for more than a minute is shown, with the relay's name and what helps.
  A question the system sends twice after a dropped connection is signed again; the relay turned the second one down as a repeat.
- **Two tries at the same file no longer make Haven skip its relay for a minute** (iPhone, iPad, Mac). When a file just posted was also asked for by a
  friend, the slower of the two found its sealed copy gone and took the relay for unreachable.
- **Asking a relay for a lot at once no longer gets a device turned away** (iPhone, iPad, Mac, relay). After more than 4,096 requests in five minutes, a relay
  refused all that followed, new posts too. Haven now keeps below that by itself, and a relay takes eight times as many and says "busy" instead.
- **A relay no longer writes its circle link to its output at every start** (relay). `haven-relay link` shows it.
- **One file that hangs no longer stops everything else for a minute** (iPhone, iPad, Mac). When a photo or video did not come within 20 seconds, Haven
  took the whole relay for unreachable and asked it for nothing for a minute, although it was sending other files the whole time.
- **Loading goes on after leaving Wi-Fi** (iPhone, iPad, Mac). A request that was still under way on the old network failed after the switch and closed the
  relay for a minute on the new one.
- **What you look at loads first, whatever its age** (iPhone, iPad, Mac). A video on screen could lose its place when its still arrived, and then came
  after every video of the newest post. The next file now starts at once instead of two seconds after the last. And a new friend no longer sees an empty feed because the key to a long history came late in the list.
- **Friends' posts show and load sooner** (iPhone, iPad, Mac). A video on its way shows its still instead of a gray box. What is on screen loads first,
  then the newest posts, and it also loads during a call or in Low Power Mode, when it used to wait without saying so. A full-size original loads
  only when someone picks "Show original", and a large video its author has made smaller since is no longer downloaded to the end.
- **Opening Haven shows friends' posts at once, also after days away and when a relay is off** (iPhone, iPad, Mac). Posts appear as each relay
  answers; before, one relay that was away kept everything off the screen until its requests had timed out. A long absence is caught up in one
  go; before, 200 files came at a time with 45 seconds in between.
- **Photos and videos made smaller after posting no longer get stuck** (iPhone, iPad, Mac). They waited behind spare copies, which stand still during
  calls, on a warm phone and in Low Power Mode, and the sync pill didn't count them. They now upload like a new post, and friends keep the old
  copies until the smaller ones are on the relay. Anything posted in the last week that friends still can't fetch moves up as well.
- **A post with several videos uploads without standing still** (iPhone, iPad, Mac). A post could sit at "Uploading" for an hour on the relay's own
  Wi-Fi. A file now counts as uploaded once one relay friends can reach has it, and the other relays get their copies afterwards; before, every
  file went to every relay in turn before the next could start. While no relay answers, Haven asks again every 3 to 30 seconds and holds it
  against no file; before, each try counted twice, waits grew to an hour, and a file that had failed early stayed behind while others went past
  it. Opening Haven, a change of network, or any file getting through ends the waits. A part of a video that fails is sent again instead of
  failing everything behind it. Photos go before videos.
- **New posts upload at full speed in Low Power Mode on Wi-Fi** (iPhone). During calls and on a hot phone uploads still make room, and older backups,
  extra copies and serving friends still wait in Low Power Mode.
- **An upload that can't go says why** (iPhone, iPad, Mac): no room on the device or on the relay, a relay that refuses, or a file that is gone. The
  reason shows under the post, in the sync page and under "Where this is stored". A file that is on neither the device nor any relay no longer
  keeps the rest of its post from friends, and the storage limits no longer delete a file that is still waiting to be uploaded.
- **The sync pill, its page, the post and "Where this is stored" count the same things** (iPhone, iPad, Mac): photos and videos. The pill counted previews
  too, and the page showed only what went to nearby devices, usually zeros.
- **Videos are prepared faster, and the draft stays still** (iPhone, iPad, Mac). Videos are compressed one at a time at up to 30 frames a second, and the
  right quality is found on a short sample; before, all were compressed at once at the camera's frame rate, up to four times each. Every photo and
  video has its place in the draft from the start, photos show at once, and one steady bar covers all the videos.
- **Haven in a browser on a shared computer no longer leaves saved GIFs behind.** GIFs added to My GIFs were kept in the browser after the tab was
  closed, and even after signing out, where the next person could find them. Outside "this is my computer" they now last only as long as the page,
  and any that an earlier version left are deleted on the next visit. Signing out or being removed deletes them on any computer. On "this is
  my computer" they stay as before.
- **Unsending no longer alerts anyone** (iPhone, iPad, Mac). Taking back a post, comment or message sent everyone an "Unsent a post" alert. It now
  reaches friends' devices silently, as it already did from Android and desktop, and an alert for the item itself that had not gone out yet is
  dropped. The sender's app makes these alerts, so friends on older versions stop getting them for what you unsend; an older version's own
  unsends arrive on an updated iPhone without a sound, and on an updated Mac not at all. An item that arrives already taken back is not
  announced on Android or desktop either, and taking back the newest item no longer announces the one before it.
- **"Retrying (2 waiting)" no longer stays after something is unsent** (iPhone, iPad, Mac; also Android until it is restarted). The upload of a
  picture whose post or comment was taken back kept its place in the count, though nothing would send it again. It is now given up, and what
  an earlier version left behind is cleared when Haven opens. Two more causes of a pill that never clears: something already on one of your
  relays counted as unsent while another relay was down, and a circle without any relay made every other circle say "Retrying".
- **Linux desktop: updated the D-Bus library (zbus 5.19.2 and 6.10.0) used by notifications** (RUSTSEC-2026-0724, -0740, -0741). Another program
  on the same D-Bus could send a message that cut that connection off or used up memory; nothing could be read or changed.
- **Updated `ws` in the website deploy tooling** (two denial-of-service advisories). It is not part of any app.
- **A post or message made while no relay answers goes out as soon as one does** (Android, desktop, web). After about three minutes of failed
  tries it waited for the next full catch-up, up to a day later, and on Android closing the app ended even those tries. Android now keeps what no
  relay has taken on the phone and sends it from the background too; desktop and web keep trying every five minutes.
- **A post made while many uploads are waiting is no longer dropped from the upload queue** (iPhone, iPad, Mac). With the queue full (200
  events, for example after a long time with the relay unreachable), an event posted while a retry was running was never sent to the relay.
- **iPhone and iPad: "Save to My GIFs" shows on a long press**, on a GIF in a post or a comment. The menu was built before Haven had
  looked whether the picture moves, so the row was left out.

### Changed
- **The Google Play build is a free edition with no mention of a paid one** (`docs/PAID-TIER.md`). The sheet, the locked rows and every text about it are
  out of that build, in all nine languages; a control that can't be used there is not shown, and what can still be run into says what to do
  instead. It now has the same limits as the free tier elsewhere. What is already posted, drafted or in use stays as it is.
- **A GIF picked in the Klipy search is attached as the GIF itself, not sent as a link** (iPhone, iPad, Mac, Android, desktop). The sender's device
  loads it once from Klipy and attaches it as it does a pasted GIF or one from My GIFs: encrypted, removable before sending, together with what
  was typed. Whoever gets it never contacts Klipy. If the file will not load or is over the 16 MB limit the next smaller one is tried, and if none
  works the search says so; a link is never sent instead. No request goes through a Haven server and nothing else from Klipy is kept. Links already
  in conversations are still cards, as below. The consent and the setting are reworded.
- **Klipy links load by themselves, on every platform.** Once a device has accepted Klipy, a link follows Settings > Motion > Play GIFs: on
  Automatically it loads as it comes on screen, the ones already in a conversation too; on Tap to play or Never, with Reduce Motion, and
  while a battery or data saver is on, it waits for a tap. The consent and the setting now say so, and that Klipy sees which GIFs you view.
- **No "KLIPY" mark on a loaded GIF** (optional in Klipy's attribution rules). "Search KLIPY", the one required, and "Powered by KLIPY" stay.
- **The GIF search and emoji search boxes are capsules**, of the same glass as the composer on iPhone, iPad, Mac and desktop.
- **iPhone, iPad and Mac: the Paste button under a post shows only while you write a reply to it.** With an image on the clipboard it sat under
  every post in the feed. The post and message composers keep theirs.

- The optional-support note now says these apps are a hobby project, not a full-time job (all languages).

### Changed
- **iOS and macOS: Haven sells and accepts the Miller Suite, including the one-time Ultimate Lifetime, next to Haven Plus (version 2.4.2, build 719).** The Plus sheet now also lists Suite and Ultimate (monthly, yearly) and, as its own card with its own button, Ultimate Lifetime (`com.blaineam.kith.suite.ultimate.lifetime`); prices come from the App Store only. Anyone with Haven Plus, anyone who bought Haven while it cost money, and anyone whose Suite, Ultimate or Ultimate Lifetime covers Haven (bought here or in another Suite app) gets the Plus features: the sources are an OR and none takes another away. Nothing changes for people who already pay. The Suite check runs on this device from Apple-signed purchase records (MillerSuite verifies them against the bundled Apple root); the record is kept in a shared keychain group, never in iCloud, and nothing Suite-related is sent anywhere or put in a frame, request, profile or push call. An unreadable record (locked keychain) never takes Plus away. MillerSuite is an in-repo copy of ark 2cfe110 (`apple/Scripts/sync-miller-suite.sh`), replacing the copied offer rule; `MILLER_SUITE_REGISTRY_B64` supplies the private registry to Xcode Cloud (without it a build recognises no Suite purchase and must not be submitted). Tests: `HavenEarlierBuyerTests`, `HavenSuiteLifetimeTests` in HavenLogicTests.
- **iOS and macOS: Haven Plus shows itself, rarely.** Someone who has published five posts on three different days and has bought nothing sees the Plus sheet once, when they change tabs with nothing else open. Three times in all, weeks apart, never during a call, never next to a review request, never to anyone who paid. It is decided on the device alone and nothing is sent. Settings still opens it any time.
- **Core: x25519-dalek 3.** Moves the classical key-agreement crate to 3.0.0 (one curve25519-dalek in the tree instead of two). Ephemeral X25519 keys are still drawn as 32 bytes from the same RNG, so the deterministic TreeKEM output is unchanged; all haven-p2p tests pass.
- **iOS and macOS: the same targeted retry.** A relay restore that missed only because every relay was unreachable or parked (and none said "not here") is requested again 65 s later (the doors are parked 25-60 s), up to 3 times per ref.
- **Android: media whose relays were only unreachable is retried in ~2 minutes, not at the next sweep.** When a relay restore misses because every relay was unreachable (a front door the phone parked for 120 s, an iroh dial that timed out) and none answered "not here", the restore is queued again once the parked door is forgiven (up to 3 times per ref). Found by the 2026-12-18 full guest run: a video stayed "waiting for the sender" for 4 minutes while a surviving relay held it.
- **Web smoke: a quick tunnel that never comes up is retried.** The public-rendezvous WebKit run restarts the primary for a fresh Cloudflare quick tunnel (up to 3 tries, 75 s each) instead of failing when the provider's hostname never answers.
- **E2E harness: three Android flakes from the 2026-12-18 full guest run (555 pass / 3 fail, no product bug found).** The single-app screenshare step taps "Wait" on a system "isn't responding" dialog instead of burning its budget; the Terms step retries the You tab and gear with longer windows and saves the UI dump when it still fails; the multirelay failover leg waits out Android's 120 s HTTP-door cooldown left by the previous relay toggle.
- Dependencies (core and desktop, both lockfiles together): iroh, iroh-relay, iroh-base, iroh-dns and the noq QUIC crates 1.5.0 to 1.6.0, `rustls` 0.23.49, `rcgen` 0.14.12, `rand` 0.10.5, `tokio-rustls-acme` 0.11.0. iroh 1.7 is held back: its QUIC engine needs `ml-kem` 0.3, and Haven's post-quantum key exchange is still on `ml-kem` 0.2. Third-party notices regenerated. No app, store or version change.

### Fixed
- **Ways a device could lose posts, messages, contacts, keys or media, found by reading every platform after the December 25 loss.**
  - *Every platform:* a saved history holding one part this version cannot read (an event kind from a newer version, a damaged field) counted as no
    history: the app started empty and saved that over it. It now loads without that part, and writes the part back untouched for the version that
    can read it. A history written by 2.2.8, the App Store version, is a test fixture now.
  - *iPhone, iPad, Mac:* switching to another account and back refused the first account's history. A spare copy older than the last save is kept
    and merged instead of written over, and only ever into the account it belongs to.
  - *Desktop:* two saves at once shared one temporary file and could leave a mixture, or the older of the two, as the only copy. Saves are one at
    a time now, each with its own file, and the last one is kept under a second name that older versions do not know. When the history cannot be
    read right now (a locked password store), Haven says so and closes instead of starting empty.
  - *Android and desktop:* a damaged or older history is set aside, never deleted, and what comes after is saved; it used to refuse every save, at
    every start, without a word. A device that lost its history no longer tells the account's other devices that its circles and contacts were
    removed, reads the relays again from the start, and holds the weekly media cleanup.
  - *Weekly media cleanup:* keeps the pictures of custom emoji, which no post names and which it deleted after two days (every platform). Storage
    limits on desktop no longer take the only copy of a picture that is on no relay yet.
  - *Scheduled posts:* one that came due while Android was closed was dropped unsent; so was one, on desktop, for a circle not back yet. They wait.
  - *Android:* scanning a transfer code of the account already on the phone erased its history.
  - *Upgraded circles:* a second device accepting the upgrade after the new circle was already there left the old posts behind.
  - *Relays:* one that was switched off for weeks deleted its whole mailbox when it came back, before anyone could connect. It gives its members
    two days first. Posts and messages reach the disk before a relay says "stored", and the empty file a power cut leaves counts as missing, so it
    is sent again.
  - *A copy for 7 days (iPhone, iPad, Mac, Android, desktop):* when a save would make the history more than a quarter smaller at once, what it was
    before is kept, locked, for 7 days, at most three such copies. Settings says so and can bring it back or erase it. Nothing in it comes back by
    itself, except when a start finds the history missing. While it is kept the weekly media cleanup deletes nothing. Something deleted in that time
    can therefore stay in the copy for up to 7 days. The web version, which has little storage, keeps none.
- **"Frequently used" and the one-tap reactions showed a custom emoji as its code** (`:name#1b87c20b:`) on iPhone, iPad, Mac and desktop. They
  draw its picture, in a cell the size of every other. One whose picture is not on the device, or that the circle does not have, is left out.
- **A single picture, video or GIF in a message could show as a story, or vanish behind "Story no longer available"** (iPhone, iPad, Mac,
  desktop; the first half also on Android). To cope with story replies from before 1.4.5, which carried only the story's picture, a message with
  one picture was taken for a reply to whatever story the friend had up, and a day later for a reply to a story that had ended. Replies have
  carried the story's link since August, so only messages from before 2026-09-12 are still matched by time, and none are guessed by shape or age.
  Pictures hidden this way come back.
- **iPhone, iPad, Mac: a GIF in a message shows whole**, in its own shape, with its play button on it, instead of cropped to a tall box.
- **Desktop: text typed as a secret message went out in the open when a GIF from My GIFs was sent with it.** It goes out as a secret. Picking a
  GIF while a message is being edited no longer sends the edit as a new message.
- **Android: the activity list named a custom emoji reaction by its code.** It shows `:name:`, as the notification does.
- **Emoji the device cannot draw showed as boxed question marks** on iPhone, iPad and Mac. The check asked only whether the font had a glyph,
  and the box is one. It now compares with what the device draws for a code point nothing is assigned to, so newer emoji appear by
  themselves after a system update. A friend's reaction with one shows a quiet dashed stand-in, on every platform.
- **The Klipy card's words touched its edges, and a post or comment drew the card twice** (iPhone, iPad, Mac). The card and the GIF that
  replaces it now share one size, with room for the words whatever the GIF's shape, on every platform.
- **iPhone, iPad and Mac: photos and videos are never cleared away while posts are missing.** Installing an older App Store version over a
  newer one left a phone with no posts (the old version can't read the sealed history, starts empty and saves over it), and every stored
  photo and video then counted as unused. The weekly cleanup deletes unused media without asking.
  - A launch that finds the history missing or set aside beside stored media stops every deletion nobody asked for: the weekly cleanup, the
    clean-up after expired posts, and the age and size limits for media no post names. That lasts until the person cleans up themselves, and
    Settings first says that posts may be missing.
  - Whatever the reason, a cleanup nobody asked for never takes more than a quarter of the library.
- **iPhone, iPad and Mac: installing an older version no longer costs the posts, and lost posts are reloaded without asking.**
  - The history is kept under a second name that older versions don't touch (a clone: no extra writing, and no space while the two match). When
    the main file was overwritten or is gone, the next launch goes on from the second one. It is held to the same checks as the main file.
  - A launch that finds the history missing takes in what an unfinished save left on the device, asks the account's other devices, and
    then reads every circle's relays: DMs first, the default circle last, a few thousand entries per launch, and not on a hot phone, in Low
    Power Mode or during a call. It only downloads and merges.
  - Such a device had also told the account's other devices that its circles and DMs were removed, and forgot who was in them, so friends'
    posts and DMs could not be opened again. While the reload runs it takes those lists back from the other devices' own records, and reads
    the friends' handshakes on the relay again (they were marked as fetched).
  - Deleting the app and installing it again kept the account but no relay address, so there was nowhere to ask. The addresses' public ids now
    stay in the Keychain beside the account, on this device only; a factory reset removes them.
  - A circle too large for one launch is read in order, from where the last launch stopped, instead of a random part each time. The keys that open
    a friend's posts sit unmarked among all other entries, and forty random parts of a circle with 115,000 entries missed a given one 24 times in
    100. On power a launch reads four times as much.
  - The reload no longer starts on a mobile connection, and neither does the history it asks the other devices for, which brings photos and videos.
- **iPhone, iPad and Mac: every direct message shows the person it is with.** A DM opened with a contact whose keys this device doesn't hold yet
  (after a reinstall or a lost history, until their Haven answers) read "Direct message" and showed the first contact's photo, so several new
  DMs all looked the same. The name and the picture now come from the DM's own id, which always names its people.
  - A lookup with no person's id matches nobody. It used to answer with the first contact in the list.
  - Such a DM now gets its person as soon as their keys arrive, and is greeted again, so what was written meanwhile reaches them. Until now it
    waited for them to open the same DM, or for the DM to be opened again from the pencil.
- **iPhone, iPad and Mac: a device that lost its history no longer tells the account's other devices that its circles were removed.** It held
  only the default circle that the launch had just made, and published every other circle as gone, and its own empty copy of the default
  circle as the newest. Only circles and contacts the person deleted are published as removed now.
- **iPhone, iPad and Mac: a new friend's posts no longer fill the memory or rewrite the whole history again and again.** Found in the code
  from a disk-writes report (1.1 GB written in 55 minutes, memory over 1 GB); that this is what closed the app is likely, not proven.
  - *Opening a video from a relay held it about four times over*: sealed, parsed, opened, and copied between Swift and the core. Large media
    now goes from file to file, and the core decrypts it in the one buffer it was read into. In the core, opening 100 MB raises memory by
    99 MB, 299 MB before. Android and desktop share the core's half of this.
  - *Nothing limited how many downloads ran at once.* The missing-media sweep starts at most 2 videos, 6 other files and 24 thumbnails or
    companions at a time, and no longer asks again for one that is still running.
  - *Every key change a sync set off, and every 24 posts of a history fetch, saved the whole history at once*, past the pacing other saves
    follow, and the saves could overlap. They share the paced save now. What must be saved before it is sent still is, and a post is still
    marked as fetched only once it is saved, so an app that is closed in between fetches it again. Saves past an hourly amount are spaced
    out, up to 8 minutes apart.
  - A piece of a video that can't be written because the storage is full is asked for again; it used to close the app.
  - A post fetched because of a push was marked as fetched before it was saved, so an app closed right after could skip it for good. It is
    marked once it is saved, like every other post.
- **iPhone, iPad and Mac: animated custom emoji move again on their own and on reaction chips.** They drew their first frame and stayed
  there. Each image reported where it is on screen through a SwiftUI preference whose combine step kept the last value, so a part of the
  same view that set none overwrote it with an empty frame, and the image counted as off screen for good. The frame is now read directly
  (`onGeometryChange`). An emoji or GIF that comes back on screen in the same place (switching tabs) plays again too.
- **Klipy GIF search: a pick is sent, not pasted.** On iPhone, iPad and Mac a picked GIF replaced whatever was typed with a raw link. In a
  message or reply it is now sent at once, as on Android and desktop; in the post composer it waits as a tile with a remove button. Wide GIFs
  no longer cover their neighbours in the grid and take their taps, and previews move. Android's post composer gained the search. Settings
  says where to pick a GIF. A loaded GIF carries Klipy's mark. Android (Play) and desktop release builds now take the key from the
  `KLIPY_APP_KEY` secret; without it the search stays out of the build. See `docs/KLIPY-GIFS.md`.
- **Videos no longer take ages (or never arrive) away from the relay's own network.** One report, several causes:
  - *Relay transfers over iroh stopped at 30 seconds whatever their size* (core, every platform). A relay without a public address is
    reached this way by everyone outside its network, and a video goes up in 8 MB parts, so below about 2.2 Mbps no part ever finished:
    it was thrown away at 30 s, the connection was closed and the retries backed off to minutes. A transfer now runs for as long as it is
    moving, up to the time the relay itself allows for that size; 30 s without progress still ends it.
  - *A direct send on a slow link cut itself off* (core). The check that a peer is still there gave each queued piece 20 s to be
    acknowledged, so a video queued faster than the link could carry it closed its own connection. It now takes 20 s of silence.
  - *iPhone and Mac sent a friend's video pieces to their account id*, which no current device listens on, and ignored the failure, so a
    friend who was not in the room never got a video directly. They go to the friend's devices now, as on Android and desktop.
  - *Direct sends from iPhone and Mac over the internet waited for the nearby (Bluetooth/Wi-Fi) link's 256 KB/s budget* even with nobody
    nearby. They run at the speed of the link now, up to 3 MB/s.
  - An author whose upload is stalled sends the video directly instead of telling the friend to wait for that upload, and a friend asks
    after 60 s instead of 150 s (iPhone, Mac, Android).
  - Measured with `Scripts/bench-slow-link.sh` on a 9 MB video (about 30 s): 1.5 Mbps to or from the relay, never finished before, 53 s
    now; direct at 20 Mbps, 36 s before
    (at the nearby link's pace), 5 s now; direct at 1 Mbps, broke off before, 79 s now.
- **An alert no longer sounds before there is something to see (iPhone, Mac, Android, desktop, web).** Every sender pushed the moment something was authored, while the reaction, comment, message or post was still uploading; a reaction is about 3.7 KB sealed (mostly the post-quantum signature), too big for the push to carry, so the alerted phone always had to fetch it and often asked too early. Friends are now woken once the event is in the circle's mailbox and, for photos, voice notes and GIF reactions, once something of each can be fetched. The wait is at most 20 s; then the alert goes out anyway. On iPhone and Mac an alert still waiting when Haven closes is kept, sealed, and goes out on the next launch.
- **iPhone: the notification extension waits for the content it announces.** It asked the relay once and showed the banner on the first "not here". It now asks again for up to 16 s, keeps envelopes over 8 KB (since 12-08 those were fetched, refused by the push inbox and marked as fetched), and a banner over the open app waits, up to 8 s, until the change is on screen. Android and desktop senders now put the event's mailbox key inside the sealed banner, as Apple does; without it the extension had nothing to fetch first.
- **Mac and Android: a banner about photos waits for a look at them** (a preview, thumbnail or still, at most 20 s) instead of showing while they download.
- **Android: echo on speaker in calls is fixed.** The phone's own echo canceller is weak or missing on many Android devices, so the far end heard themselves. Calls now use WebRTC's built-in software echo cancellation and noise suppression, the same canceller iOS runs. Version 2.4.1.
- **Apple: the backup-exclusion check reads the flag from disk, not from a URL's cached copy.** `BackupPolicy.isExcluded` could answer with the value a URL had read before the flag was changed (seen once as a failed `testSetExcludedRoundTrips` in CI, run 50242729908). It now asks through a URL with no cached values.
- **Web: scan-to-link from a page served by a relay works again.** The browser's code is made before any account has answered it, so its throwaway node is in no circle or roster, and since the 12-08 members-only DERP a relay refuses such a node: it never came online and the page showed "could not reach the relay" (the browser smoke's last step failed this way once the earlier fix let it get that far). That node now comes up on the public rendezvous relays only and the code names the one it settled on, as a page on an ordinary web site already did. The relay's members-only admission is unchanged.
- **Web: a browser served by a relay on a loopback or LAN front door can read its circle again.** Since the 12-09 relay-address hardening a browser refused every loopback address a relay document or the account's own devices taught it, including the front door that served its own page, so it linked (that rides DERP) but never learned the relay's HTTP mailbox address and never saw a new post. The browser engine now also accepts the exact address that served its page (scheme, host and port; nothing else), and native engines still refuse loopback from any document. This is what the browser smoke (`web-client.yml`) had timed out on since 12-13: "timed out waiting for that post in the browser".
- **Web smoke: a hung browser fails fast with its logs.** The site-served smoke waited on the page with calls that had no deadline, so a stuck WebKit page held the job for hours (run 50157369829 sat 75 minutes). Every page call is now bounded, the pairing wait has a deadline, the script has a watchdog that prints what the primary and the page last said, and the smoke job and each of its steps have a `timeout-minutes`. No check was relaxed. The WebKit site-served smoke itself was hanging because Playwright's Linux WebKit loses its tab once the page registers its (inert) service worker after linking "on this computer"; that one driver now blocks service workers (Chromium and `sw.test.mjs` still cover the worker), and its page-error check also ignores the address probes of relays being dialed when a page is torn down.
- **Relay:** a relay bound to loopback (behind its own proxy or tunnel) no longer advertises a LAN URL nothing listens on. Peers adopt a relay's published URLs as its new set, so the unreachable address replaced the working one the owner had added. The LAN address is advertised only when the http door is bound to a wildcard or to that address.
- **Android:** when a photo gets no AVIF preview, the log now says why (the encoder's exception, the smallest size reached, the device ABIs) instead of a bare "no preview".

### QA
- Core test `a_commit_with_a_bad_confirmation_mac_is_void_and_strands_nobody` no longer fails about once in 200 runs: it gave up after 200 random draws of the crafted commit when the honest commit's hash happened to be very high. It now draws until one out-hashes it. The assertions are unchanged.
- **The Docker-host emulator's screenshare steps get a UDP route.** A second, isolated `haven-relay` container on the Docker host (UDP 3479 only; the production relay is untouched) is the TURN server both the emulator and the QA guest can reach. The harness mints time-limited credentials on the host (`Scripts/lib/turn-creds.mjs`, format pinned against `haven_net::mint_credentials` in both languages), and the `screenshare` step points both clients' call ICE at it through a new DEBUG `ice_override` qa op (iOS/Mac and Android) and clears it after. See [`docs/QA.md`](docs/QA.md).
- The guest e2e gives the Android launch step a 22 s bound when the emulator runs on the Docker host (software-drawn, 10.6-17.6 s measured) and keeps 8 s for a native emulator; `E2E_BUDGET_LAUNCH_ANDROID` still overrides. The three Android-authored satellite preview checks are SKIPPED, with the encoder's own log line as the reason, on an x86_64 emulator (the AV1 encoder is arm64/armv7 only).

### Security
- CodeQL cleanups in repo scripts: the npx-pin check regex in `Scripts/check-floating-installs.rb` no longer backtracks super-linearly, and
  `Scripts/verify-web-site.mjs` replaces every `*` in a redirect probe, not just the first. Tooling only; no app change.

### Added
- **Haven Plus gates on desktop (owner decisions 2026-12-13).** Custom-emoji sending and GIF sending (My GIFs, Klipy) need Plus unless
  this install already used them (a local flag decided once from local data); 10 photos or videos per post free, 30 with Plus, counted
  only when adding, so a draft already over the cap still sends; a per-post opt-in higher-quality photo mode and "Also send original"
  are Plus only; a free device holds calls of up to three people and declines larger ones, with nothing about Plus sent to anyone.
  Receiving, seeing and joining stay free. Strings in the six desktop languages; tests added to `ui.test.mjs` and the DOM suites.
- **Google Play Billing removed from Haven (owner decision 2026-12-12).** The Android app no longer includes the billing library,
  products, purchase buttons or Restore; the Plus sheet on Android is informational and sells nothing. Play-distributed builds keep
  the free limits and cannot be unlocked.
- **Android Play and direct distributions.** The default build is the Play build and contains no unlock path at all (no licence code,
  claim client, signature library or strings; CI scans the bundle with `Scripts/check-play-artifact.mjs`). The direct (sideload) build,
  `-PhavenDistribution=direct`, unlocks Plus with a licence code from the Licensing service, verified offline against pinned keys
  (`docs/licensing-endpoints.json`, test or live) and refreshed in the background. Strings in 9 languages.
- **Grandfathering is now ONLY Apple buyers** (owner decision 2026-12-13). Plus for life goes to an Apple Account whose original purchase
  predates 2026-08-23. The "installed before Plus" version rule, the `firstPaidBuild`/`firstPaidMacVersion` placeholders and the Android
  and desktop local markers are removed; free-era installers get the free tier. Haven was never sold on Android, Windows or desktop.
- **Haven Plus pricing is $5.99 a year or $14.99 once, on every platform; the monthly plan is gone** (Apple product, Android and desktop
  constants, desktop licence kind, strings and the CI guard updated). Apple also grandfathers anyone whose original purchase predates
  the free switch (2026-08-23).
- **Klipy GIFs (opt-in, tap to load; Apple first, other platforms follow).** A GIF search backed by Klipy. A picked GIF is sent as a plain
  Klipy link in the message text; the recipient sees a placeholder and the GIF loads from Klipy only when they tap it. The first search
  or tap on a device asks for a one-time consent that says Klipy can see the device's IP address and what it searches for and views
  (Settings ▸ Klipy GIFs turns it off). Only `https` links on `static.klipy.com`, `static1.klipy.com` and `static2.klipy.com` become cards;
  anything else stays ordinary text, so a sender cannot point a reader's device elsewhere. Nothing is relayed, proxied, cached or stored,
  no customer id, locale or share-trigger call is sent, and older versions show the link as text. The search needs a Klipy app key
  (`HAVEN_KLIPY_APP_KEY` at build time, never committed); without one the search is hidden and received cards still work.
  Contract: `docs/klipy-gifs.json`, spec `docs/KLIPY-GIFS.md`.
- **Klipy GIFs on desktop and the browser client (opt-in, tap to load).** A message, comment or post that is exactly one
  valid Klipy link shows a "GIF from Klipy" card and loads from Klipy only when tapped, after a one-time device-local
  consent; Settings has a "Klipy GIFs" switch that puts every card back. A "GIF search (Klipy)" composer action (shown only
  when the build has `HAVEN_KLIPY_APP_KEY`) sends the picked GIF as a plain link. The link rules live in one module
  (`desktop/ui/klipy.js`); the desktop CSP gained only the three Klipy image hosts and `https://api.klipy.com`.
  See `docs/KLIPY-GIFS.md`.
- **Haven Plus, an optional paid tier (not yet released).** Core Haven stays free: messaging, receiving
  everything, calls, circles, file sharing, the default emoji, default media length and default theme.
  Plus unlocks, for what you *send or create* only: every Unicode emoji group (the Smileys & Emotion and
  People & Body groups, custom emoji and relay packs stay free), videos and voice notes up to 15 minutes
  (free: 3 minutes), and the six extra colour palettes (Sunset and Neutral stay free). Receiving is never
  gated: a free user sees a 15-minute video, every emoji and every palette their friends use. Monthly,
  yearly and lifetime. Entitlement is decided on the device from the store (StoreKit 2 on Apple, or a
  signed offline license on direct and desktop builds; Google Play Billing is not used, 2026-12-12), is never sent anywhere and never reaches a relay,
  push call, profile or backup. People who installed before Plus keep everything they have today
  (Apple: verified against the original install; Android and desktop: a local marker). Every paywall
  says plainly that Plus is optional. See `docs/PAID-TIER.md`. New CI guard `Scripts/check-paid-tier.mjs`.

## 2.3.2 (2026-12-07)

A security hardening release, from our own review of every app, the core and the relay. Nothing here
changes how circles, posts or calls work day to day.

### Security
- **Push worker: registrations expire, are rate limited, and can really be removed.** Every
  registration row now carries a 120-day expiry that a device in use refreshes (apps re-register at
  launch; the worker spends a write only when the row is 30 days old; Apple and Android also renew
  at most weekly on return to the foreground). Registration routes are limited per source bucket (a
  daily-rotating hash, never an address, never stored) and per node id, checked for token and key
  shape, and held to a hard daily budget of new keys and writes that fails closed. New
  `/unregister` and `/unregister-voip` routes, proven by the identity key, remove a token. Apple
  (notifications turned off in Settings, an invalidated VoIP token, identity erase) and Android
  (push switch off, notification permission revoked, "Start over") now call them, retrying on the
  next launch. Owner deploy steps are in `push/README.md`.
- **Push worker hardening, second pass.** The daily budget is split so renewals have their own reserve
  and no single source or node id can use up a shared ceiling; revocations and the one-time expiry stamp
  are budgeted (and the stamp no longer undoes a removal made at the same moment); a request's rate is
  charged to a node only after its signature verifies; a browser-only record now lives 30 days, as the
  privacy page says; and a removal signed before a newer registration is ignored, so a captured request
  cannot be replayed for the next 700 seconds and turning notifications off and on again keeps the
  device registered; after that a removal applies, so a phone whose clock was rolled back can still turn
  notifications off, and a renewal refreshes the registration's time. Apple and
  Android keep a removal until the worker answers `200` (a 404 or 401 is retried with backoff, then
  given up), cancel a queued removal when notifications are turned back on, and register again on return
  to the foreground. A device that had notifications off before this update removes the token the system
  still provides, once. Deploy the worker before the apps.
- **Relay addresses: who added the relay decides.** A relay that only arrived in an announcement can no
  longer be promoted to a private or `http` address because that address was saved earlier, and a relay's
  own interface document (urls, DERP, TURN) is vetted like an announcement on core, desktop, Apple and
  Android. Names are checked at connect time against loopback, link-local and (for non-owner relays)
  private answers. Limits are in `docs/SECURITY.md`.
- **Relay storage and hairpin fixes.** Rewriting a held stranger slot now counts against the byte
  budgets; replacing a parked call socket needs a signed join even when the relay is open; the legacy
  request signature can be switched off for app-hosted relays (Settings, Advanced, Relay, "Accept older
  request signatures" on Apple, Android and desktop) and defaults to off for relays built, and for
  installs first run, on or after 2027-03-01. The install date is recorded the first time the app runs,
  before any account exists, in storage that is not synced or backed up (Apple keychain, this device
  only; Android app-private; desktop preferences); an install that already had data counts as older and
  keeps it on.
- **Relay provenance can no longer be laundered.** The frame that teaches your other devices a relay
  now carries only relays you added, with a signed per-relay owner flag, and receivers trust the flag
  only on a frame signed by your account. Relays saved by an older version are settled once: they stay
  owner-added if an address is private, shared-address, `http`, a `.local`-style name or a Tailscale
  `*.ts.net` name (an announcement could not have supplied those) or they are this device's hosted
  relay; the rest become announced. Core, desktop, web, Android and Apple agree; typed LAN and tailnet
  relays keep working. An announced relay never gains private-address privileges. Nothing older records
  how a relay was added, so one case cannot be told apart: a relay addressed only by an ordinary-looking
  name that your home network resolves to a private address (split-horizon DNS on a NAS, for example)
  is treated as announced after the update, and its media over HTTP fails until you say otherwise. When
  that happens Settings, Relays shows one short question for it ("We could not tell how this relay was
  added. Tap to keep using it on your home network."), on Apple, Android and desktop, in every language
  the app has; either answer settles it and it is not asked again. Adding the relay again does the same.
- **Relays reached from an IPv6-only network.** A DNS64 answer (the `64:ff9b::/96` range) is judged by
  the IPv4 address inside it, so an IPv4-only relay name works there; loopback, private and other
  non-public addresses inside it are refused exactly as the IPv4 address would be.
- **Android relay requests share one connection pool** again (one client with the same pinned resolver,
  no proxy and no redirects), so a large sync no longer pays a TLS handshake per request.
- **Older devices and LAN-only relays.** A device on an older version sends its other devices every relay
  it knows, with nothing saying which ones it added itself and which only a circle announced, so a
  relay at a LAN or tailnet address that an older device sends to this version is not taken as yours: it
  arrives only if its address is a public one. Update the older device, or add the relay on this one
  (type or scan it); relays you add here reach your other updated devices as before.
- **Push worker source buckets** are keyed by IPv6 /64 (IPv4 as is), hashed with a per-day salt, with
  no address stored; a shared carrier address gets a larger slice of new keys while the daily total
  still fails closed. The README no longer says "very many addresses". Without the `SOURCE_SALT`
  secret the worker now makes a random secret per isolate instead of using a constant in the code, so
  the short tags cannot be reversed; set the secret at deploy (`push/README.md`) so the per-source limits
  hold across isolates too. A school, an office or a carrier address shares one slice, which the
  README now says plainly.
- **Apple: a legacy-token cleanup that fails is retried on the next launch**, and a cleanup token is
  removed only while notifications are still off. **Android** re-checks the switch when Google answers
  before removing anything.
- **Android relay connections go to the addresses that were checked** (no second DNS lookup, no proxy,
  no redirects). Apple cannot pin a URLSession connection; that window is stated in `docs/SECURITY.md`.
- **Report ledger keeps nothing derived from the signature.** The row key used a short hash of the
  report signature; it now uses a tag made from the row's own subject, action and category, so the
  signature really is checked and discarded.
- **CI: fastlane installs from a checksummed `android/Gemfile.lock`** (every gem pinned, run with
  `bundle exec`), and the Play key stays out of the process list. `Scripts/check-floating-installs.rb`
  now also rejects `gem install` of anything but Bundler, fastlane outside `bundle exec`, and a
  third-party Homebrew tap not pinned to a commit.

- **Files and links from other members are checked before they touch your device's storage.** A
  member of one of your circles could send a post whose attachment reference was written to point
  somewhere other than Haven's media folder, which could make the app delete its own files. References
  are now validated where posts arrive, again where files are read and written (Android, Apple and
  desktop), and anything unexpected is dropped. Existing saved posts are untouched.
- **Circle keys and history are stored encrypted on the device** (Android, iPhone, iPad, Mac, Windows,
  Linux). They were previously plain files next to the encrypted media. Existing data is migrated in
  place after a verified read-back; if the device's key store is unavailable Haven keeps the old file
  and waits instead of starting over. Android now also stays out of device-to-device transfer, and the
  Apple state files and decrypted media are marked out of backups where the setting allows it.
- **Changing a circle's lock needs Face ID or your passcode** (it could be switched off from the
  circle's settings without it), and a locked circle's settings, members and rename are locked with it.
  The Apple Watch now honours locked circles and notification privacy; Android circles re-lock after you
  leave the app and are hidden from screenshots and Recents.
- **Notifications and calls can no longer claim to be someone else.** The banner name and the caller
  now come from your own contacts, and a signed push from a blocked or unknown account is shown
  generically.
- **Invite links ask before connecting you** on desktop and the web client (they connected on open,
  and could bring back someone you had removed). A blocked person's link stays blocked.
- **A forged "relay owner" announce from a circle member is rejected**, a forged direct message can no
  longer use up a real message's key, and a malformed sender id can no longer crash the engine.
- **Assistant calls on Android ask first**, and the share target no longer accepts the app's own files.
- **Relays** (operators): invite, discovery and roster storage is capped and expires; per-connection
  and per-address limits and timeouts; a member-taught node can no longer read other accounts' sync
  data; forwarding for non-members is limited to members; replay checks ignore hex letter case; the TURN
  relay refuses loopback and local-service peers. The relay no longer prints circle ids or the interface
  token anywhere, logs nothing from cloudflared, and Docker runs it as a non-root user with no default
  credentials. See `docs/RELAY-AND-DEPLOY.md`.
- **Desktop and web:** song artwork loads only from Apple, profile links open only as https or mail, the
  desktop CSP is tighter, a public-computer web session keeps its notes out of long-lived storage, file
  reads are limited to files you chose, and the cloudflared download is checksum-pinned.
- **Dependencies and releases:** `serde_json` is updated (a stack-overflow advisory), key material is
  wiped on drop and no longer printed by Debug, Ed25519 signatures use strict verification, and CI now
  pins every action to a commit, runs `cargo-deny`, and publishes `SHA256SUMS` with build provenance.
- **Calls: media over the relay fallback is now sealed between the two peers.** When a call cannot
  pair directly and falls back to the relay's WebSocket path, audio and video used to travel as
  plain frames, so that relay (or a proxy in front of it) could hear and see the call. Each side now
  sends 32 random bytes inside its sealed, signed offer or answer; frames are AES-256-GCM under an
  HKDF key per direction with a rising counter. Apple, Android and desktop share one wire format and
  one test vector. A peer on an older build sends no key, so it gets no relayed media. The normal
  paths (direct and TURN) were already DTLS-SRTP with signalling sealed and signed.
- **Desktop calls: the relayed-media counter no longer restarts after a relay reconnect.** On desktop the
  sealing counter and the receive window were tied to the relay socket, so a reconnect mid-call started
  again at 1 under the same key. They are now kept per call and peer until the call ends, as Apple and
  Android already did; Apple and Android also rebuild their state only when the key itself changes
  (a peer who leaves and re-joins). Tests on all three. A re-join by the same member now replaces its
  parked relay socket at once instead of being refused for up to 90 seconds.
- **One address check for announced relays.** A relay, DERP or TURN address learned from a circle
  announcement is judged by one parser-based check in core (every numeric IPv4 spelling, mapped and
  transition IPv6, private, shared-address, link-local and local names, user-info tricks, ports);
  Apple and Android call it through the FFI. It applies to announcements only: a relay you typed in or
  scanned keeps working on a LAN or Tailscale address, and an announced private address is ignored
  unless this device already holds that exact URL for that relay.
- **Smaller hardening.** The event id is bound to the content even when an event has fields this build
  does not know. The relay has `--legacy-auth on|off` (`HAVEN_RELAY_LEGACY_AUTH`) for the older request
  signature, on by default until it is planned to default off on 2027-03-01. Moving a stored http relay
  address to https needs the relay's own answer, not just a reply. Stranger-writable relay lanes
  reserve space atomically from an index instead of walking the disk per request. Notifications with no
  timestamp are remembered 90 days and refused after 2027-03-01 (older senders only). Android keeps the
  call Answer token across process restarts. The agent's QA identity override is tests only. A browser
  tells the push worker when its notifications are turned off. The relay installer checks the release
  signature without trusting the same-origin checksum.
- **Report ledger: 90-day expiry is enforced twice.** Rows keep their key-value expiry, and the push
  worker's cron now also deletes any `ledger:` row older than 90 days or with an unreadable time,
  which removes rows written before the expiry existed. Tests added. The ledger gains no field.
- **Public copy says what the code proves.** Server, relay-log, IP, call, membership, post-quantum and
  music wording now names the mechanism; the audit sentence is dated from one source
  (`web/data/claims.json`, set with `Scripts/stamp-audit-date.sh`). `Scripts/check-claims.mjs` and
  `Scripts/claims-rules.json` fail CI on absolutes; `--release` refuses a stale date.

- **A relay learned from another of your devices keeps the addresses you already had.** The relay
  list one of your devices shares now adds to a relay's known addresses and keeps its access token
  instead of replacing them, so a shared update could no longer leave a relay with only an address
  that does not answer. A relay whose addresses have all stopped answering is also still tried
  again, so it is never skipped for the rest of the session. A shared update still cannot make a
  relay trusted on its own: only the signed owner-added flag does that.

### Terms and notices
- **Terms of use, version 2, on every platform.** Everyone is shown the updated ground rules once and
  asked to agree, on iPhone, iPad, Mac, Android, desktop and the web client. The summary now states
  plainly that blocking stays on your device and that a report leaves only an anonymous note
  (reported identity, category and date, never who reported) kept for up to 90 days, replacing a
  sentence that said actions were logged permanently with who acted against whom. It also covers the
  minimum age, calls and emergencies, and that Haven is provided as is. The full terms and the privacy
  section live on the website (`/terms/#haven`, `/privacy/#haven`); `docs/TERMS.md` now only points there.
- **Android now asks for agreement too.** A new first-launch screen with the same rules, shown again
  whenever the terms version goes up, with nothing reachable behind it until you agree.
- **Open source licenses** under Settings, About on every app, with the notice and license text for
  everything Haven is built with. The list is generated from the lockfiles (`THIRD_PARTY_NOTICES.md`,
  `Scripts/gen-third-party-notices.mjs`) and a CI check fails when a lockfile changes without it.
- The ground rules on Apple are now translated like the rest of the app.

### Known limits
- Still open and tracked: per-member time-limited TURN credentials, members-only DERP, create-only
  media storage on relays, replay protection for notification frames, and serving the web client from
  its own origin. None of them exposes message content.

### Security
- **A circle member can no longer make your device touch files outside its media folder.** A media
  reference is now reduced to one safe file name on every platform; anything naming a path maps to a
  name no content can match (Android, desktop and shared core; tests on each).
- **Relays never print circle ids, tokens or TURN passwords to a log.** The access interface is shown
  only on an interactive terminal; service output goes to nowhere; cloudflared's request log is off
  unless an operator turns it on. The Docker supervisor keeps only the tunnel hostname, in memory.
- **A sibling relay can read for replication but not write the relay's own interface document**, so one
  member's word can no longer redirect everyone's media, DERP and TURN.
- **A relay announce can no longer carry a forged owner**: a sender is reported only after its signature verifies.
- **Replaying a signed relay request with the node id in capitals no longer slips past the nonce cache.**
- **Injected direct-message envelopes can no longer burn a contact's message keys**: the signature is checked before the ratchet advances.
- **Apple: turning a circle's Face ID lock off asks for Face ID; the Watch no longer mirrors locked circles.**
- **Desktop: a `haven://` link from the system asks before it connects.**
- **Android: a spoofed referrer no longer triggers an Assistant call; shares of file:// or Haven's own files are refused; device-to-device transfer is blocked; release builds drop debug logging.**
- Dependencies: `serde_json` 1.0.157 (stack overflow on hostile JSON), `serde`, `pin-project-lite`; `heapless` dropped. Third-party GitHub Actions are pinned to commit SHAs, a cargo-audit workflow and CODEOWNERS were added, and the sample S3 compose file no longer has default credentials.
- `docs/SECURITY.md` now states plainly that engine state is not separately encrypted at rest.
- **Android dependency updates are pinned by hash.** The Compose 2026.12.00 and biometric 1.4.0 updates
  added their androidx artifacts (Google Maven only: compose, lifecycle, fragment, biometric) to the
  verified-dependency list; no existing hash changed, and the build rejects anything not on it.

## 2.3.1 (2026-12-07)

### Changed
- **Android 13 and later: no precise location.** `ACCESS_FINE_LOCATION` is declared for Android 10-12
  only, where offline Nearby cannot discover without it. Attaching a place to a post asks for
  approximate location on every version, when you tap the pin. Ahead of Google Play's precise
  location rule (mandatory 2027-01-27).

### Fixed
- **iPhone: a story photo comes out as the viewfinder showed it.** On an iPhone 17 Pro Max a photo
  was reported arriving turned a quarter turn, so the story showed the middle of a sideways picture.
  When the still's shape disagrees with the portrait viewfinder, the viewfinder's own frame is used,
  as video already does. Not yet confirmed on that hardware.
- **iPhone, iPad and Mac: the app could crash when the clock was corrected backwards.** Wall-clock timestamps are unsigned, and nine throttle checks subtracted them directly, so a clock that stepped back (a time sync, a manual change) trapped. Seen as the same crash in the media scan on two apps at once in the QA guest. A backwards step now counts as "long ago", and a source check keeps unguarded subtractions out.

### Testing
- **The e2e fleet can run in the QA guest** (`node Scripts/qa-e2e-vm.mjs`, [`docs/QA.md`](docs/QA.md)), off the Mac you are working on. Builds happen on the host, the Android emulator stays there behind a loopback-only SSH tunnel, and the stub copy that is re-signed for the guest keeps its seed in its settings (debug builds with that flag only).

## 2.3.0 (2026-12-06)

### Added
- **Every emoji, everywhere you react.** The reaction picker on iPhone, iPad, Mac, Android and desktop/web offers all of Unicode's emoji (about 1,900, generated from `emoji-test.txt` by `Scripts/emoji/gen_emoji.py`), with search by name and skin-tone / gender variants on long-press (right-click on desktop). An emoji your system cannot draw yet is hidden instead of showing an empty box.
- **Custom emoji** ([`docs/GIFS-AND-CUSTOM-EMOJI.md`](docs/GIFS-AND-CUSTOM-EMOJI.md)). Anyone in a circle can add emoji to it (a still image up to 256 px / 256 KB, or an animated one up to 256 px / 2 MB) and use `:name:` in posts, replies, messages and as a reaction; the circle's set is a sealed circle event, so it is identical on every device and older versions simply ignore it. `:` autocomplete in every composer. Bodies that are only one to three emoji render large. Core: `haven_p2p::emoji`, `EventKind::EmojiAdd/EmojiRemove`, FFI `add_emoji` / `remove_emoji` / `circle_emoji`.
- **GIFs without any GIF service.** Paste or insert a GIF from the system keyboard (Haven never contacts a GIF provider and never fetches a pasted link), keep favorites in "My GIFs", attach them to posts and replies (up to 16 MB) or react with one (up to 2 MB, `gif:<ref>`). Animation is calm: an image plays for a few seconds (at least two loops, at most six), then rests on its first frame with a ▶ badge; tap replays, only one large GIF plays at a time, and Settings › Motion offers Automatically / Tap to play / Never. Reduce Motion, Low Power and Data Saver start in Tap to play.
- **Relay emoji packs.** `haven-relay emoji init|add|rm|list` publishes a signed emoji pack from a relay, readable (never writable) by everyone that relay serves; clients verify the signature and every image's hash before drawing, keep the last good pack when a manifest is tampered with, and pin the first pack id a relay shows. The relay's access rules now allow members to read `haven/emoji/`.
- **QA.** New cross-device `emoji` step and relay-pack checks in the multirelay step of `soren run Haven e2e` (set convergence, inline resolution, custom and GIF reaction chips, caps and rejections, motion modes, relay serving, tamper and removal), with unit-tested decisions in `Scripts/lib/e2e-steps.mjs`; new unit tests on every platform.
- **The Haven agent** (`core/haven-agent`, [`docs/HAVEN-AGENT.md`](docs/HAVEN-AGENT.md)): a headless, always-on, seedless linked device of one
  account that posts to the owner's circles over a small bearer-token HTTP API (`/v1/hello`, `/v1/circles`, `/v1/circles/{id}/posts`),
  so a tool such as Shoutfetti can schedule posts to Haven circles. A key in `Idempotency-Key` makes at most one post: keys are kept 90
  days in an fsynced journal, the intent and its `created_at` are written before authoring (event ids are content-addressed, so a
  re-authoring after a crash is the same post), racing identical requests are serialised, and the agent never posts when it cannot
  record. Plain http only on loopback, or https with a supplied certificate (or `tailscale serve`); token shown once and stored as a
  hash; pictures are stripped of EXIF; rate limit and wrong-token lock-out; no CORS; nothing secret is logged. New in `haven-client`:
  `Engine::post_with_ts`, `authored_post_id`, `flush_state`, and `HAVEN_DEVICE_NAME` to name a headless device. Covered by
  `cargo test --workspace` in the core CI. No app, store or version change.

## 2.2.9 (2026-12-02, Android only)

Android only: the identity store moves to a Keystore-sealed store with a verified in-place migration and a recovery screen (never a silent new identity), calls move to Jetpack core-telecom (emulator-verified only; no real-device or car testing before release), Compose 1.13 and Kotlin 2.4 cleanups, and 82 formerly English-only strings translated into the eight other languages. Rolled out in stages on Google Play.

### Changed
- Apple build fix: the iOS and macOS Rust core did not build with the 2.2.8 dependency refresh — `libc` 0.2.191 breaks `nix` 0.26.4 on
  iOS (pinned back to 0.2.189, with `mio` 1.2.1 and `dbus-secret-service` 4.1.0 which it needed), and `netdev` 0.48 (iroh 1.5) needs
  `-lresolv` on iOS (added to the project link flags). Android, desktop and web are unaffected; their CI does not build the Apple targets.
- Android identity erase, last hardening: a marker that cannot be removed makes `finish` throw (so a stuck delete ends on the
  recovery screen instead of an endless wipe/relaunch loop), the verification also treats Firebase installation files as
  library-owned and logs only per-location counts on failure, and the push-wake call-stack boot
  (`CallRuntime.ensureReadyNow`) is gated by `IdentityGate.ensureOpen`, so it reports "not ready" during a resume window
  instead of touching half-erased stores.
- Android identity gate, third review round: while an erase marker is pending the gate is never open — a confirmed Erase
  with a pending marker only resumes (no "store opens fine" shortcut), and Try again / `open()` start the same
  background resume + relaunch instead of wiping inline on the main thread; background starts get `false` until it
  succeeds. `ensureOpen` checks the erasing flag first and retries a blocked gate at most every 30 s (a transient Keystore
  failure before first unlock no longer stalls sync for the process lifetime); Start over holds the erasing flag for
  phase 1. The verification allows any library-recreated file (profileinstaller*, WorkManager/Firebase files) and also
  checks `databases/` and `no_backup/`; a failed erase no longer deletes a marker that existed before it, and deleting
  the marker is fsynced.
- Android identity erase/recovery, delta-review fixes: `HavenCore.loadOrCreate` and the launch probe share one rule and refuse
  to mint a seed over an onboarded app ("identity missing over existing app data"); `HavenNet.init` (workers, car, Assistant,
  FCM) now goes through a memoized `IdentityGate.ensureOpen`, so `blocked` is real outside the activity; a failed Keystore key
  delete aborts the erase BEFORE any store is touched; one process-wide lock plus an `erasing` flag (surviving activity
  recreation) keep open, resume and erase from overlapping. The heavy wipe moved to the fresh process after the restart:
  `Application.onCreate` resumes a pending erase on a background thread (initialising nothing else meanwhile), verifies no
  `haven.*` prefs/files remain, deletes the marker only then, and relaunches; a failed check keeps the marker and blocks.
  The marker's directory is fsynced and `restartApp` tolerates a missing launch intent. Settings "Start over" uses the same path.
- Android: the instrumented Compose tests moved to `androidx.compose.ui.test.junit4.v2.createComposeRule` (the old rule is
  deprecated); all five Compose suites (18 tests) pass on the emulator. Haven now compiles with no warnings in main, unit-test and
  instrumented-test code. The only deprecated library left in use is `security-crypto`, read once by the legacy identity
  migration, and the Telecom/audio platform APIs already guarded by API level.
- Android identity recovery, review hardening: the confirmed Erase now re-probes the store up to 3x first and does
  nothing if it opens (it recreates the app instead; the confirm text points to Try again); the erase runs off the
  main thread with a progress line, deletes the Keystore keys BEFORE the store files, and is crash-safe — an
  fsynced `erase_pending` marker is written first and any interrupted erase (also Settings "Start over") is
  resumed at the next launch before anything reads the identity. The launch probe now also refuses an empty
  identity over an onboarded app, decrypts every field of a seedless grant, and loads the seed to catch a damaged
  one; `HavenCore.reset()` clears the seedless grant before the seed. While the identity is locked, the engine
  boot, the stay-connected service and the push-token hook do nothing; the gate catches any Throwable and the
  failure messages are TalkBack live regions. Verified on the emulator: interrupted-erase resume, and the
  destroyed-key recovery flow end to end.
- Android: calls now use Jetpack `core-telecom` (`CallsManager`) instead of the hand-written Telecom
  `ConnectionService`; the deprecated `CAPABILITY_SELF_MANAGED` / `CallAudioState` APIs are gone from Haven's own
  code. The engine hooks, the Session/Placer/RouteArbiter policy and the direct-dial fallback are unchanged. The
  old service and its manifest entry are removed, and the orphaned phone account is unregistered. The account
  shown to cars and Bluetooth is now library-built (app identity rather than the call glyph). Verified on an
  emulator only (registration, outgoing call appears in Telecom and is removed on hang-up); a real incoming
  call, car and headset answer/route still need a real-device calls QA pass before release.
- Android: filled the 82 strings that existed only in English (low-data settings, the Instagram import flow, music
  tabs, edit-post screen, `99+`) in all 8 other languages (de, es, fr, it, ja, ko, pt-BR, zh-CN); lint
  `MissingTranslation` is now clean apart from `app_name`. Machine-written: worth a native-speaker pass.
- Android: recovery screen for an identity that cannot be unlocked. `IdentityGate` probes the identity store at
  launch BEFORE anything touches `HavenCore`; if it can't be opened or migrated (legacy migration incomplete,
  Keystore key lost over existing data, legacy/new mismatch) the app shows `IdentityRecoveryScreen` instead of
  crashing: a plain explanation that nothing was deleted or changed, a "Try again" button (re-runs the open;
  success relaunches normally), and a clearly separate "Erase this identity and start over" that needs a second
  confirmation stating the consequence (identity and messages lost; recoverable only with the recovery phrase).
  Nothing is ever erased automatically. The erase wipes the identity stores and their Keystore keys (failing
  loudly, never restarting on a partial wipe), then ALL other app data (the engine never booted there, so
  engine-dependent resets would be no-ops and old contacts would otherwise attach to the new identity), then
  restarts. Only the exception class is logged — no identity data. Localized in all 9 languages. Background
  entry points (sync worker, boot service, car/Assistant cold starts) still fail loudly on a broken store until
  the app is opened; only the UI path shows the recovery screen.
- Android "Start over" no longer fails silently: the identity wipe (seed + seedless grant) now runs first and is not
  best-effort. If it fails, nothing else is wiped, the app is not restarted, and a message says the identity could
  not be erased (new `settings_start_over_failed`, all 9 languages). The remaining wipes stay best-effort.
- Android identity store, refuse-to-start behavior: if an older install's identity data cannot be migrated
  (legacy store unreadable, or it disagrees with the new store) the app crashes at launch on purpose rather
  than creating a new identity; the old data is never deleted in that state. The only recovery is clearing the
  app's storage, which destroys the on-device identity (restore from the seed backup) — intended, there is no
  recovery screen. Hardening from review: Keystore keys are created only while BOTH identity stores are
  empty (they share the aliases), identity/seedless writes use `commit()` (not `apply()`, which the restart
  paths' `Runtime.exit` can drop) and fail loudly, and `SeedlessStore` reads throw on failure instead of
  looking like "no grant".
- Android: the identity store (master seed, seedless grant) moved off the deprecated
  `EncryptedSharedPreferences` to `KeystorePrefs` — AES-256-GCM values bound to their name, HMAC-tagged
  names, both keys non-exportable in the Android Keystore. Existing installs migrate once on first
  launch: values are copied, read back and verified before the old store and its Keystore master key are
  deleted. If the old store can't be fully read and verified (retried 3x) the app THROWS at startup instead
  of opening an empty store, so a transient Keystore failure can never mint a throwaway identity; the old
  store is deleted only after every value is read back identical from the new one, and a value that
  differs between the two stores is never auto-resolved. A lost Keystore key over existing data throws
  rather than being regenerated, `SeedlessStore.isSeedless()` no longer swallows read errors, and a value
  that can't be opened still throws (never reads as "absent"). Verified on-device by upgrading an install in place: same identity,
  old files gone. Downgrading to a build older than this one after migrating loses the on-device
  identity (it would be re-created), so restore from the seed backup first. `security-crypto` remains
  only for the one-time legacy read and can be removed in a later release.
- Android: Car App templates moved to the non-deprecated `Header` API (title + start action), same
  screens. `androidx.security-crypto` (identity store) and the Telecom `CAPABILITY_SELF_MANAGED` flag
  are deliberately left on their current APIs with a documented `@Suppress`: the first has no
  drop-in successor and replacing it means re-encrypting stored identity data, the second has no
  replacement on the API levels Haven supports. The build is now warning-free.
- Android: cleared the remaining Kotlin 2.4 compiler warnings (redundant `!!`/`?.`/`?:`, the reflective
  `sync_from` result check, unchecked casts in tests); no behavior change.
- Android: Compose 1.13 / Material3 1.5 deprecations migrated, no intended behavior change:
  `rememberModalBottomSheetState` → `rememberBottomSheetState` (same sheet detents), string-based
  `BasicTextField` → state-based (`TextFieldState`) in the story editor, story reply, and share
  sheet, the storage secret-key field → `OutlinedSecureTextField` (replaces
  `PasswordVisualTransformation`; copy/cut are now disabled on that field), and
  `rememberTransformableState` → the centroid overload (centroid ignored, same pan/zoom/rotate).

## 2.2.8 (2026-12-02)

A maintenance release for every platform: the dependency and toolchain majors below, behavior-preserving, with the upstream security fixes they carry. Notes for stores are deliberately plain: nothing for users to redo, no change to who can read anything.

### Changed
- Android: toolchain bumps from Dependabot #53 — AGP 9.5.3, Kotlin 2.4.21 (Compose compiler plugin),
  Gradle 9.9.3 — plus `play-services-nearby` 19.5.1 (needs Kotlin 2.4). Kotlin 2.4 rejects reading a
  composable (`LocalContext.current`) inside `runCatching`, so the two data-saver reads in
  `CircleScreen.kt` now read the context first; behavior is unchanged. Rebuilt and re-tested against
  the uniffi 0.33 Kotlin bindings with no binding-API changes needed.
- Android: dependency majors from Dependabot (#55, #57) with no behavior change: Compose BOM
  2024.10.01 → 2026.11.01, OkHttp 4.12.0 → 5.5.1, Navigation Compose 2.10.2, Coroutines 1.11.0,
  CameraX 1.7.0, WorkManager 2.12.0, androidx.browser 1.10.0, Fragment 1.9.1, WebRTC 1.3.10, ZXing 3.5.4.
  `compileSdk` is now 37.1 (required by Compose 1.13 and OkHttp 5); `targetSdk` stays 36.
  `play-services-nearby` stays at 19.3.0 until the Kotlin 2.4 plugin lands. Compose now reports
  deprecations for `rememberModalBottomSheetState`, state-less `BasicTextField`,
  `PasswordVisualTransformation` and `rememberTransformableState`; migrating them is a follow-up.

- Rust dependency majors (core + desktop): rand 0.8 → 0.10, sha2 0.10 → 0.11 (with hkdf 0.13 and
  hmac 0.13, which it requires), uniffi 0.31 → 0.33, windows-sys 0.59 → 0.61, plus the minor/patch
  lockfile group. Behavior-preserving: new known-answer tests pin SHA-256 / HKDF / HMAC vectors and
  the bytes of seed-derived identity and TreeKEM node keys, captured from the pre-migration tree.
  Every key, nonce and token still comes from the OS CSPRNG (`SysRng` on rand 0.10, `OsRng` on
  `rand_core` 0.6 in `haven-p2p`, which ML-KEM / X25519 pin). Generated Swift/Kotlin FFI bindings
  keep the same public API.

### Fixed
- Code-scanning cleanups with no product change: the browser-client dev server no longer returns error
  details to the page, and the push-worker tests match hosts by parsed hostname.
- The release build no longer attaches the Linux bundler's own tools (three `linuxdeploy*.AppImage`
  files, as v2.2.5 did) to a GitHub Release next to the real installers.

## 2.2.7 (2026-12-01, Android only)

### Fixed
- Android: comments keep the space after the author's name ("Maya Quinn: …", not "Maya Quinn:…").
- **Android: Haven's pentagon no longer turns into an X.** The notification icon had dropped the
  outline. All Android icons are now drawn from the iPhone icon's own geometry: the launcher icons
  match its size and proportions, and themed icons have a Haven pentagon of their own.

## 2.2.6 (2026-11-30, App Store only)

### Changed
- 2.2.6 on the App Store carries new screenshots and the new sample photos in the offline demo. The app
  itself works the same as 2.2.5. Built on a Mac (build 689): Xcode Cloud canceled the run, and
  starting one by API answered 500.

## 2.2.5 (2026-11-28)

### Fixed (relay and media loading)
- **Videos with a piece missing from a relay are sent again.** A relay in the field held 54 of 368
  large items with a chunk gone, and nothing would ever repair them: a record that an upload had
  happened was never looked at again, and the completeness check looked only at the first and last
  chunk, taking a missing first one to mean the item was not chunked. Every chunk is now checked,
  and each app (iPhone, iPad, Mac, Android, desktop) goes back over the large media it posted, a few
  items every couple of minutes and each about weekly. A partial copy is sent again whole. An item
  gone altogether is left alone, so a relay owner's storage limits still hold. The device that
  posted it must still have it.
- Friends' pictures (or their chosen emoji) show in a browser and on desktop: on posts, comments,
  story rings, conversations and the new-message list. Only your own picture was ever drawn, and
  the first feed was drawn before contacts had loaded.
- **iPhone, iPad and Mac: sending a linked browser its access no longer stalls for good.** Once a
  history or key transfer paused for two minutes, or Haven was restarted, the regular check only
  started a loop that does nothing unless something is already being sent, and skipped the step
  that sends. The transfer then sat unfinished with Haven open (seen at 70 of 4,558 keys), and the
  browser's older photos and videos never loaded. Android, Windows and Linux were not affected.
- **A browser you have just linked no longer waits behind your older ones for its keys.** iPhone,
  iPad, Mac and Android answered one browser at a time, in the order of their IDs, and the first
  could take every turn. The one that asked most recently now goes first, and they take turns, a
  batch each.
- **iPhone, iPad, Mac and Android: sending history no longer holds back a linked browser's keys.**
  Keys went only in the time a pass of history left over, and one that ran long left none. On
  iPhone, iPad and Mac they now run on a loop of their own; Android sends them first.
- **iPhone, iPad and Mac: sending a linked browser its keys no longer crashes Haven.** Where the end
  of a file did not give its key, the whole file, however large, was read into memory and copied
  again on its way to the engine, four at a time, until an allocation failed and the app aborted
  (from a crash report on 2.2.4). Nothing over 32 MB is read whole now (128 MB on Windows and
  Linux; Android already had a limit). A larger file whose key is not at its end gets none.
- **Haven in a browser loads what you are looking at first.** Every item the page mentioned began
  downloading at once, and a background pass started everything you had ever scrolled past again,
  each time new keys arrived, so what was on screen waited behind all of it. Now six download at a
  time, the latest asked for first, one you have scrolled away from is dropped, and there is no
  background pass in a browser.
- **Conversations in a linked browser show both sides.** History arrives a page per circle in turn,
  and a conversation is a circle, but a browser stopped after six pages until the feed was scrolled
  to its end. Circles later in line got nothing, so a conversation showed only what the browser could
  open by itself: mostly the reader's own messages. The first stretch now reaches every circle.
- **Saved stories no longer wait for every other key.** Their keys were last in line, behind those
  of every post and message. They are sent next, on a transfer already under way too.
- **A linked browser or device receives your friends' side of the history.** History sent to your
  own devices was signed with the sending device's key. A device's signature only vouches for its
  own account's words, so every message a friend wrote was dropped on arrival. It is now signed with
  the account key, which only a device holding it has; what each device accepts is unchanged.
- **Haven in a browser no longer leaves media behind a Download button or a stuck small picture.**
  When a tab's cache filled, whatever it dropped came back only if you pressed Download; it now loads
  again when you look at it. A tile still waiting after 45 seconds stopped checking for good, so
  media that arrived later never appeared. Only video too large to play in a browser (over 64 MB)
  still waits to be saved. Tiles far from the window are no longer checked every second.
- **Re-optimize covers your saved stories** (iPhone, iPad, Mac, Android; photos only on Windows
  and Linux). Every story was skipped because stories expire, but a saved one does not, so it stayed
  at whatever size it was first stored at for every device that plays it. Once its 24 hours are up,
  your saved copy is updated and your other devices take it. Video posters are added too.
- **One tap re-optimizes everything.** It stopped after 25 items, so a large library took many
  runs. It now works through them all, re-sharing after every 25 so that stopping keeps what is
  done. On iPhone and Android the screen stays on and it waits while the phone is hot. On iPhone, an
  export interrupted by leaving the app is tried again, not set aside for good. On Android,
  leaving Settings no longer ends the run.
- **Friends see a video post once they can play it.** Sharing told everyone at once, long before the
  video had arrived anywhere they could play it from. A video post now waits until a relay they can
  read has the video, and no sync or backfill from that device hands it over early. You see it at
  once, with how far the upload has come, on every app. Known gaps: another device of yours that
  received the post can still pass it on early when it syncs, and an edit, comment or reaction of
  yours on a waiting post goes out at once.
- **A friend nearby can get a video straight from your phone while it uploads** (iPhone and iPad and
  Mac between themselves; Android between Android phones, which until now carried no media nearby).
  Seen with two iPhones side by side and no upload speed. The nearby search stopped after about 12
  seconds, a friend was told to wait for the relay, a phone warm from compressing refused, the
  transfer ran at 256 KB/s, and each piece also waited on an internet send. The video is sent first
  and then the post. Calls, heat and Low Power Mode still pause it, and Haven must be open on both.
  No new permission. Not yet confirmed between two physical phones. The two kinds of phone cannot
  reach each other this way.
- Preparing a video shows how far along it is on every app, and says when a result still too large
  is being compressed again.
- Haven in a browser shows a spinner while it starts, instead of an empty window.
- **The Circle feed no longer jumps.** Each change rebuilt every post and put you back where you
  had been when the rebuild began, so anything you scrolled meanwhile was undone, and pictures
  loading back in moved the page again. Unchanged posts now keep their cards, and the post you are
  looking at stays where it is (browser and desktop). A photo or video that finishes loading also
  keeps its height while it appears, where the post collapsed for a moment and sprang back.
  The page also puts you back at once now: the feed scrolls smoothly, so its own correction after a
  redraw played as a long scroll from higher up, longest when you were deep in old posts.
- **A mark on a small picture says whether the full one is coming.** In a browser a spinner in its
  corner means it is loading; a warning means it did not load, and a key means it is waiting for
  its key from another device. Tap either to try again.
- A saved story that is only a video shows a frame of it on your profile, not a blank icon (browser
  and desktop).
- A linked browser that had paused at the end of its history now notices when a device sends the
  history again, and reads it.
- Haven in a browser: the full-window viewer's close button is no longer hidden under the top bar,
  a **Sign out** button is in the top bar on every tab, and swiping a carousel stops the video on
  the slide you left (autoplay always took a post's first video, so two could be heard at once;
  desktop too).
- Windows and Linux: a linked browser or device is now sent the keys to your saved stories. Only
  media that posts and comments still name was listed, so an expired story you had kept never
  opened there. iPhone, Mac and Android already included them.
- Haven in a browser no longer downloads a whole mailbox, one entry at a time, when it reaches a
  relay more than ten minutes after linking, or after "Load from relays instead". It reads the
  newest stretch of each mailbox, and older entries when you scroll to the end.
- **A relay's storage limits no longer leave half a video.** The age and size limits worked file by
  file, and a video is a manifest plus chunk files, the first chunks the oldest: a limit could delete
  one chunk and keep the rest, leaving a video no one could load that its uploader still counted as
  stored. A video now expires or is evicted whole. Relays need this update; chunks already deleted
  are not restored.
- **Opening media keeps it.** Only uploads and existence checks restarted the age limit's clock, so a
  photo viewed every day still expired 30 days after it was last checked. A read restarts it too, at
  most once a day, so the stamp says nothing finer than the day (the relay still writes no logs).
- **A browser asks less for what is missing.** Asking again for media still on screen, added in web
  client 2.2.4-1, repeated about every 12 seconds without limit. It now waits 10 s, then doubles up
  to half an hour.

### Changed
- **Haven in a browser has a new address: `wemiller.com/apps/haven/app/`.** The old one forwards
  there. A browser linked at the old address has to be linked again. The new address shares its
  origin with the rest of that site (DECISIONS D24).

### Fixed
- **Haven in a browser: videos and voice notes play.** The page was handed them as `data:` links,
  which its security policy refuses for video and sound. They are now `blob:` links.
- **Songs on posts and stories play in a browser.** The page looks up the 30-second preview in
  Apple's public iTunes Search API, as the desktop app does, and its policy allows Apple's preview
  address. A browser stays quiet until you turn sound on with the speaker.
- **Your contacts sync between all your own devices**: iPhone, iPad, Mac, Android, desktop and
  browser. Each app spelled a synced contact its own way and could not read the others', so a
  friend added on one was missing on another (in a browser they showed with no name or picture),
  and each sync then marked the unread ones removed. All of them now follow one set of rules in the
  shared core, which reads every old spelling and writes a record that apps not yet updated can
  read too. A record from an older app no longer erases your nickname for someone or their picture,
  and an iPhone can still change or clear a nickname. The web client has had its half since
  2.2.4-1; the phone and desktop apps get theirs with their next release.
- **The profile tab loads its media.** Every post and story there was requested from your first
  circle's relays; each now uses its own. A story or photo still on screen is asked for again, so a
  kept story no longer gets only one try.
- **Carousels keep their place and stories swipe.** The profile tab no longer redraws on every sync.
  Stories swipe with a trackpad or a mouse; with only your own on show, a swipe moves one story.
  Carousels have previous and next buttons.
- A video or story that finishes loading keeps its framing, autoplay and sound button, and shows
  its poster while it loads. A story's timer starts when its picture is there.

- On a web site, each build's files now live in a folder of their own (`r/<id>/`), so a host that
  caches scripts for a long time cannot serve a stale or half-updated page.

### Added
- **A full-window viewer.** Click a photo, or any tile of a large grid, and swipe, scroll or use the
  arrow keys through the post.
- **Browsers load small first.** The thumbnail shows as soon as a post is on screen; the full photo
  or video is fetched only if you stay on it.
- Tests: the browser end to end is now a Soren suite (`web-client-browser`) in the release gate, with
  checks for each of the above in a real browser. CI also runs it in WebKit through the media
  checks.

### Changed
- Release tooling: `Scripts/asc-autosubmit.mjs --build-number N` submits builds that were archived
  and uploaded from a Mac, for when Xcode Cloud can't build a release (docs/RELEASING.md).

## 2.2.4 (2026-11-26)

### Added
- **An Android phone can send your history and your older photos and videos to a linked browser**,
  as the iPhone, Mac and desktop apps do. If your only other device is an Android phone, a linked
  browser now gets recent history from it, and once, a small key for each older photo and video,
  so they load from the relay. A new iPhone can take its history from an Android phone too. Only
  the phone that holds your account key sends. While it sends, a banner shows the progress, the
  screen stays on, and you can cancel. (DECISIONS D26 and D27; strings in nine languages.)
- **Tests: a round trip on an Android emulator with the real engine**: a linked device without
  the account key reads the history pages and opens old media.

### Fixed
- **One relay that doesn't answer no longer stops a linked browser getting the keys to your other
  older photos and videos.** What that relay might hold is set aside and asked about again, and
  everything else is sent. After three days without an answer those are counted as unavailable.
  (iPhone, Mac, Windows, Linux and Android.)
- **iPhone: the screen no longer stays on while Haven keeps retrying a relay that is away.** Only
  keys that were actually sent count as a transfer in progress.
- **Windows, Linux, iPhone and Mac: an offline relay is no longer read as not having a photo.**
  When a relay had no web address in use and couldn't be reached directly, its older photos and
  videos could be written off for good. Haven now waits for it to answer.
- **CI: the desktop workflow's Flatpak build works again** when Flathub has a newer runtime than
  the build image. It now takes the same step the release build already did.
- **Microsoft Store tooling:** the command-line submit now sends the Windows release notes, not the
  App Store's. A new submission is created with no body, which is what the Store accepts today.

## 2.2.3 (2026-11-25)

### Added
- **A linked browser can open older photos and videos.** After linking, your iPhone, Mac or
  desktop app sends the browser a small key for each older item, once. Only that browser can read
  the keys. Nothing is uploaded again, and the browser then loads photos from the relay as you
  scroll, with your other device off. A browser you already linked asks on its own. (DECISIONS D27.)
- **Relays can send just the end of a file** (`Range: bytes=-N`), so preparing those keys downloads
  far less. Older relays still work, with more data used on the sending device.

### Fixed
- **Tests: the iPhone's half of the per-item keys runs end to end in the app's own test host**,
  against an in-process relay that serves ranges: a whole blob and a two-chunk one, opened by a
  linked device that holds no account key.
- **Tests: a stalled page load in the Safari-engine test browser is asked for again.** On macOS it
  sometimes never sends one of a page's requests, with any web server. That
  includes loads the page starts itself, and the scroll check now scrolls to the post it means.
- **CI: the website deploys again.** Publishing now runs after the upload as its own job; in one
  job GitHub could not yet find the file it had just been given.
- **Tests: the cross-device suite rebuilds a half-deleted build cache.** The system's `/tmp`
  cleanup removed files and left folders, so Xcode thought a package was present and the suite
  stopped before its first step.
- **A linked browser (and any newly linked device) can open friends' photos and videos from the relay.** A photo is encrypted with its sender's circle key, but opening it only ever tried your own account's keys. A device linked after the photo was sent has no other way in, so it opened none of a friend's media, even media sent under a key it had just been given. Every key the device holds is now tried. Haven deletes keys older than the last four per sender, so media from before that (about a month or more) still cannot be opened this way.
- **In the browser, a photo that missed once is asked for again.** For posts more than a week old, the background retry skipped full photos and videos, so each got a single attempt as it scrolled into view. If the relay's address or a key had not arrived yet, it never loaded. It is now retried with growing pauses, and at once when new keys arrive.
- **Tests: the relay "stop hosting" tests no longer pick a port another program is already serving on.** A full QA run failed once because of it.
- **iPhone: "Sending history to your new device" goes away once the sending is done.** The banner stayed, the screen was kept on and Haven kept checking until the new device said it had read everything. A browser reads a little at a time as you scroll back, so that could be weeks. A finished send now stops all three; anything asked for later is still sent.

- **Release builds: the Linux Flatpak bundle builds again when Flathub has a newer runtime than the build image.** Updating the image's GNOME runtime failed with "Invalid cross-device link", which held back the whole GitHub Release for 2.2.2. The build now copies the image's Flatpak installation into the container's writable layer first. A release rebuilt by hand from a branch also pins the Flatpak manifest to the release tag rather than the branch name.

## 2.2.2 (2026-11-22)

### Fixed

- **A shared video can no longer come out well over its size on Android.** Android asked its encoder for 2.4 Mbps and kept whatever came back; an encoder that overshoots (measured on the emulator's: 3.96 Mbps) produced clips two thirds larger than intended, and "Re-optimize media I already shared" then judged its own output as still too big. The app now measures the finished clip and encodes it again asking for less, up to two more times, the last at 720p, until it is under 2.65 Mbps overall, the same rule the Apple apps follow. The 720p step matters: the emulator's encoder wrote the same bytes whatever rate it was asked for, and only a smaller frame brought a 12 Mbps 1080p clip down (to 2.2 Mbps). Found by the on-device tests in the release gate. Tests: `VideoTranscodeTargetTest`, `MediaReoptimizeInstrumentedTest` (device), `anOvershootingEncodeIsAskedForProportionallyLess`, `anEncodeAtTheOverallCeilingReadsAtTarget`, `ourOwnEncoderOutputReadsAtTarget` (JVM).

- **Two activity rows written in the same millisecond shared an id (desktop, browser).** The app's own activity rows were named after the clock, so two written at once had the same id and timestamp and their order was arbitrary. Each row is now stamped strictly after the one before it. Test: `the_app_activity_log_is_persisted_bounded_and_reloaded`.

- **A test that could fail a release gate with nothing wrong (tests only).** A core keying test that needs a late commit to out-hash an earlier one tried 64 times against one fixed commit, which fails about one run in 65 when that commit's hash is high; it now builds a new fleet and tries again.
- **A browser finds its relay again after the relay's address changes.** A relay behind a free
  tunnel gets a new hostname every time it restarts. Apps ask the relay's node where it went; a
  browser had no way to, because HTTPS to the old hostname was the only thing it could do with
  a relay, so it sat on stale posts with every request failing until another device happened to
  tell it. It now asks the relay's node directly (found by its id, reached through a public
  rendezvous relay) and adopts the address the relay states for itself. It also stopped insisting
  on the circle's own relay as the way to reach its account's other devices when that relay is
  the thing that is down.
- **A shared video can no longer come out many times the size it should be (Apple).** The
  encoder was given a bitrate to aim for and nothing held it to it: on six seconds of busy 4K HDR
  it produced 9.9 Mbps against its target. The result is now measured, and a file over the limit
  is encoded again with the aim lowered by as much as it overshot, at 720p if it has to be.
- **HDR video is tone-mapped to SDR before it is shared.** An iPhone records HDR by default, and
  those values went into 8-bit H.264 with no colour information, which plays washed out or
  blown out on Android and in a browser. Apple now converts every frame to Rec. 709 and labels
  the file; Android asks its decoder to do the same (Android 12 and later) and labels the file.
- **Browser client: cover art on a post's song shows.** The page's content policy allowed images
  only from the page itself, so every song's artwork was refused. Artwork is now allowed from the
  one image host the song catalogue serves it from, as the apps already load it. Nothing else
  changes: no referrer is sent, and scripts, frames and other image hosts stay refused.

### Changed
- **Shared video is smaller: 1080p SDR H.264 at 2.4 Mbps, down from 4.5.** The longest video
  allowed (15 minutes) is now under 300 MB with its sound, where it was about 520 MB, and a few
  seconds is a megabyte or two. Same on Apple, Android and desktop. Videos shared at the old rate
  now count as above target for "Re-optimize media I already shared", so they can be shrunk from
  the phone.
- **A linked browser no longer downloads the whole relay mailbox to draw a feed.** A mailbox is a
  pile of sealed envelopes named by their hash: nothing in it says which is newest, and most of it
  is sealed under keys a device linked today never held. On a real account a new browser made
  more than ten thousand requests and pulled over 600 MB, in no order, and could open only its
  own account's posts. Now the browser leaves what is in the mailbox at linking where it is and
  asks the account's other devices for the history instead (the hand-off the Apple apps already
  use between phones): newest first, every circle in turn, friends' posts included, a few pages
  at a time and more when the reader reaches the end of the feed. Posts that arrive after
  linking still come from the mailbox as before. While no device has answered, the feed says it
  is waiting for the phone and offers to read the relays instead; with no answer for fifteen
  minutes it does that by itself. A desktop that holds the account key now answers the same
  request a phone does. Android does not serve it yet.
- **Keys handed over by another device no longer make a browser fetch every envelope twice.**

### Added
- **Relay: a mailbox can be listed newest arrival first (`GET /n/<prefix>`).** A mailbox entry is
  named by a hash, so a plain listing says nothing about what is recent. The new listing is the
  same keys, behind the same membership check, in the order they reached the relay. The order
  comes from the creation time the filesystem already keeps for each file: the relay stores
  nothing new and still writes no logs. A browser asks for it and reads the newest 150 entries
  of each circle at linking and 150 more each time the reader reaches the end of the feed, so
  recent posts show with no other device awake. Relays that predate it, or whose filesystem
  keeps no creation times, are listed the old way.
- **The browser client downloads media only when it comes on screen.** It used to prefetch a week
  of full-size media and every thumbnail as soon as it was linked, like an app with a disk. Now
  a picture, video or thumbnail is fetched when the post it belongs to is scrolled to. Posts
  themselves (text and who posted) still arrive as before, newest shown first, a page at a time.

### Fixed
- **QR codes were drawn the size of an icon.** In the desktop app (Linux, Windows) and the web
  client, every QR code (an invite, "link a device", and the code a browser shows to be linked)
  was drawn 16 pixels square, far too small for a camera. A style rule meant for icons, added in
  1.5.0, applied to them as well. They are now drawn 288 pixels wide, or 72% of a narrow screen.
  A unit test and the web smokes now fail on a code smaller than a camera can read. The iPhone,
  iPad, Mac and Android apps draw their codes differently and were not affected.
- **Scanning a device's code could fail, and then keep failing for minutes.** If the first attempt
  to reach the new device lost a race with it coming online, the app marked it unreachable and
  refused every retry and every re-scan without trying, for one to two minutes (longer on a
  phone). A scanned code now always gets a real attempt. Found when the same race failed a
  browser test in CI. The fix is in the shared core; installed apps get it with the next full
  release.
- **The browser client never showed its code in Safari.** A page served by a web site meets the
  account on public rendezvous relays, whose addresses are written with a trailing dot. Safari
  refuses a secure connection to such a name, so the page reached no relay and stayed on
  "could not reach the relay". The page now uses the same servers by their plain names. The
  site smoke now also runs in WebKit and fails if the page asks for a dotted host.
- **In Safari, scanning the browser's code never raised the approval on the phone.** The page
  showed its code, the phone answered it, and the page then had to reach the phone through the
  phone's own relay address, which it learns from the network and which also ends in a dot. Every
  connection the page opens now has the dot removed, wherever the address came from. CI runs the
  whole link in WebKit through the public relays.
- **Receiving a picture or video crashed the browser client.** Storing received media asked for a
  process id, which a browser does not have; the request stops the page's whole engine, so no
  media appeared and nothing else loaded afterwards either. The browser now names those files
  without one. The site smoke now sends pictures each way and checks the page draws them.
- **A browser removed from the account stayed broken.** After "remove" on another device the page
  kept showing what it had, loaded nothing new, and gave no reason; only clearing the site's
  data got it back. The device doing the removing now sends the removed device the roster that
  no longer lists it (desktop, iPhone, iPad, Mac, Android), and a linked browser that sees its
  account's roster without itself erases everything, says it was removed, and shows its link
  screen again. The page half is live with the web client; a phone or computer sends the notice
  from the next full release on.
- **Profile pictures set on a phone did not show on the desktop app or in a browser.** Phones
  store a picture as bare base64 and the desktop interface used it as an image address, which a
  browser reads as a path. The picture never appeared (nor the emoji behind it), and a page in a
  browser asked its site for a 40,000-character address, once per picture per redraw. Pictures
  are now shown as images whichever way they were stored.
- **A linked browser flooded the network with failing requests.** The browser had no dial
  backoff, so every sync pass re-dialed every unreachable device of every contact, each costing
  an address lookup. One failed dial now holds that peer back for a minute, doubling to fifteen.
- **A removed browser that missed the notice never found out.** A browser that every relay has
  refused its own account for three minutes, with nothing accepted in between, now concludes
  it was removed, erases itself and shows its link screen.
- **Catching up from a relay took the better part of an hour.** The desktop app and the browser
  fetched a relay's mailbox one entry at a time, at most 48 per circle per pass, one pass every
  30 seconds. Entries are now fetched eight at a time, and passes follow one another while a
  backlog remains.
- **A newly linked device showed only its own account's posts.** Everyone else's posts are sealed
  by their devices to the devices they know of, so a new device (a browser most visibly) waited
  for each contact's app to come online and re-seal for it, and got nothing from a contact whose
  app stayed closed. The devices already on the account now hand a new device the keys they
  hold: it asks on start and every five minutes, and the device that approved it sends them at
  once. Only between authorized devices of the same account; a removed device gets nothing.

### Changed
- **A linked browser now reads everything its account reads.** Each circle used to have to allow
  browsers first (its admins, or every member), and each conversation needed the other person's
  yes, so in practice a linked browser stayed empty. That rule is removed: approving the browser
  on your phone is the only approval, and the "Web browsers" switches are gone from circle and
  conversation settings. The cost: a page whose code was tampered with could read all of your
  circles, not only ones that had agreed, until you remove that browser. Posts sealed by an app
  from before this change still follow the old rule.
- **A fix to the browser client alone no longer needs a full release.** A `web-vX.Y.Z-N` tag builds
  and browser-tests the client and publishes it by itself; the project site serves the newest of
  the full and web-only releases. Installers, store apps and the "latest" release are untouched.

## 2.2.1 (2026-11-20)

### Added
- **Haven in a browser, from a web site.** The web client can now be served by an ordinary web site as well as by a circle's relay. Open the page, scan the code it shows with Haven on your phone, approve the browser there, and it carries on with your circle's relay by itself. The project's site serves it at `/app/` on its own address, which serves nothing else (a switch its owner holds; on as of this release); anyone can host the same files (`haven-web-site.tar.gz` on each Release), and `Scripts/verify-web-site.mjs` checks a site against a Release.
  - The page starts out knowing no relay, so it meets your phone on a rendezvous relay (the public ones the apps already fall back to, or ones the site names), then learns your relays from your account.
  - It says on the link screen that it comes from a web site and that you are trusting that site. The circle's "Web browsers" switch, off by default, still decides whether any browser can read a circle.
  - It needs the circle's relay to be on `https` and on this version or later.
- **Relay: answers can be read by a page from another origin.** This is what lets a page from a web site, or from another relay, use a relay's mailbox. It grants nothing: every request is still authorized by a member's signature, and there is no cookie or session for a browser to lend a page. Regression test added.

### Fixed
- **An Android phone being linked asked only once.** Its request to join went out a single time, so a lost request left it waiting until the person scanned again. It now keeps asking every 20 seconds for as long as the link code is valid, as the other apps do.
- **Linking a device could hang on "Linking…" for good (all platforms).** When you approve a new device, your device sends it one message that completes the link. If that one message was lost (the new device reloading, either side changing network at that moment), the new device kept asking and was never answered, because the link code had already been used. Your device now sends the same answer again when the device you approved asks again, for the ten minutes the code would have lasted. Only that device gets it, and nothing new is signed. Found by the web client's CI run, where it stalled two runs in five; regression tests on the engine, iPhone/Mac and Android.
- **Relay: a good update could be marked bad for ever.** Before installing a signed update, the relay runs the new binary once to check it starts. A file that was only just written can be refused by the system for a moment as "busy", and the relay read that as "does not run on this machine" and never tried that version again. It now waits out a busy file within the same time limit. Found as an intermittent CI failure of the in-place update test; regression test added.

## 2.2.0 (2026-11-20)

**Haven in a web browser.** A member can link a web browser as one more device of their own account. The page is served by a
relay the circle's own members run, it reaches the network only through that relay, it never holds the account key, and each
circle decides whether browsers may read it (off until its members say yes). It is weaker than an app and says so: the relay
serves the page's code. `docs/WEB-PARITY.md` is the full account of what it does, what was tested, and what was not.
Web access is off unless the person running a relay turns it on. Notifications in a closed browser need the push worker to be
deployed with a Web Push key pair (`push/README.md`); until then that switch reads "not available right now".

**Fixes that reach every app** are listed first below: two Android call fixes (one a privacy fix), an iPhone/Mac fix for friends
added by taking their invite, a desktop screen-share fix, and call messages that now arrive in order.

### Fixed - A linked desktop could copy a private circle's photos to a friend's relay (found by the release gate; never shipped)
The new message that tells your own devices how to reach your relays (frame 37, added for the web client) made the receiving
desktop app or browser attach every one of those relays to every circle it held. A private circle then counted a friend's relay
as its own, and its photos and videos were mirrored there. They stay sealed (the relay cannot open them), but a relay that does
not serve a circle should hold nothing of it. The message now names the circles each relay serves and the receiver uses the
relay for those only. This was only ever in the unreleased web-client work; no released app did it. Regression tests:
`a_relay_interface_assigns_a_relay_only_to_the_circles_it_serves` (engine),
`testASiblingDeviceIsToldARelayServesOnlyTheCirclesThatUseIt` (Apple),
`a_sibling_device_is_told_a_relay_serves_only_the_circles_that_use_it` (Android), and the end-to-end check that caught it.

### Fixed - Sharing your screen a second time in a call could show nothing on the other side (all platforms)
A call message reaches the other person by more than one route, and the copy that goes through the relay can arrive many
seconds late. A late copy of an old "start sharing" or "stop sharing" negotiation was applied again, so a share that had ended
flickered back, and the next real share then arrived without its picture. Each app now applies a given offer or answer once and
ignores later copies of the same message. Only a message that passed its signature check is remembered, so a forged copy
cannot block the real one. No security impact. Found by the release gate (`screenshare … [again]`). Regression tests:
`a_late_copy_of_an_offer_or_answer_is_applied_once` (engine and Android), `testALateCopyOfAnOfferOrAnswerIsAppliedOnce` (Apple).

### Fixed - A camera or screen-share change could be undone by an older one arriving late (all platforms)
A call message can reach the other person by two routes at once, and the slower copy of "camera on" could arrive after the
"camera off" that followed it, leaving a picture where an avatar belonged (or the reverse). The camera-state message now says
when it was made, and a state older than the one already applied is ignored. Apps that predate this read the message exactly as
before. No security impact. Regression tests: `a_camera_state_frame_carries_its_order_and_old_readers_still_read_it`, and the
camera-state cases in the Android and Apple call tests.

### Fixed - In a call placed from the desktop app, later changes could fail to reach a phone (desktop; web client)
The phone apps put every call-signalling message on the relay as well as sending it directly, and read the relay while they are
in a call. The desktop engine only sent it directly. A call from the desktop app rang and connected, because the opening messages
got through, and then anything sent later could be lost on a phone that had stopped listening on the direct path: turning the
camera on, starting a screen share, hanging up (the call then ended only when the phone noticed the silence). Seen on iPhone;
Android kept listening and was not affected. The desktop engine now leaves call messages on the relay too. This lives in the
shared engine the web client introduced, so it ships with that. No security impact: the messages are sealed to each of the
recipient's devices exactly as before. Regression test: `a_call_frame_is_left_on_the_relays_live_lane_for_the_recipient`.

### Fixed - A friend you added by taking THEIR invite could be out of reach for minutes (iPhone, iPad, Mac)
When someone's hello arrives, the app answers with its recent posts. On Android that answer has always included where the
circle's relays are; on Apple devices it did not — a new friend learned the relays only from a broadcast repeated every ten
minutes on a phone. Approving a request hid this, because approval announces at once. Taking someone's invite did not: a friend
with no relay of their own then had nowhere to exchange anything with you, and their posts, replies and circle settings did not
arrive until the next announcement. The answer to a hello now carries the circle's live relays, addressed to that person. Found
by an iPhone taking the invite of an account with no relay: nothing arrived in seven minutes; with the fix the same exchange
completes in seconds. No security impact: the announcement is sealed under the circle's key exactly as before, and goes only to
a contact. Regression test: `testAnsweringAContactsHelloTellsThemWhereTheCirclesRelaysAre`.

### Fixed - A screen shared from the desktop app with the camera off showed as an avatar on phones (desktop)
The desktop app sends a shared screen in the camera's place and tells the others whether its camera is on. It announced "camera
off" when a call began and did not correct that when a screen share started, so iPhone and Android — which take the announcement
at its word — drew the avatar over the screen being shared. The app now announces that its video is live while it is sharing,
and goes back to the camera's state when the share stops. A screen can also be shared from a computer with no camera at all.
No security impact. Regression test: `call screen share: with the camera off, peers are told the video slot is live while sharing`.
### Added - The web client is tested with the iPhone app, in video and group calls, and with a Mac as its host (not shipped; `feat/web-client`)
Calls between browsers and the Android and iPhone apps now cover video and a three-way group call, in both call directions, and
pass; this was the first run of the iPhone's and Android's per-device call sealing. The Mac app was run as a web host for the
first time (as the isolated QA build) and passes the linking test; its "Web access" switch turns the page on and off at once.
Two Android call bugs found this way are fixed on `main` (above). One thing is open and recorded in `docs/WEB-PARITY.md`: an
iPhone that takes the invite of someone who has no relay of their own was not seen to finish connecting within several minutes.

### Fixed - After a video call, the next call could start with your camera already on (Android)
The Android app never reset the camera switch when a call ended. If you had your camera on when a call finished, your next call
started capturing and sending video from its first second — including a call you only answered — without you turning it on. Every
call now starts with the camera off, as it always has on iPhone, iPad, Mac and desktop. **Privacy impact:** video you had not
chosen to share could be sent to the people in your next call; only people you were in a call with could see it. Found by running
a browser-to-Android call test twice in a row. Regression test:
`a_call_that_ended_with_the_camera_on_leaves_the_next_call_starting_with_it_off`.
### Changed - In a browser, a very large video is saved to the computer instead of played (not shipped; `feat/web-client`)
A browser tab has no disk, and a relay cannot decrypt a video to stream it. So in the web client a video over 64 MB is no longer
pulled into the page on its own: it shows its size and a "Save to this computer" button, which fetches it once, decrypts it, puts
it in your downloads, and keeps nothing in the tab. Smaller media is unchanged, and so is every app.

### Added - Notifications in a browser while Haven is closed (not shipped; `feat/web-client`, and it needs the push worker deployed)
A linked browser can now be rung when something new arrives and no Haven tab is open. It is off by default, lives in Settings →
Privacy, and is offered only in a browser you chose to stay linked in. What the browser receives is a doorbell with nothing in it:
the notification says only that something is waiting, and the page fetches and decrypts the real thing from your circle's relay
when you open it. The browser's push service (Google, Mozilla, Apple or Microsoft) learns that your browser was rung and when,
not by whom or about what. A browser holds no account key, so it registers with its own device key and the credential your
account signed for it; nobody can file their own browser under your account (proved, `haven_web_push.spthy`). The same change
lets a post made in a browser wake other members' phones.
Revoking a browser from another device tells the push worker to drop it and to refuse it from then on; unlinking from the browser
itself stops it at once. **Known limit:** until the device you revoked it from has been online once afterwards, a revoked browser
can still be rung — it would learn that something happened, never what. Nothing changes for anyone until the push worker is deployed with a Web Push key pair
(`push/README.md`); until then the switch reads "not available right now".

### Changed - The web client's module is a quarter smaller (not shipped; `feat/web-client`)
The release build now runs `wasm-opt -Oz` on the WebAssembly module (10.9 MB to 8.3 MB; about 3.2 MB as served). CI requires the
tool and runs the browser smoke against the optimized module.

### Added - The web client is tested against the Android app, and in calls with it (not shipped; `feat/web-client`)
The browser-against-a-real-app test now also drives the Android app (over adb), and passes: linking by the browser's code, the web
mark, per-circle consent, posts each way. A new test places a call between a browser and the Android app in each direction, and the
browser call test now covers the camera, screen sharing, and a group call of three with a person added mid-call. The Android app's per-device call sealing ran for the first time
here and works. Test-only additions to the debug driver: `connect_link` on Android, and `web_access` without `allow` reads a
circle's standing without changing it (Apple and Android). The call test found the Android hang-up bug recorded above.

### Fixed - A call could hang itself up six seconds after a brief connection blip (Android)
When a call's connection went quiet, the Android app scheduled a check for six seconds later and, if the other person was still
listed in the call, dropped them — without looking at whether the connection had come back. So a blip that healed on its own could
still end the call six seconds later. The same leftover check could also end the NEXT call: if a call ended and you called the same
person back within six seconds, the new call was hung up when the old check fired. The check now applies only to the connection it
was scheduled for, and only if that connection is still down. iPhone, iPad and Mac already checked this; desktop has no such timer.
Found by placing a call from the Android app to a browser straight after one in the other direction. No security impact. Regression
test: `DisconnectGraceTest`. The app also now logs when it ends a call because the other side hung up.

### Fixed - A relay's Cloudflare tunnel could shut down seconds after it started (desktop relay host, `haven-relay`)
Haven starts `cloudflared` and reads its output to learn the tunnel's address. Once it had the address it stopped reading — and on
macOS and Linux a program whose output nobody is reading is killed the next time it writes a log line. So a tunnel could be
reported as up, with its address announced to the circle, and be gone a few seconds later; anything that then tried the address got
no answer. Both the free automatic tunnel and a custom-domain tunnel start this way. Seen on macOS while testing; Linux behaves the
same way with pipes; Windows does not kill the helper, so it was unaffected, and the Mac app starts its tunnel through different
code. Haven now keeps reading the helper's output for as long as it runs. No security impact. Regression test:
`the_helper_survives_logging_after_its_address_was_read`.

### Fixed - A relay's front-door proxy could drop an upload and report success (relay, in-app relay host)
When an upload's contents arrived in the same network segment as its request headers, the path proxy could not parse the request
(sealed data is not text), took it for a visit to its own status page, and answered "200 OK" without passing anything on. The
sender recorded the upload as done; the relay never stored it. Small uploads sent in one piece were the ones at risk, so this showed
as media that "uploaded" but could not be found later. The proxy now reads only the headers as text, forwards the contents
untouched, and refuses a request it cannot parse instead of answering it itself. No security impact: nothing was exposed.

### Fixed - Browsers could not open a WebSocket through a relay's front-door proxy (relay, in-app relay host)
The path proxy rewrote every request's `Connection` header to `close` on its way to the backend, including WebSocket upgrades, which
require `Connection: Upgrade`. The backend then answered without it and every browser refused the connection. Haven's own apps never
checked the header, and a Cloudflare tunnel in front rebuilds the handshake, so this only showed for a browser reaching a relay
directly or through a pass-through proxy (nginx, Caddy). Upgrades now keep the header; every other request is unchanged.

### Changed - The Flatpak builds on a supported GNOME runtime (Linux, SteamOS)
The Flatpak was built on the GNOME 47 runtime, which is end-of-life: it gets no security fixes (it carries the WebKitGTK that draws
Haven's window), and installing it crashed the 2.1.3 release build once. It now uses GNOME 51, the current runtime, which still
ships the WebKitGTK 4.1 the app needs. The manifest, both CI builder images and the install instructions moved together.

### Security - The relay's front-door proxy could be told to log requests (relay, in-app relay host)
**Severity: low. Relay operators: update; members: nothing to do.** The path proxy that fronts a relay's public address had a
diagnostic switch: if whoever runs the relay set the environment variable `HAVEN_PATH_PROXY_LOG`, it appended every request's time,
path and first bytes to a file. Nothing was logged unless the operator set it, no message content or key was ever in it (requests
carry only sealed data), and it was never documented or set by any Haven build or script. But a path names a circle's mailbox and a
time says when someone fetched, which is the metadata the relay promises not to keep, and that promise is to a circle's members, who
cannot see how their relay is run. The switch is removed; there is no longer any way to make a relay write a request log.
Also removed: a "send watchdog" status line that named the unresponsive peer's node id. On a relay run as a service that line lands
in the service journal, a dated record of a member's id. It now says only that a peer did not answer. A test in the proxy fails the
build if it ever reads the environment or touches the filesystem again.

### Fixed - A post from one of your own devices could go missing on another until relaunch (all platforms, core)
Each of an account's devices makes its own key for a circle and they settle on one once each has seen the other's. If a post from one
device reached another before that device's key announcement did (each message travels separately, so this order is ordinary), the
receiving device tried the key it already had, failed, discarded the post, and then ignored every later copy of it for as long as the
app stayed open. The post is now kept and opened as soon as the key arrives. No security impact: nothing was readable that should not
have been. Regression test: `s4_ffi_own_device_events_open_in_any_delivery_order`.

### Fixed - A call did not ring on a linked device that holds no account key (not shipped; `feat/web-client`)
A call's signalling was sealed to the account being called, so only a device holding that account's master key could open it. A
device linked the newer, safer way never receives that key: it got the call and could not read it, so it never rang. Callers now
seal a copy to each of the other person's devices. This is what makes calls work in a browser, and it also applies to phones,
tablets and computers linked without the master key. Changed in the desktop engine, the Apple app and the Android app; tested
between two browsers, compiled on Apple and Android. Also fixed in the desktop interface: two copies of the same call offer
arriving together, or an invite re-sent mid-setup, could break the connection's negotiation.

### Added - Web client (not shipped; `feat/web-client`)
Haven can run in a web browser. A circle's relay can serve the web client under `/app/`, and a member links the browser as one more
of their own devices with a secure link code from a device they already use; the browser never holds the account's master key and
can be removed like any device. It is the desktop app's interface and engine (the engine compiled to WebAssembly), laid out for
phones, tablets and desktops. Web access is **off by default** on every relay: `haven-relay --web-app <dir>`, or the Web access
switch in the desktop app's and the Mac app's relay settings (phones do not host it: their relays have no public front door).
Proven end to end in headless Chromium against a native device hosting the relay: linking, staying linked across a reload, posts
and pictures in both directions, everything stored in the browser encrypted, a shared-computer session wiped on leaving. Phones
and the Mac teach the account's other devices the relay address (frame 37) the same way the desktop does, so a browser can be
linked from any of them. A browser can also be linked the other way round: it shows a code, and a device that has the account
scans or is given it (desktop: Devices ▸ Add a device ▸ Scan its code; iPhone, iPad, Mac and Android: Link a device) — the
ticket it answers with enrolls only the device that code names. Pictures and videos can be dropped onto the page. Still missing:
video and group calls in a browser (a one-to-one audio call between two browsers is tested), and a store build that carries the
bundle.

**A circle decides whether browsers may read it.** Linking a browser does not let it read anything: a circle's keys reach a
browser only while that circle allows web devices. A circle with a creator follows its admins; an older circle or a direct
message needs every member to agree, and one person withdrawing closes it again. The switch is in each circle's settings and in
each conversation, on every platform, and a browser cannot flip it (it holds no account key). Turning it off stops anything new
reaching browsers; it does not take back what they were already shown. An app from before this change does not know the rule
and treats a browser like any other device until it is updated. Design, trust statement and progress: [`docs/WEB-PARITY.md`](docs/WEB-PARITY.md) and D21 in
[`docs/DECISIONS.md`](docs/DECISIONS.md).

## 2.1.3 (security release, 2026-11-19)

Security only: no feature or interface change since 2.1.2.

### Security - Circle keys now heal after a device compromise and protect past posts, as documented (all platforms, core)
**Severity: high. Update when you can; nothing else is asked of you.** Requires an attacker who has already taken a member device's secret
identity key. Not exploitable by a relay, a network observer or someone outside the circle. No exploitation is known.

*What was wrong.* The circle key tree (the "TreeKEM" layer, on since 1.0.7) is meant to give two guarantees: a stolen device key cannot
open posts made before the theft (forward secrecy), and the circle recovers by itself once the thief is locked out (post-compromise
security). As built, it gave neither against one kind of theft. Each device derived its key-tree secrets from its long-term identity seed and
rebuilt them from the circle's first key change every time. Someone who obtained that seed (malware on the device, a forensic copy of an
unlocked device, an unencrypted backup) and who could also collect the circle's encrypted traffic (for example from a relay) could work out
that circle's keys, past and future, for as long as the device stayed a member. Posts stayed end-to-end encrypted against relays and
everyone without such a seed throughout. Earlier wording in this project that claimed forward secrecy and post-compromise security for
circles was stronger than the code.

*What changed.* Key-tree secrets are now random, never derived from the identity seed. Each device keeps the tree state it needs and deletes
what it no longer needs, so older keys cannot be rebuilt later. Devices publish one-time key packages; new members are welcomed to those
instead of to their long-term key. Every member device, not only the one making a change, refreshes its own part of the tree. When two
devices change the tree at once, every device now settles on the same branch (admin changes first, then the longer branch, with a cap so
one member cannot push the circle around), and a post sealed on the losing branch is kept and opened once the reader catches up. A device
that missed its welcome asks again by itself.

*Migration.* Automatic and silent. A circle moves to the new tree in the background once every device of every member runs this release,
and every existing post, comment and attachment stays readable. Until then the circle keeps working exactly as before, on the old tree,
so the stronger guarantees start for a circle when its last device updates. Going back to an older build after a circle has moved is not
supported.

*What this cannot do.* It cannot protect, after the fact, traffic that was already recorded before a circle moved if a device seed from
that time is later stolen. If you believe a device was compromised, remove it from your devices (which revokes it) as before.

*Evidence.* The old and new designs are modelled in Tamarin ([`docs/formal`](docs/formal/PROTOCOL-SPEC.md)). The model of the old tree
falsifies forward secrecy; the model of the tree as now built verifies secrecy, removed-member lockout, healing after state theft and
forward secrecy (rows T1 to T9), and separate models cover competing branches and the device roster. These are symbolic proofs about
models, connected to the code by tests (fork agreement under load, lost posts, lost welcomes, state migration from every earlier format);
they are not a computational proof or an outside audit, and the spec lists the limits that remain. CI now re-proves every lemma when a model
changes (`.github/workflows/security-proofs.yml`, `docs/formal/verify.sh`) and runs the core tests when the core changes
(`.github/workflows/core-security-tests.yml`).

### Security - Posts and key commits are bound to the circle they were sealed for (all platforms, core)
A key commit and a post both name the circle they were made for, but the receiving engine filed them by the circle they *arrived* in and
never compared the two. Someone in two of your circles (or a relay) could copy a genuine commit and post from one circle's mailbox into the
other's, and a reader in both would see that post appear in the wrong circle. Nobody could read anything they were not already able to read —
this was a context/integrity gap, not a confidentiality one — and existing posts are unaffected. `receive_key_commit` and
`receive_epoch_event` now reject anything sealed for a different circle. Found by a new machine-checked protocol model
([`docs/formal`](docs/formal/PROTOCOL-SPEC.md), Tamarin): it falsifies circle binding for the old behaviour and proves it, together with
epoch-key secrecy, revocation, event confidentiality and sender authentication, for the fixed one. Regression test
`commit_and_event_replayed_into_another_circle_are_rejected`. No wire, storage or migration change.

## Shipped in 2.1.0 to 2.1.2 (entries not split by version at the time)

### Fixed - macOS: the palette Dock icons were hard-cornered squares
The palette icon art is a full-bleed 1024 px square. On macOS it was set as the Dock icon as-is, so every colour except the default showed as a
square with no rounded corners and no margin. `NSImage.macIconStyled()` now draws it into the standard macOS icon shape (824 pt rounded tile,
~22.4 % corner radius, centred in the canvas, soft system shadow) before `applicationIconImage` is set. iOS alternate icons are unchanged
(iOS masks them itself).

The palette's Dock icon was also only applied when a palette was *picked*, never on launch (despite `docs/PALETTES.md`), so every relaunch fell back to the
default icon. `PaletteStore` now applies the stored palette's icon when it is created on macOS.

### Added - Posting to several circles: editing one copy edits them all, and a Select all button (all platforms)
A post sent to several circles at once is N independent posts, so editing one used to change only the circle you were viewing. The author's
device now remembers which circles got the same post (a LOCAL index — no wire or core change, so shipped clients simply receive ordinary
per-circle edits) and an edit of any copy is applied automatically to every circle that has one, with each circle's own target and any
newly added attachment sealed for the whole set. Copies get distinct timestamps so two can never collide on the same event id. Posts made
before this change are not linked and edit as before; unsending stays per-circle. The circle picker (long-press / right-click Post) gets a
**Select all** button that becomes **Unselect all** once everything is picked, localized in every language each platform ships (Apple and
Android: de, es, fr, it, ja, ko, pt-BR, zh-Hans; desktop: ja, de, es, ko, pt-BR, it). New `PostGroups` (Apple), `MultiPostGroups`
(Android), `postgroups` (desktop) with tests.

### Added - Microsoft Store release through the msstore CLI
`Scripts/ms-store-cli.mjs` (+ the `ms-store-submit` composite action) submits the MSIX bundle and the nine-language listing in one
submission with Microsoft's own `msstore` CLI — the replacement for the Ingestion-API lane that the Store's packaged-app backend broke in
2026-08. Runs on Linux (the CLI's `submission update` takes the whole ~55 KB submission as one argument, over Windows' 32,767-char
limit; it needs libsecret + a keyring there), never patches titles (the Store only accepts reserved names) and sets a missing PriceId to
Free. `ms-store.yml` gained `mode` (submit | draft | dry-run); `release.yml`'s `msix-submit` uses it when `MSSTORE_PUBLISH` is "true".
Verified against the real Store as a draft: package uploaded, nine listings updated.

### Fixed - Android: an idle poll no longer re-downloads a 57,000-key mailbox listing
A relay keeps every envelope for 30 days, so one circle can list ~57,000 keys, and Android downloaded, parsed, sorted and
set-tested that whole list on EVERY poll (and a pass that stalled marked nothing, so the next poll started over — the "stuck at
9,325"). The main poll now asks the relay's HTTP interface first and echoes the last list digest, so an unchanged mailbox is a
bodiless 204 (iOS and desktop already did this); the digest is committed only after a pass fully drained the listing and its
seen-marks were flushed, so it can never hide a key still owed a GET. Unseen keys are picked before sorting, one pass fetches
at most 200 (control-plane first) and a capped pass that moved something is followed by another at once. Wire-compatible: a relay
that does not speak the digest header behaves as before.

### Fixed - push worker no longer flooded with events it cannot inline (all platforms)
Re-sealed and hybrid-signed envelopes are 9-88 KB; the worker inlines an event only under ~3,900 characters and logged every other
one as "ev dropped" — yet Android (and desktop, and some Apple paths) still uploaded each one, one `/notify` per envelope, several
a second during a catch-up. A shared size guard now sends the event only when it can be inlined (`PushPolicy`, `PushManager`,
desktop `push_wake`), own-device self-sync pushes are rate-bounded on Android, and the per-pass self-sync fan-out is capped at 3
everywhere. A woken device still pulls the rest from its mailbox. `PushPolicyTest`.

### Fixed - Android: an incoming 1:1 call shows the CALLER's name (lock screen, notification, Android Auto)
The invite carries the thread title as the sender sees it — for a 1:1 that is the callee's own name — and Android used it as the
caller's name, so the car and the ring showed your own name. A call with two people now rings with the caller's contact name
(Apple parity); only a real group keeps its title. Verified on the Desktop Head Unit.

### Fixed - Android outgoing call screen: stays up, status visible, tone stops, phone icon
When the iPhone's VoIP ring negotiated media early, the caller code cleared its dialing state before the callee answered, so the call screen
vanished ~1 s after dialing and the ringback kept playing with nothing to stop it. Dialing now holds until the ACCEPT (the ICE state seen
meanwhile is applied at answer). The Calling… / Connecting… / Connected + timer pill was drawn under the full-screen tile; it is now on top. Every
end path (`teardown`) stops the ringback and a 60 s failsafe covers the rest. The conversation header's call button is a phone, not a camera
(a Haven call starts as audio; video is a control inside it). `CallManagerMeshTest` now asserts early media does not dismiss dialing.

### Fixed - Android outgoing calls: rings the iPhone, dial tone, status, and a dial timeout
Android never called the push worker's `/call`, so an Android→iPhone call only rang an iPhone that was already foreground and polling; it now
seals {caller name, id} to each callee and sends the VoIP push (Apple `pushCallInvite` parity). The caller now hears a ringback tone until the
call connects, sees **Calling… → Connecting… → Connected** (then the running time), and an unanswered call hangs up after 45 s instead of
dialing forever. Also: the FCM wake now starts the foreground service and the call stack immediately for a ring (the push-woken process had no
call router, so invites were consumed and dropped), and passing `CallRuntime` ahead of the mailbox poll makes lock-screen answers beat the
caller's give-up. New: `CallTones`, `CallStatusPill`, `HavenNet.pushCallInvite`, strings in 9 locales, `CallTonesTest`.

### Added - Android: optional FCM wake-up (content-free) via the push worker
Opt-in doorbell for phones where Android kills Haven in the background (Settings ▸ Connection ▸ "Push wake-up (Google)",
default off). The Cloudflare push worker now accepts `platform:"android"` registrations (signed over `fcm-v1:<token>`) and
sends a data-only high-priority `{w:1}` / `{w:1,c:1}` from `/notify` and `/call`; the app pulls and decrypts the real message from
its relay, so Google sees only timing + the push token (same as APNs). Firebase is `firebase-messaging` only, initialised
from BuildConfig values (no google-services plugin/json), never auto-inits, no-ops without Play services or without the
owner's Firebase values, and `ConnectionService` stays the fallback. Strings in all 9 locales. 6 new worker tests, `FcmPolicyTest`.
Owner setup in `push/README.md`; nothing is deployed until the owner sets `FCM_SERVICE_ACCOUNT` and the build values.

### Fixed - Android: "Stay connected" no longer expires after hours (iPhone→Android DMs and calls while backgrounded)
Android has no push, so inbound DMs/calls only arrive while the process is alive. On Android 15 the idle service was typed
`dataSync`, which has a ~6 h/day budget; once spent the service stopped and a low-RAM phone (Nokia 6.1, ~80 MB free) killed
the cached process, so iPhone→Android DMs waited on the relay until the app was reopened. From Android 14 the idle service
is now typed `remoteMessaging` (no time budget). Calls/screen-share keep mic/projection-only types as before; Android 13 and
below keep `dataSync`. New manifest permission `FOREGROUND_SERVICE_REMOTE_MESSAGING`; Play Console's foreground-service
declaration for this type is already approved. `ForegroundTypesTest` covers the new matrix.

### Changed - Android voice: verified against Google's 2026 docs; Gemini app trusted for voice calls; car notification polish
Researched what Google documents for Gemini / Assistant (docs/ASSISTANT.md, with sources): App Actions are still
supported but need **Google review and approval** in Play Console (the old note saying there was no separate step was
wrong), user invocation is en-US only, Gemini is named only on the cars page, and AppFunctions (the Gemini-native
route) is Android 16+, alpha and in private preview, so it is not shipped. The Gemini app package is now an accepted
launcher for "call X on Haven" and each assistant call launch logs its referrer package (`adb logcat -s HavenAssistant`).
Android Auto message notifications: the contact's picture is the conversation image, the group flag is set after the
title, and every reply / mark-read PendingIntent is distinct per conversation through its Intent data (a request-code
xor could collide and retarget another thread's reply). Tests: `CarMessagingTest`, `AssistantCallRouteTest`.
### Fixed - Android: a call placed from a cold, UI-less process no longer crashes (car, voice, Telecom)
- Found on the Desktop Head Unit: the car app can start Haven in a process nothing else started, where
  `RootScreen` never ran `CallManager.init`, so the first call from the car crashed the process
  (`UninitializedPropertyAccessException: appContext`). A shared idempotent `CallRuntime` now brings the engine,
  the network node and the call stack up (off the main thread, never throwing) and every entry that can place a
  call without the UI uses it: the car app's call tap, the Assistant "call X on Haven" route and the Telecom
  service. `CallManager` also ignores (and logs) an entry that arrives before `init` instead of crashing. If it
  cannot come up (no account yet) the car shows "Open Haven on your phone to place calls." (9 locales). Normal
  app startup is unchanged. Tests: `CallRuntimeTest` (boot order, idempotence, graceful failure, source guards).

### Changed - Haven-branded Android notification, car and Telecom icons
Production notifications used stock framework glyphs (`sym_call_incoming`, `ic_dialog_email`,
`stat_sys_data_bluetooth`, `ic_menu_send`/`ic_menu_view`). They now use the Haven constellation mark as monochrome
(white-on-transparent) vectors - `ic_stat_haven` (messages, posts, the connection service) and `ic_stat_haven_call`
(a handset with the Haven cluster) - tinted by the user's palette (`NotificationBrand.accent()` = the tint stop;
Neutral stays grey). Reply / mark-read actions got brand-style glyphs, the Telecom PhoneAccount carries the mark
and the accent, and the testing-track-only car-app icons (entry + tab icons) follow the same style. New
`NotificationBrand` + `NotificationBrandTest` (source scans: no `android.R.drawable.*` left, white-only vectors).

### Fixed - Android Auto never read DMs that arrived late
`notifyInbound` skipped any message sent more than 10 minutes before it was processed, so a DM that landed late (fresh
install, offline stretch) never got a notification and Android Auto - which only reads notifications - never saw it.
DM threads now use a 24 h window (one notification per thread); circle posts keep 10 minutes. New
`InboundNotifyPolicy` + `InboundNotifyPolicyTest`.

### Fixed - Android: a new member no longer asks the author to re-seal their whole history at once

A device that joins a circle after its history was sealed (the Nokia: `me_listed=false`, sealed to
20-29 recipients that predate it, under epoch keys it was never handed) holds hundreds of blobs it can
never open. Each blob's re-seal ask was bounded (15-minute cooldown, 3 tries) but nothing bounded them
together: one fresh install made ~180 asks in two minutes (734 live-lane puts), and every ask makes the
author's phone re-read, re-seal and re-upload the whole file. Re-seal asks from the quarantine path now
share a global pace (6 per minute, `ResealPacing`); a denied ask costs nothing and is offered again on
the next sweep, so history trickles in at a rate the author's phone can afford. The key itself was not
missing: the Nokia holds Blaine's current epoch keys (`peers_keyed=1`, `missing_keys=[]`); older media
open only after the author re-seals them for the new device (GROUP-KEYING.md "Add" semantics).

### Fixed - Telecom no longer refuses a ringing or answered call as "no longer ringing" on a callback race (Android)
- `onCreateIncomingConnection` refused any call whose engine ringing flag was not set at that instant: a call
  answered in-app before the system got there ended up live with no Telecom connection, and a callback racing
  the call thread dropped the call. The decision is now `TelecomPolicy.decideIncoming`: a live call (including a
  volatile mirror the main thread can trust) is accepted, a duplicate offer keeps the existing connection, a
  request just after the call ended (the caller gave up) is refused, and an unknown state is accepted and verified
  after 1.5 s. A stale session from an earlier call is ended rather than blocking the next. A refused connection
  never removes the ring - the notification and ring come from the engine path first. Tests: the decision table
  in `TelecomPolicyTest` and ordering / wiring guards in `TelecomDeclarationTest`.


### Fixed - Calls: "Connected" lagged on iPhone; Android left a frozen frame when a camera went off
- **iOS call screen sat on "Connecting media…" after media was up.** `mediaConnected` reads
  `lastPeerState` / `hairpinPeers`, which are not `@Published`, so the label only caught up when some
  other published value happened to change. Both now announce their changes to the call screen
  (`didSet` → `objectWillChange`), so the status flips the moment ICE (or the relay hairpin) connects.
  Test: `CallManagerTests.testPeerMediaStateChangesRepublishTheCallScreen`.
- **Android kept the last video frame on screen when a camera was turned off.** A WebRTC sink holds the
  last frame it was given; a disabled track delivers nothing more. The self-preview (and the minimised
  tile when the other side's camera went off) now clear the surface and hide it (`CallVideoPolicy`,
  `CallVideoTile(active = …)`). iOS and desktop already swap to the avatar state (`remoteCameraOff`,
  `localVideoTrack = nil`, `call.camOn`), so no change there. Tests: `CallVideoPolicyTest`.
- Not changed: the caller still only becomes "in call" on the callee's ACCEPT frame (early media must not
  answer a ringing call). If ACCEPT travels over a relay that refuses the callee's device, the screen waits
  for it — that is the relay-authorization problem tracked separately, not the label.

### Fixed - Android: a new member of a circle is enrolled on the relay promptly, and a call no longer waits out a dial backoff

Two delivery bugs, both found on the Nokia 6.1 (a second device on an isolated guest subnet that can
reach only the relay's HTTP twin):

- **The relay never learned the new member.** The relay (`haven-relay` 2.0.0 on the NAS) authorizes a
  device only once an existing member has told it the circle's member list (`ENROLL`). The
  Nokia's account and device were in the relay's `devroster-devices.json` (its signed roster PUT was
  accepted) but in none of its `enrolled-circles.json` grants, so every mailbox list, media fetch and DM
  put came back "not authorized there yet" (2,885 refusals in 20 minutes) — "media never loads and my
  DMs don't reach the other phone". The enroll gate only reopened on approval, on a new relay, or every
  10 minutes, recorded an attempt as done BEFORE it landed, and ignored a changed member set. It now
  also reopens when the member set differs from the one a relay last accepted, and a failed attempt
  retries after a minute (`RelayIntroduction.enrollDue`, `ENROLL_RETRY_GAP_MS`). Android, iOS
  (`RelayIntroduction.enrollDue` / `FeedStore.enrollMembers`) and desktop (`relayintro::enroll_due`, an
  unforced heartbeat pass next to the ~2-minute re-assert) share the same constants and tests.
- **A call waited out the dial backoff.** Mobile dial backoff runs 2 → 30 min after failed connects and
  placing a call did not forgive it, so an invite to a peer with an old strike count rang minutes late
  ("the call finally came through, it had to catch up"). Call setup frames (invite, accept, group
  invite/join) now forgive that peer's dial backoff first (`CallDialPolicy` on Android and iOS,
  `call_setup_forgives_dial` on desktop); ICE/SDP/hangup never do.
### Added - Android Auto: "Haven Messages" next to "Haven Calls", and an honest CarPlay parity audit

Android Auto now lists **two Haven entries**: **Haven Calls** (Recents / Contacts, tap to dial) and **Haven
Messages** (a `ConversationItem` list: unread state, the head unit reads the unread aloud and takes a spoken
reply, mark-as-read through the same engine path as the notification actions). Names-only privacy is the same as
the notification path: real texts reach the host only at the Full preview level, a biometric-locked
conversation is omitted entirely, and the "Android Auto messages" switch gates it. `docs/CAR-PARITY.md` answers
"why not tabs for both" with the library evidence (one service may declare both categories, but a
`ConversationItem` list is documented only as a top-level `ListTemplate`; the in-Calls Messages tab is built and
kept as a one-line fallback) and lists every CarPlay capability against Android Auto as parity / platform /
gap. **Important:** Google ships templated calling and messaging for Android Auto as a beta (internal and closed
testing only; open testing / production builds with the categories are rejected), so the car categories are now
Gradle manifest placeholders (`HAVEN_CAR_APP` / `-PhavenCarApp`, default on) and the Play workflow turns them
off for the production and open-testing bundles; release candidates (internal + closed) keep them. The minimum
Car App API level is now 7 (needed by `ConversationItem`). Tests: `CarConversationsTest`, the extended
`CarAppDeclarationTest` (two services, categories, labels + icons, gating in Gradle and the workflow).

### Fixed - Android: the call camera button (and the mic) on a device that only ever receives calls

On the Nokia the in-call camera button never started the camera — the tile stayed black — and the mic
captured nothing. Cause: only the OUTGOING "start a call" path ever asked for CAMERA + RECORD_AUDIO.
Answering a call (in-app Accept, the notification's Answer, a car's answer key) and the in-call camera
button never asked at all, so a receive-only device kept both permissions denied; the button then flipped
to "on" while a failed capture published a permanent black tile, with no message.

- **Answer asks first** (`MainActivity.answerCallWithPermissions`): the mic + camera that are missing are
  requested, then the call is accepted either way (a denied mic is toasted).
- **Camera button asks** (`toggleCameraWithPermission`): requests CAMERA, or — once the system will no
  longer show the prompt ("don't ask again") — opens Haven's app settings with an explanatory toast.
- **The button tells the truth**: if capture does not start (permission, camera held by another app) the
  camera flips back OFF instead of staying lit over a black tile.
- Decisions live in the pure `CallPermissionPolicy` with `CallPermissionPolicyTest`, including a manifest
  guard that the call service must not claim the `camera` foreground-service type (starting one without
  CAMERA granted throws on Android 14+). Matches iOS, which already requests camera access at the toggle.
- Not covered: a call answered from a head unit / Telecom `onAnswer` with no Haven window still cannot show
  a permission prompt; grant once in-app and it never recurs.
### Fixed - iOS + desktop: a new device parks relay announces it cannot open yet (Android parity)

The Android fix above, on the other two platforms. An iOS or desktop device that received a circle's
relay announce (frame 19) before it held the circle's key dropped it for good — and that announce is the
only way a freshly (re)installed device learns its FIRST relay (an invite carries device ids, not a
relay) — so it ran relay-less. Now an announce that cannot be opened yet is **parked** (bounded to 64,
expiring after 1 h, de-duplicated, drained at most every 5 s) and re-processed on the next hello / event /
mailbox pass / heartbeat: `RelayAnnounceParking` (iOS `RelayAnnounceParking.swift`, desktop
`relayparking.rs`), same constants and cases as Android's.

While no relay is known, a photo's placeholder says **Finding a relay…** (translated; iOS in all its
languages, desktop in its six) instead of implying the sender is slow: nothing was asked, so nothing is
missing — iOS no longer paints *Waiting for sender…* from a restore that asked no relay, and desktop's
"Not available yet" no longer fires while there is nothing to ask. A relay hint the device cannot use
makes desktop re-ask the author at once (spaced, capped at the author's 3-hint budget — iOS already asks
directly whenever it has no relay), and both nudge the author with a Hello, at most once per 10 min per
(author, circle), so they re-announce the circle relay. No relay scope is widened: a parked announce is
applied exactly like a live one (`docs/RELAY-AND-DEPLOY.md`). Tests: iOS `RelayAnnounceParkingTests` (13),
desktop `relayparking` unit tests + engine tests for parking/retry and the relay-less state.

### Fixed - Android: "Waiting for sender…" no longer lies on a relay-less device

**Why a new device never found its first relay.** An invite carries device ids, not a relay, and
self-sync needs a transport, so the ONLY way a fresh device learns its first relay is a sealed relay
announce (frame 19) from a circle member. Android opened it with the circle's key and simply
dropped it when the key had not landed yet (`peers_keyed` 0 at startup) — never retried, so the
device ran relay-less indefinitely. Unopenable announces are now parked (bounded, expiring,
de-duplicated) and re-processed on the next hello / event / sync tick (`RelayAnnounceParking`), and
a relay-less photo shows **Finding a relay…** instead of blaming the sender. iOS
(`FeedStore.handleRelayNode`) and desktop (`handle_relay_node`) dropped an unopenable announce the same
way — ported below (iOS + desktop).

A freshly installed Android that had not yet learned a circle's relay asked ZERO relays for every
photo, then fell into the "relays answered and none holds it" branch and painted *Waiting for
sender…* over all of them (3,270 fetches in one log, every one `relays=[]`). The sender was fine:
the iPhone had answered 52 media asks with 51 relay hints, which a device with no relay cannot use.
Now a fetch that asked no relay claims nothing; a hint it cannot act on is re-asked at once
(bounded by the author's own 3-hint budget, so they stream the bytes instead of one hint per
sweep); the author is nudged to re-announce the circle relay; and the peer-ask patience no longer
assumes a relay exists (`NoRelayMediaPolicy`).

### Added - Android Auto car app: a Calls screen with Recents and Contacts (Android)
- Haven is now a **Car App Library app (category CALLING)**, so Android Auto lists it with a real screen
  instead of only Google's stock "No new messages during this drive" messaging screen. **Recents** (people
  with the most recent conversation first) and **Contacts** (A-Z) tabs; **tapping a person dials them** with no
  contact card in between - the counterpart of CarPlay's Calls tab - through the same Telecom path as the in-app
  Call button and "call X on Haven", then an in-call screen with **Hang up** that closes itself when the call
  ends. Rows are a name and a round avatar (photo, else initials in the palette tint); never message text.
  When the host's item limit cuts the list, the first row is **Search all contacts** (typed or spoken, same
  tiered matcher as voice calling: "Tracy" never offers "Troy"). A cold start shows a spinner while the engine
  boots; before onboarding it says to finish setup on the phone; a missing microphone grant is requested on
  the phone and the call dials once it is allowed.
- Release builds validate the Android Auto host against Google's published allowlist; a debug build accepts any
  host so the Desktop Head Unit connects (pinned by test). `automotive_app_desc.xml` now declares `template`
  next to `notification`. 12 new strings in all 9 locales. New dependency `androidx.car.app:app:1.7.0`.
- Not verified: how the host draws it, and Play's current rules for the Calling category - docs/ANDROID-CALLS.md
  lists the Desktop Head Unit steps and the Play Console path.

### Fixed - an incoming Haven call did not ring on a phone left in vibrate mode (Android)
- **Root cause (Nokia 6.1, 2026-10-27).** The ring was the notification channel's sound: a one-shot the
  OS drops entirely when the ring stream is muted (`shouldNotificationSoundPlay false: muted stream:2`), with a
  single one-second buzz in vibrate mode. The call notification *was* posted (heads-up with Answer) and answered
  by tap five seconds later - it was not auto-answered - but nothing audible or repeating told the owner.
  Telecom's `onShowIncomingCallUi` never fired: a self-managed call draws and rings nothing, so Haven must not
  depend on it.
- **Fix.** Haven now presents the call itself the moment the engine knows about it (and again, idempotently, from
  `onCreateIncomingConnection`): a **CallStyle** incoming-call notification (Answer / Decline, full-screen intent,
  `setOnlyAlertOnce`) plus its own **looping ringtone and/or repeating vibration** that follows the ringer
  (normal = ringtone, vibrate mode = repeating vibration, silent / Do Not Disturb = notification only), capped
  at 70 s and stopped by every way a call ends. The call channel is now silent (`haven.call.v2`; the old noisy
  one is deleted). `onShowIncomingCallUi` is logged and only re-asserts the notification.
- Tests: `IncomingCallPolicyTest` (ring decisions, exactly one notification and one ring, idempotent re-assert,
  cancel on answer / decline / hang-up / timeout, no ring after the call ended, nothing but the Telecom port ever
  calls `setActive`, wiring guards). Retest on the owner's phone: iPhone -> Android call with the phone on
  vibrate, on normal, locked and unlocked, with and without the head unit connected.


### Added - Haven calls are system calls on Android (Telecom), and "call <name> on Haven" by voice (Android)
- **Telecom integration** (the counterpart of iOS CallKit). A self-managed phone account and
  `HavenTelecomService` register every Haven call - started from the UI, by voice or from a
  notification - with the platform, so the car, Bluetooth headsets and the system call controls know a call
  exists, can answer / reject / hang it up, and drive its audio route. Haven keeps its own call screen and
  incoming-call notification; the engine stays the single source of truth (`TelecomPolicy` / `TelecomCalls`,
  docs/ANDROID-CALLS.md). Telecom is an addition, never a dependency: if it is unavailable, refuses or never
  answers within 3 s the call dials the old direct way exactly once.
- **Audio route**: Haven's route choice (a connected car / headset beats the speaker, an explicit speaker tap
  wins) is mirrored to Telecom, and a route the system reports on its own (the driver picks Bluetooth on the
  car) is adopted - never Telecom's initial earpiece default.
- **Google Assistant `CREATE_CALL`**: "Hey Google, call Tracy on Haven" resolves the contact with the same tiered
  matcher as messages ("Tracy" never offers "Troy") and dials immediately **only when the launch came from the
  Google app / Assistant** (the system referrer). Any other caller only opens the conversation. Only 1:1 contacts
  (never a group, a locked or a blocked conversation), only when no call is active, audio only (a video request
  opens the thread), and the ring is cancellable. docs/ASSISTANT.md has what works on a Play build vs a sideloaded
  debug build and the adb commands.
- **Unverified on a head unit / real device**: what Android Auto draws for a self-managed call, the lock-screen
  ring while the app is closed, and the Assistant voice path (Play build only). Steps in the docs.
- Tests: `TelecomPolicyTest`, `AssistantCallRouteTest`, `TelecomDeclarationTest`, and the extended
  `AssistantShortcutsDeclarationTest`.


### Fixed - Android post media (and tile thumbnails) took minutes to appear on a fresh install (Android)
- **Root cause (Nokia 6.1, fresh install on a busy circle).** The core's `feed()` is
  OLDEST-FIRST and `requestMissingMedia` walked it that way into ONE serial FIFO, so the
  NEWEST post's media was asked for LAST - behind every older ref. On a fresh device nearly
  every backlog ref is a relay MISS (sealed before the device existed): logcat showed 875 refs
  at ~0.11 s each (about 100 s) before the queue reached anything recent, and the 4 blobs that
  were found were unopenable. The small thumbs that make a tile look like the photo queued
  behind the full-size backlog too, while profile pictures took another path - hence "avatars
  load, post media takes forever".
- **Fix.** The sweep now walks each circle newest-first; fresh media and the newest 120 posts'
  thumbs/posters/previews ride the priority lane (drained ahead of the backlog by the same
  single serial consumer, so peak memory is unchanged); older history queues behind. A relay
  MISS no longer pays a second `__interface__` liveness request when the same base proved alive
  in the last minute (about half the cost of a hopeless ref). Apple parity: iOS already puts
  thumbs/posters/previews on a priority lane and scans newest-first.
- New pure `MediaRestorePlan` / `AliveProbeCache` with `MediaRestorePlanTest` (9 tests).

### Fixed - Android crashed mid-sync on a fresh install and dropped the arriving message (Android)
- A new install's first backfill kills the process with `ConcurrentModificationException` in
  `HavenNet.saveUnopenable`: the parked-media set is a `Collections.synchronizedSet`, and
  `HashSet(set)` iterates it without the lock, so a second inbound coroutine adding to it
  mid-copy threw. The copy now runs under the set's own monitor (`snapshotOf`). Found in the
  Nokia's logcat; a deterministic lock-held test (`SetSnapshotTest`) guards it.

### Added - "Hey Google, send a message to <name> on Haven" (Android)

- Haven declares the Assistant `CREATE_MESSAGE` App Action. Assistant opens Haven on the right conversation
  with the spoken text staged in the composer (never sent from the intent: any app can fire an explicit
  intent, so the user presses Send; voice replies from a notification stay on the REPLY action). The
  recipient is matched across all contacts and group threads with tiered matching (exact name, every word,
  prefix/initial like "Tracy M", one-letter slip), so "Tracy" never offers "Troy"; a tie or no match opens the
  Messages list. Locked conversations are never candidates.
- Direct-share shortcuts now carry a `LocusId`, the conversation category and a capability binding of each
  contact's full and first name, so Assistant can resolve "Blaine" to the thread.
- Assistant only registers App Actions for a build uploaded through Google Play: a sideloaded debug build
  cannot be driven by voice (the Android Studio App Actions Test Tool and `adb` prove the rest). See
  `docs/ASSISTANT.md`. Tests: `AssistantRouteTest`, `AssistantShortcutsDeclarationTest`.

### Fixed - CarPlay crashed when the car switched to limited UI (iOS)

- Crash logs (SIGABRT, an uncaught NSException from `-[CPInterfaceController _handleCompletion:withSuccess:error:]`): CarPlay raises when a navigation call fails and was given no completion handler, and the limited-UI rebuild could pop/push while a transition was still in flight. All CarPlay navigation (set root, push, pop to root) now goes through `CarPlayNavigator`: one operation at a time, a completion handler on every call that logs and swallows errors, a pop with nothing to pop and a push of a template already on the stack are skipped, and no conversation screen opens while driving. Tested against a fake controller (`CarPlayNavigatorTests`).

### Changed - CarPlay Calls tab dials on tap (iOS)

- Tapping a person in the Calls tab places the Haven audio call immediately; the intermediate contact screen (avatar, "Haven audio call", a Call button) is gone, and the conversation screen's Call button dials directly too. Rows show the avatar, name and a "Haven audio call" subtitle.

### Changed - CarPlay while driving: a tap reads or composes, no menu (iOS)

- In driving mode (the car reports a UI limit) tapping a Messages-tab conversation no longer opens the
  conversation menu. A conversation with unread messages reads them aloud straight away (and marks them read);
  one with nothing unread is the Siri-managed row, so Siri asks "what would you like to say?"; a locked one does
  nothing. Parked behaviour is unchanged, and a conversation screen open when the car starts moving closes.
  Tests: the tap decision and the row builder in each mode.

### Changed - CarPlay conversation screen: icon buttons, your own picture, palette colours (iOS)

- Read to me / Read new and Call are SF Symbol icon buttons in the nav bar (a speaker, a badged speaker with unread
  messages, a handset) instead of text buttons.
- Your own messages carry YOUR profile picture (photo, else emoji, else initials) instead of the pink bubble glyph;
  the bubble remains only for an account with no profile data.
- The car follows your chosen palette (Neutral = grey): the CarPlay-only launch used to draw the default pink
  because the saved palette was only read once the phone UI had created the palette store. The saved choice is now
  loaded at startup, and the car redraws when the palette or profile changes.

### Changed - CarPlay conversation screen: chat layout, text only when parked, read-aloud voice (iOS)

- The conversation screen reads like a thread: messages in chat order (oldest first, newest right above Reply)
  with a bubble glyph per message (their avatar / grey left bubble, your tinted right bubble), the Siri-managed
  Reply row below them like a composer, and **Read to me / Call as real buttons** in the nav bar. CarPlay allows no
  custom views or bottom button bar; `docs/CARPLAY.md` says exactly what is and isn't possible.
- **Message text is only shown when parked.** The car's UI-limit report (`limitedUserInterfaces`) means driving:
  the conversation screen shows only "Messages are hidden while driving" plus Reply / Read / Call, and the Messages
  tab shows names and unread counts, never a preview; both rebuild the moment the car starts or stops. A car that
  never reports limits looks parked.
- **Read-aloud voice:** Haven no longer uses the default-quality voice. "Match system" follows the user's
  accessibility speech settings when they are on, otherwise the best installed voice for the message's language;
  Settings > Car and Siri > Read-aloud voice picks an exact voice (with a sample). Localized (de, es, it, ja, ko,
  pt-BR). Tests: drive mode, both screen modes, chat ordering, voice ordering.

### Fixed — a private post stranded on a circle with no relay list yet is re-sent when a relay is learned (Android / desktop)

The e2e `multirelay: A's private post on A's other devices` read "never" on a loaded host. A device that learned the
private circle from self-sync with an EMPTY relay list authored the post before it knew any relay the circle may
use (the guess is deliberately narrow so a private circle never reaches a friend's relay), so the upload went to
nowhere — and nothing re-sent it when the relay arrived, until the daily refresh. Android and desktop now remember
each circle's usable relay set (`KeylessScopeWatch`) and backfill the circles that were key-less and gained a relay,
on the events that change it: a relay announced or adopted, the default set, a synced circle record landing with its
list, a contact joining. Debounced, event-driven, idempotent; the privacy rule is unchanged (tests assert a private
circle is never moved onto the relay of a wider circle). iOS never guesses a relay, so it has no such window (tests
pin that a late roster or default never widens a private circle). Residual: a key-less private circle whose only
usable relay is also listed for a wider circle waits for its own record to name it — documented in
`docs/RELAY-AND-DEPLOY.md`. Test harness: Android NetEnv parks the re-scope debounce so a test controls when it runs.

### Fixed — call audio no longer pinned to the phone's loudspeaker (iOS + Android)

CarPlay test: a Haven audio call was "super quiet" on both sides and the route picker only ever offered speaker.
Cause: every audio start and recovery forced `overrideOutputAudioPort(.speaker)` + `.defaultToSpeaker` (and the
hairpin bridge re-asserted the category), which overrides whatever the user connected — the car, AirPods, a headset,
AirPlay — so the call played from the phone's small speaker while the echo canceller, which assumes that speaker, ducked
the voice. Now `CallAudioRoute` decides: an explicit speaker tap wins; otherwise the speaker is the default only when
nothing external is attached, and a car/headset connecting or leaving mid-call is followed (no override left behind).
`.defaultToSpeaker` is only in the category while speaker mode is on; A2DP is allowed beside HFP. Android had the same
shape (it always selected the built-in speaker as the communication device); `CallRoutePolicy` + an
`AudioDeviceCallback` apply the same rule. macOS/desktop route output through the system device and are unaffected.
Needs a real-car check: the simulator models CarPlay audio loosely.

### Fixed — a circle with no relays of its own is no longer guessed onto every relay (Android / desktop)

Follow-up to the friend-relay fix. The e2e then failed on `A private photo on R_C`: R_C is a standalone relay B
operates (its node id is no contact's, so the node-id match missed it). A device that learned the private circle with
an EMPTY relay list guessed "every active relay", read the circle's mailbox at R_C (desktop `mailbox list c1TTZ…` at
`36ce1168`), and the transport's `recover_forbidden` self-enrolled the circle there naming only that device
(`enrolled-circles.json` grant `[1b219f…]`, the desktop's device id) — after which the media scope marker and blob were
accepted. The guess is now: relays no circle lists, plus relays listed for a circle every member of which is also in this
one (`RelayScope.fallback` / `relayscope.rs`); a private circle gets none. iOS never had the guess. Residual: the transport
still self-enrolls on a refused mailbox LIST (needed for DM recovery), so any client path that reads a circle's mailbox at
a relay not configured for it re-opens this; the clients no longer issue one.

### Changed — iOS: CarPlay follow-ups from the first real-car test

Conversation photos on CarPlay are now circular, aspect-filled avatars (profile emoji or initials on a palette
disc when there is no photo; a neutral disc for locked / Minimal-privacy rows). Siri now finds people by fuzzy
name - "Tracy" and "Tracy Miller" both match "Tracy M" - and asks "which one?" or "did you mean ...?" instead of
answering "no matches" (send, read-from and call). CarPlay gains a Calls tab (contact card with the system Call
button; calls start audio-only). Photo, video, voice-note, file and song messages are read as "Sent a photo"
etc. in the device language; group DMs are announced by group name. The three newest conversations keep a deeper
Siri history, and "read earlier messages from ..." honours Siri's date bounds and search terms. Details, owner
test steps for Announce Notifications, and what Apple does not allow while parked: `docs/CARPLAY.md`.

### Added — Android: Android Auto messaging

Haven now declares itself to Android Auto as a messaging app (`automotive_app_desc.xml`, `notification`). A new
direct message is posted as a `MessagingStyle` conversation notification (a `Person` per sender, group title for
group DMs, sharing-shortcut id, `CATEGORY_MESSAGE`) with **Reply** (voice / `RemoteInput`) and **Mark as read**
semantic actions, both routed through a non-exported receiver into the existing `HavenNet.sendDm` / `DmRead`.
Privacy matches iOS CarPlay: only plain inbound DMs at Full previews, never locked circles, calls, reactions or
stories, and a new Settings -> Privacy -> Car -> "Android Auto messages" switch (default on; nine locales).
Reply and mark-read re-check the lock and the switch when they run.

### Fixed — Android: locked circle's DM banner leaked sender and text

The phone banner for a message in a biometric-locked circle used the normal preview level. It now reads the
"Haven - New activity in a locked circle", exactly as iOS does. Calls still have no Telecom integration, so nothing call-related
reaches the car (see `docs/ANDROID-AUTO.md`).

### Fixed — Siri example phrases (App Store Connect ITMS-90626)

The 2.0.4 delivery warned "No example phrase was provided for INSendMessageIntent / INSearchForMessagesIntent /
INSetMessageAttributeIntent / INStartCallIntent" in all nine languages. The app now ships a localized
`AppIntentVocabulary.plist` (en, de, es, fr, it, ja, ko, pt-BR, zh-Hans) with one example per intent. iOS only: the
macOS target excludes it.

### Added — iOS: CarPlay (Communication) and Siri messaging

Haven now appears on CarPlay (`com.apple.developer.carplay-communication`): a list of direct-message
conversations (`CPMessageListItem`, Siri-managed) with unread state and time, refreshed as the feed changes.
A new `HavenIntents` extension lets Siri read (`INSearchForMessagesIntent`), send (`INSendMessageIntent`),
mark read (`INSetMessageAttributeIntent`) and place calls (`INStartCallIntent`); it has no engine or seed -
it reads a privacy-filtered App Group snapshot and queues requests the app applies, and Siri only says
"sent" after the app acknowledges. Incoming DMs become communication notifications (Siri announce / voice
reply) at the Full privacy level. Locked conversations show only "Locked" and are refused by Siri; message text
follows the lock-screen detail setting. New switch: Settings -> Car and Siri. Scene manifest declares only the
CarPlay role, so the SwiftUI phone window is unchanged. Architecture, portal steps and manual checks:
`docs/CARPLAY.md`. Tests: `CarPlayConversationsTests` (HavenLogicTests), `HavenIntentsTests` (iOS simulator).

### Fixed — a friend's relay no longer carries a private circle (Android / iOS / macOS / desktop)

The all-circles **default relay** was inherited by every circle, so when the default was a FRIEND's relay (a
friend-invite ticket's, a wired one, one announced for the circle we share) a new PRIVATE circle was enrolled on it,
mirrored its mailbox and media to it, and self-sync (additive, never subtractive) exported the inherited relay as the
circle's own on every sibling — flipping the default to your own relay afterwards changed nothing. Caught by the e2e
gate (`multirelay: no private circle's media on a friend's relay that doesn't serve it`, A's private photo on B's
relay; intermittent, only after earlier steps wired the fleet to the friend's relay: Android learned the new circle
from iOS with `[R_B]` and enrolled it at 17:36:37, before iOS flipped the default to R_A). Now a default / guessed
relay that is a contact's node id (account id or one of their devices) is withheld from any circle that contact is not
a member of (`RelayScope` / `RelayDefaultScope` / `relayscope.rs`); a relay nobody here knows as a contact's, a friend's
relay for the circles the friend is IN (shared circle, DMs), and an explicit per-circle tick are unchanged. Also: a
friend-invite grant adopted the inviter's relays into EVERY circle and backfilled them on Android and desktop (iOS
already used the default circle only) — all three now use the default circle; desktop DM creation no longer seeds a
DM with every known relay. Tests: `HavenNetFriendRelayScopeTest`, `tests_engine_media::a_friends_default_relay_…`,
`RelayStoreTests.testAFriendsDefaultRelay…`, `RelayDefaultScopeTests`.

### Changed — bundled cloudflared 2026.7.2 → 2026.10.4

One pin (`CLOUDFLARED_VERSION` in `core/haven-net/src/cfquicktunnel.rs`) feeds the desktop `externalBin`, the macOS
`Helpers/` embed, the MSIX and the relay's Docker image (`relay/docker/Dockerfile` keeps its own copy of the number;
bumped in step, as are the fetch script's comment and `docs/CLOUDFLARE-TUNNEL.md`). All assets the fetch script and
the Dockerfile download (darwin arm64/amd64, windows amd64, linux amd64/arm64/arm) exist for the new tag.

### Added — iOS / macOS / watchOS: color palettes, per-palette app icon, and posting to several circles at once

**Palettes** (`docs/PALETTES.md`). Settings → Appearance offers eight palettes including a colorless
Neutral. `HavenTheme.violet/pink/amber` are now palette stops 1/2/3 read from `PaletteStore`
(`appearance.palette`, per device), so every gradient, glow, tint and pill follows the choice. The change shows
on the swatches immediately and rebuilds the rest of the app when you leave Settings (a rebuild resets
navigation, so it is deferred). The share extension reads the choice from the App Group; the Apple Watch
follows via the WatchConnectivity snapshot. **App icon:** iOS alternate icons (`AppIcon-<id>`,
`UIApplication.setAlternateIconName`; iOS shows its own "icon changed" notice) and the macOS Dock icon at
runtime (Finder/Launchpad keep the bundled icon).

**Multi-circle post.** Hold the Post pill (right-click on a Mac) for a checklist of your circles and
"Post to N circles"; a tap is unchanged and nothing sits in front of a normal post. The post is authored once
per circle, attachments included: the file is sealed ONCE for every chosen circle (core
`seal_circle_media_multi`: one blob, one upload, an extra epoch entry per additional circle, legacy layout
unchanged for one circle) and each circle gets its own relay scope. `MediaCircleSets` records the set before the
first upload job runs so no circle's job seals for itself alone. One-time tip after a few posts for people in 2+
circles.

### Added — Android: color palettes, per-palette app icon, and posting to several circles at once

**Palettes** (`docs/PALETTES.md`). Settings → Appearance has eight swatches; `HavenTheme` reads the
selected palette (`appearance.palette`, per device, live recomposition, unknown id falls back to Sunset).
The brand gradient now follows the palette (stop 1/2/3 replace the old violet/pink/amber); light/dark text
accents are derived from the stops to clear WCAG AA, and Neutral deepens its gradient so white-on-pill
text meets AA. Warning amber stays fixed. **App icon:** one `<activity-alias>` per palette with an adaptive
icon rendered from `packaging/palette-icons/`; the chosen alias is enabled and the rest disabled with
`setComponentEnabledSetting(DONT_KILL_APP)`. Deep links, share filters and shortcuts stay on `MainActivity`.

**Multi-circle post.** Long-press the composer's Post button for a checklist of your circles (current one
pre-checked, DMs excluded) and "Post to N circles". A plain tap is unchanged. The post is authored once per
circle through the normal path (`HavenNet.postToCircles`). Attachments go to EVERY ticked circle: before any
post is authored each blob (content, thumb/preview/poster companions) is re-sealed once for the whole
selection with the core's `seal_circle_media_multi` / `_file_multi` (first id = primary), so it stays ONE blob
with one content-addressed ref and is uploaded once, then scoped into each circle's relay (the relay scope
marker is now confirmed per circle even when the relay already holds the bytes). The set a blob was sealed
for is remembered per ref; posting to a circle outside it re-seals for the union (earlier circles keep
opening it) and overwrites a stale one-circle copy already on a relay; repair re-seals keep the set too.
A one-time tip appears after a few posts, only when you are in 2+ circles. Localized in all shipped locales.

### Added — Desktop: color palettes and posting to several circles at once

**Palettes** (`docs/PALETTES.md`). Settings now has a palette picker with eight swatches (Sunset, Ocean,
Forest, Rose, Ember, Sky, Grape, Neutral). Every pink/violet/amber in the desktop UI — accents, gradients,
glows, avatar rings, shadows, selection — is now a CSS variable derived from the chosen palette, so a pick
applies instantly with no restart and is remembered per device (`haven-palette`, never synced; unknown
values fall back to Sunset). Text ink is nudged per theme only where a stop would fall below WCAG AA, so
every palette stays readable in light and dark. Neutral renders all decoration in true greys. Semantic
colors (ok, warning, destructive) are not themed. While Haven runs, the window and taskbar icon follow the
palette; the installed icon (Start menu, MSIX, Flatpak, launcher) is fixed — the Settings footer says so.

**Post to several circles.** Right-click (or long-press) the Post button for a checklist of your circles
(the current one is pre-ticked, DMs are excluded) and "Post to N circles". A plain click on Post is
unchanged — no picker, no confirmation. The post is authored once per ticked circle through the normal
per-circle path. Attachments (photos, videos, voice notes, files, camera captures) go to every ticked circle too: before the posts are authored each stored blob is re-sealed once for the whole selection (`media_reseal_for_circles`, the core's multi-circle seal), so it stays ONE blob with the same content-addressed ref, is uploaded once, and is scoped into every selected circle's relay lane. A one-time tip
appears after a few posts, and only if you are in two or more circles. All new strings ship in every
language.

## 2.1.2 (2026-11-02)

Security and reliability only, from the code-scanning and dependency alerts — no feature work. The same
tree shipped on iOS as 2.1.2; macOS 2.1.1 carried the palette Dock-icon fix on its own, so this is the
first macOS build with the work below.

### Fixed — the Instagram archive import reads a hardened zip, and skips entries it cannot name

`zip` 2.4.2 → 9.2.1 closes three advisories. In zip 9 an entry whose name cannot be decoded is reported
as an error rather than a lossy string, so `Archive::names` and the pass the preview sums its byte total
from now skip such an entry instead of inventing a name for it — a malformed archive can no longer carry
an entry past the preview the user approves. (`desktop/src-tauri/src/instagram.rs`.)

### Fixed — Haven writes fewer details to its logs

A relay printed its HTTP bearer token to stdout, the stale call-invite log included part of the session
id, `qa-e2e-full` logged tokens and secrets unredacted, and `Scripts`' fatal logs could carry a JWT or a
PEM. Each is now redacted or dropped where the line is written, and the push worker's 500 responses no
longer echo the underlying error text.

### Fixed — web: a query-string heading is text, and localized screenshots must be same-origin

`web/win-shot.html` rendered a heading taken from the query string as HTML; it is set as text now. The
i18n screenshot loader accepts only same-origin `http(s)` URLs.

### Changed — rustls 0.23.46, and least-privilege CI tokens

rustls 0.23.45 → 0.23.46 in the core and desktop lockfiles. Every workflow declares
`permissions: contents: read` explicitly instead of inheriting the repository default, and
`dependabot.yml` watches the Rust workspace as `cargo`.

## 2.0.3 (2026-10-22)

### Fixed — iPhone: picking photos shows them being prepared, and a 48 MP pick no longer cooks the phone

Choosing several photos from the library closed the picker on nothing. Behind the sheet, every photo
was being decoded in full on the main thread — a 48 MP ProRAW frame is ~190 MB of pixels — then
redrawn, downscaled, JPEG-encoded, thumbed and AVIF-encoded, one after another, and the composer only
got the whole batch once the LAST one finished. With seven such frames that was half a minute of a
composer that looked like the pick had failed, so the pick got repeated, and every abandoned batch kept
grinding on the main thread long after the post went out. The phone was still hot minutes later, idle.

Now the moment Add is tapped the tray shows one "Preparing" tile per chosen item and the Post button
waits (dimmed) until they have all landed — a post never goes out with half its photos. Each photo is
read as a file and decoded by ImageIO straight to the target size, off the main thread, with its
orientation baked in; a ProRAW asset's rendered HEIC/JPEG is preferred over the DNG when the library
offers one. Photos arrive in the tray in the order they were picked, each replacing its placeholder, so
the first one shows within a second or two instead of after the batch. The same placeholders cover
the Files importer and reply attachments. (`MediaStore.prepareImage` / `adopt`, `MediaPicker`.)

## 2.0.2 (2026-10-14)

### Changed — Optimized for iPhone Duo

The App Store listing now shows Haven on iPhone Duo, with its own screenshot set. With a dual-screen phone opened flat
the feed and profile use the centered column described below.

### Changed — wide screens: the feed is a centered 600pt column instead of edge to edge

On iPad, a Mac window, a folded-open dual-screen phone and large Android tablets / desktop windows the post
column used to span the whole canvas, so every photo and video was huge and you scrolled constantly to see one
in full. The feed is still ONE column (the centered-post autoplay depends on it) but is now capped at 600 and
centered, with the backdrop still full-bleed; the composer follows the same column and the title bar stays full
width. Phones and any canvas 600 wide or narrower are unchanged. The width comes from the layout, not a size
class (`FeedColumnWidth` on Apple, `FeedColumn` on Android, `--feed-col` on desktop). Posts on a person's profile
use the same cap, and so does the whole You screen (header card, stories strip, your posts) on Apple, Android and desktop.

### Fixed — iPhone and Mac: a finished call no longer leaves the next one reading "Connected"

The call screen decides between "Connecting media…" and "Connected" from the ICE state of each person in
the call, and that state outlived the call that earned it. After hanging up, the next call with the same
person could say "Connected" the moment they answered, before any media path existed. The state is now
cleared when a call ends.

### Fixed — iPhone and Mac: relayed call audio no longer stalls for good behind one lost frame

When a call's media travels over the relay (two phones on networks that cannot connect directly), the
audio reorder window waited forever for a frame that was never coming: one dropped frame froze playback
and let the queue grow without bound, and a window that happened to straddle the 16-bit sequence wrap
could start in the wrong place. Playback now skips the hole, starts at the right frame across the wrap,
and ignores frames that arrive after their turn.

### Fixed — iPhone and Mac: Undo after "Delete now" on a relay puts it back in its circles

Deleting a relay for good keeps a record so the delete can be undone. That record forgot which
circles the relay had served, so Undo brought the relay back but attached it to no circle, and it
did nothing until you added it to each circle again. Undo now restores the relay to the circles it
served (and as the default relay, if it was).

### Fixed — Android: photo and video filters work on phones set to German, French, Arabic and other comma-decimal languages

The filter shaders were assembled with the phone's number formatting, so on a device whose language writes
a decimal comma the shader failed to compile and a filtered photo or video came out blank. They are built
with fixed formatting now.

### Fixed — Windows and Linux: six app bugs found by running the whole UI under test

The desktop UI is now exercised end to end against a stand-in for its backend, which turned up bugs
nothing had been checking:

- **The composer disappeared** after you left the Circle tab and came back, until something changed
  the feed. It is rebuilt on return now.
- **Posts with more than ten photos showed no photos at all.** The photo grid for large albums had
  been dropped by an unrelated change; it is back.
- **Settings ▸ Advanced ▸ Re-optimize media I already shared had no button**, so the feature could
  not be started. It is drawn now.
- **Older posts were never requested** when you scrolled to the end of a feed, so a newly added
  friend's history never filled in from the desktop app. The request is sent now.
- **Group-chat activity rows read "sent you a message"** instead of "messaged the group".
- **Message author / opening a chat from a link** that could not be opened threw an internal error
  instead of telling you; a story caption pinned to the very left or top edge slid to the middle.

### Fixed — an interrupted Instagram import resumes after an update

If Haven was updated (or reinstalled over itself) while an Instagram import was paused, the
saved place in the import could not be read by the new version, so the import quietly never
picked back up. It now reads older saved imports and carries on where it stopped.

## 2.0.1 (2026-10-10)

### Fixed — iPhone, iPad and Mac save your feed in less than half the space

Haven saves your circles, contacts and keys to one file, and rewrites the whole file each time it
saves. Inside it, every key, member card and waiting message was written out as a long list of
numbers, which took about two and a half times the space the data needs. Those parts are now
stored compactly, so each save writes less than half as much to the phone's storage. Android and
desktop save the same way and get the same saving. Files from earlier versions still load and are
rewritten in the new form the next time Haven saves.

### Fixed — iPhone and Mac stop writing every relay response to a disk cache

Every relay check, media download and upload went through the system's default network session,
which saves each response to a cache on disk. Haven never reads those copies back: each request is
signed once, and each response is an encrypted blob that Haven already stores itself. On 2.0.0 that
cache was a large share of the app's disk writes. Haven's network requests, including those from
the notification extension, now use a session with no cache, and the system's shared cache stays
in memory only.

### Fixed — Android album artwork no longer decodes at full size

Song artwork on Android was downloaded and decoded at whatever size the server sent. It is now
capped at 4 MB, its dimensions are checked before decoding, and it is scaled down to about the size
a song chip draws, which keeps memory use low when many song chips scroll past.

### Changed — Android build toolchain moved to Android Gradle Plugin 9

The Android app now builds with Android Gradle Plugin 9.4.1, Gradle 9.6.0 and Kotlin 2.2.21, using
the plugin's built-in Kotlin support. This brings R8's newer code and resource shrinking, which
Google Play recommended to reduce the app's memory use and improve its performance.

## 2.0.0 (2026-10-07)

### Fixed — iPhone, iPad and Mac stop going back to a relay's old address

When a relay moved to a new address, older announcements of its previous address kept arriving
from the circle and the mailbox, and iPhone, iPad and Mac could switch back to the dead address
and keep trying it. They now ignore an echo of an address they just moved off for ten minutes, as
Android already did. The relay's own description of itself still always wins.

### Fixed — a screen share over the relay now shows up on the other side

When two devices can't connect directly, Haven carries the call over your relay. A screen share in
such a call reached the other device, but iPhone, iPad and Mac put the shared screen into the small
camera tile and left the big screen-share stage black. A share that switched size (camera to screen
and back) could also stop showing anything. Shared screens now fill the stage over the relay just as
they do on a direct connection.

### Fixed — Android calls switch to the relay in seconds when a direct path isn't working

Android only moved a call onto the relay once the direct connection had completely given up, which
can take half a minute or never happen at all. Until then the other side might already be sending
over the relay while Android wasn't listening, so you heard or saw nothing. Like iPhone, iPad and Mac,
Android now brings the relay up after a short head start and drops it again if the direct path
connects.

### Fixed — iPhone, iPad and Mac: no microphone access no longer silences a relayed call

If Haven isn't allowed to use the microphone, a call carried over the relay used to drop audio in
both directions. You now still hear the other person, and the call stays connected (Haven sends
silence where your voice would be).

### Fixed — iPhone and Mac: Haven could vanish mid-call

When a call ran over the relay and the other side's connection dropped, a write to that closed
connection made macOS/iOS end Haven on the spot — no crash report, it was just gone. Haven now treats
that as an ordinary network error. The notification extension gets the same protection.

### Fixed — Mac: accepting a call could quit Haven

With Haven's main window closed and the relay off, the incoming-call window was the app's last
window — and accepting the call swapped it out, so macOS's "quit when the last window closes" ended
Haven mid-call. Haven now never quits that way while a call is ringing, connecting or live.

### Fixed — your other devices learn a circle's new relay in seconds

Adding a relay to a circle (or changing the default, deactivating, deleting or re-adding one) told
the circle's other members right away but left your own phone, tablet and computer waiting for the
next periodic sync, often two minutes or more. Until then they could not read a circle that now
lived only on the new relay. In testing, a post in a private circle reached the poster's Android
phone after more than four minutes and their desktop after four. Relay changes now reach your other
devices within seconds on iPhone, iPad, Mac, Android and desktop.

### Internal — the test fleet no longer needs access to another app's data

The cross-device test fleet used to drive its macOS test host by reading and writing that app's
sandbox container, which macOS now blocks unless the Mac grants "access data from other apps". The
test-only host build (never shipped) now exchanges its test files through a dedicated folder in
Application Support instead, and takes its settings as launch arguments. The App Store, TestFlight
and direct-download apps are unchanged.

### Fixed — Android: the keyboard covered the call controls

Starting a call from a conversation, with the message field still focused, left the keyboard up over
the call screen. It hid every control, including End, until you dismissed it. The ring and in-call
screens now drop the keyboard when they appear.

### Added — relay: set mailbox retention from the environment

`HAVEN_RELAY_MAILBOX_TTL_DAYS` (and `HAVEN_RELAY_MEDIA_MAX_AGE_DAYS` / `HAVEN_RELAY_MEDIA_MAX_BYTES`)
now work like every other relay setting, alongside the existing `--mailbox-ttl-days` flag and config
key. The default stays 30 days; an operator who wants a year of posts and DMs on their own relay sets
`365`.

### Fixed — relays: a long-running relay spent 1–2.5 CPU cores re-reading its own store

A relay's mailbox holds more than posts. Hosts also leave **relay announcements** in it (so a friend
who was offline can still learn the relay's address) and **call signals** (the fallback path when a
call can't connect directly). Both are useful for minutes to days. But every Apple device kept every
mailbox entry it had ever seen alive, these included, so they never expired. Blaine's NAS relay held
194,000 announcements and 208,000 call signals next to 65,000 real posts. It re-read all 475,000
files on every member's poll and every 15-second sync with a sibling relay, one `stat` per file, on
the threads that serve requests. That cost 130–250 % CPU with almost no network traffic.

A sibling that kept its own copies alive made it worse: whatever the NAS deleted, the next sync
brought back. 30,000 announcements up to 2½ months old came back in one evening, none of them new.

What changed:

- **Announcements and call signals now expire on their own schedule.** A relay keeps the newest
  4 announcements per relay per circle, plus any from the last 2 days. Call signals go after an
  hour. Keeping an entry alive no longer applies to either kind, a sibling no longer re-sends what
  would only be deleted again, and posts, DMs and invites are untouched. On the NAS's own key list
  this removes about 400,000 entries (~5 GB) and keeps every post. The first hourly sweep after the
  update does it and logs `▸ mailbox sweep: N superseded relay announces / stale call frames removed`.
- **Listing the store is cheap.** A relay remembers each folder's file list and re-reads a folder
  only when it changed (one `stat` per folder instead of two or three per file). This work also
  runs off the request threads, so a big listing no longer stalls other requests.
- **Apple apps keep only posts alive.** Announcements, call signals and invites are no longer
  included in that refresh.
- **Busy circles' posts stay alive on other relays again.** That refresh was sent as one request,
  and a circle with more than about 2,500 entries went over the relay's 256 KB limit and was
  refused. Its posts were then never refreshed on any relay except the device's own. It is now
  split into requests the relay accepts.

### Fixed — Android 15+: Haven crashed after "Stay connected" had run for about six hours

Android 15 gives a background-sync foreground service about six hours a day. When that runs out it
calls the service's `onTimeout(startId, fgsType)` and kills the app if the service hasn't left the
foreground within seconds (ForegroundServiceDidNotStopInTimeException, seen in Play vitals). Haven
only handled the older one-argument `onTimeout`, which Android calls for a different kind of
service, so the stop never ran. It now stops cleanly and the periodic sync takes over.

Two related fixes: a call (or screen share) no longer holds the background-sync type at all on
Android 15+, so a call keeps its microphone even after the daily budget is used up; and when the
budget is already spent, a restart that Android refuses now stops the service instead of leaving it
half-started (which ended in a different kill a few seconds later).

Verified on the Android 15 emulator with the budget shrunk to 8 seconds: the old code reproduces
the crash; the new code stops cleanly, survives a refused restart, and keeps a call's microphone
past the limit (`ConnectionServiceTimeoutTest`, in the `android` gate suite).

### Changed — Android: the release build is shrunk and obfuscated (R8)

Play Console rated Haven's Android code at 0% obfuscation (its threshold is 25%, with a deadline of
February 2027). Release builds now run R8: the DEX shrinks from 54 MB to 6 MB, and the arm64 APK from
104 MB to 58 MB. About 88% of classes are renamed, including about 96% of Haven's own. The Rust core is
reached through JNA, the UniFFI bindings and one JNI entry point, and all three look classes, fields and
methods up by name. `android/app/proguard-rules.pro` keeps exactly those names, and each rule says which
lookup it protects. CI uploads the R8 mapping with every Play release, so crash reports show real names.

A minified build only fails when it runs, so the release gate now runs one. The new `android-minified`
Soren suite builds release's exact R8 configuration (debug-signed, under its own app id) and runs
`MinifiedSmokeTest` on an emulator: onboarding and identity creation, the feed, a text post and a photo
post, settings, the offline demo dataset, a DM, and a call that starts, floats in picture-in-picture
and ends. It also runs `ConnectionServiceTimeoutTest`, then fails on any R8 error in the app's logcat.

### New — Android: calls continue in picture-in-picture

Leaving Haven during a call (Home, a notification, another app) now shrinks the call to a floating
window instead of hiding it. The window shows the other person's video, or their shared screen as
16:9, with no controls. Expanding it returns to the full call screen, even if the call was
minimized when you left. If the call ends while it's floating, the window closes. A ringing call never
floats. Uses auto-enter on Android 12+ and the Home-press fallback on Android 10–11.

### Improved — Android: pictures are decoded at the size they're drawn

Feed, profile, story and attachment tiles all used to decode photos to a fixed 1280 px edge, whatever
their size on screen. A 44 dp attachment chip or a 56 dp story ring held a bitmap of about 1000 px.
Video tiles held the clip's full frame (8 MB for 1080p). Each tile now decodes for its own measured box
and crop mode, and video posters are scaled by the decoder. Display-only images become hardware
bitmaps, so their pixels stay in graphics memory instead of the app's heap. Feed photos are also
sharper: power-of-two sampling used to drop a 1080 px photo to 540 px on a 1080 px-wide card.

### Fixed — Android: edge-to-edge on Android 15+

`androidx.activity` is now 1.10.1, whose `enableEdgeToEdge()` no longer calls the window bar-colour
setters that Android 15 deprecates (Play flagged the old version). The themes no longer set
`statusBarColor`/`navigationBarColor`. Several screens drew under the system bars: onboarding's logo
was under the status bar, the call screen's Minimize button and name were too, and the share sheet's
title, Cancel and Send sat under the status and navigation bars. All of them are now inset.

### Fixed — Android: demo mode could crash on launch

The demo dataset (used for store screenshots and now the minified smoke test) could read the engine
before its off-main start finished, which crashed the app. It now waits for the start to finish.

## 2.0.0 — release candidate 6 (2026-10-03)

Soren release gate green (all 11 suites; e2e 457/0).

### Fixed — every platform: a newly added relay could take up to three minutes to start serving your friends

A relay only serves you once it has your devices' signed list, and only serves a friend once someone
already in the circle has told it who the members are. Haven sent both on a timer: your device list
every 2–3 minutes, the member list at most every 10 minutes per circle, even when the relay was
new. So after you or a friend added a relay, it refused you for whatever was left of that timer —
1¾ to 3 minutes in our tests (the rc.3 → rc.4 "slowdown" was the timer's phase, not a code change).
Haven now introduces itself to a relay a second or two after it joins a circle, whether you added
it, a friend announced it, another of your devices synced it, or you made it the default for all
circles. It sends your device list first, then the circle's members.

## 2.0.0 — release candidate 5 (2026-10-03)

Soren release gate green (all 11 suites; e2e 457/0).

### Changed — posting to your circle no longer asks you to confirm

On iPhone, iPad, Mac, Android and the desktop app, Post sends straight to your circle. The "Post to
everyone?" check and the audience menu above the composer are gone; the composer still names the
circle a post goes to, and the button still says **Post**. To write to just one person, use Message
on their profile or in the circle's member list.

### Fixed — iPhone, iPad and Mac: a friend's relays could take minutes to start sharing posts

When you host a relay in the app, Haven tells every relay a circle uses about the others, so they
copy new posts between themselves. A relay only accepts that from someone it already counts as a
member, and on a newly added relay your membership usually arrives a few seconds after the relay
itself. Haven sent the introduction once, and if it came too early it waited about five minutes
before trying again — so a post written to one of a friend's relays reached their other relay
minutes late (2 minutes in our tests, up from a few seconds in rc.3). Haven now keeps
re-introducing the relays every 15 seconds until each one accepts, easing off to once every five
minutes for a relay that is still saying no ten minutes later. Android and the desktop app already re-sent the
introduction on every sync, so they were not affected.

### Fixed — iPhone, iPad, Mac and Android: a photo could stay missing after a clashing download

The same race the desktop app had in rc.3. Several parts of the app can start downloading the same
small preview or thumbnail at the same moment, and a file being rewritten could be read while it was
still half-written — so the copy looked broken, and the item was skipped until the app restarted (on
Android it was skipped across restarts, too). Downloads of the same item now run one at a time, media
files are always written whole before they replace the old copy, and an empty reply from a relay
counts as "not there yet" rather than "broken". On Android, items already skipped because of an empty
copy are released and downloaded again.

On the desktop app, an item that was skipped this way is now tried again as soon as its author puts a
fresh copy back, instead of waiting for a restart.

### Fixed — Mac: quitting Haven left its tunnel running

Quitting the Mac app while it hosted a relay could leave its bundled `cloudflared` tunnel running
in the background after Haven had exited, still holding a public address for a relay that was gone.
Haven now shuts its tunnel down when it quits, kills it if Haven crashes, and on the next launch
cleans up any tunnel an earlier run left behind (for example after a Force Quit). The cleanup only
touches Haven's own helper — never another app's `cloudflared` or one you run yourself.

## 2.0.0 — release candidate 4 (2026-10-03)

Soren release gate green (all 11 suites; e2e 457/0).

### Fixed — the iPhone no longer heats up after loading history

After **Load history from your relays** brought in hundreds of photos and videos, the phone kept
downloading them all over again from the very relay it had just got them from — just to check the
relay still had them — and re-uploading copies to your other relays, so it got hot and stayed hot.
Now a photo or video downloaded from a relay is remembered as being on that relay, checking whether a
relay holds something no longer downloads it, and copying media you didn't just post to your other
relays waits until the phone is cool and goes a few at a time. Same fix on Android and desktop.

### Fixed — your recovered posts showing "not backed up"

Posts brought back by Load history could show the orange "not backed up" cloud on your profile even
though the relay held everything, and the same post could show the pink check in the circle feed. The
cloud now reflects what your relays actually hold, and updates as soon as that changes.

### Fixed — a Mac hosting a relay freezing at high CPU

A Mac (or desktop) hosting a relay with a large library could beachball at 150% CPU, especially while
another device ran Load history. Each time Haven reconnected to the circle's relays it rescanned the
whole relay library before the window could respond again, and a stream of relay updates made it
reconnect every few seconds. The cleanup scan now runs in the background, reconnects are spaced at
least a minute apart, and relay details that haven't changed are no longer re-saved on every update.

### Security — networking and TLS libraries updated

The peer-to-peer networking library (iroh) moves from 1.0.2 to 1.3.0, which brings steadier relay
reconnects. The same update patches published advisories in the TLS library (rustls), the HTTP/2
library a relay serves with (h2: a denial-of-service via empty data frames — relevant to any relay
reachable from the internet), the XML parser (quick-xml) and two smaller libraries. Relays on the
release-candidate channel pick this up on their own.

## 2.0.0 — release candidate 3 (2026-10-03)

Soren release gate green (all 11 suites; e2e 455/0, including the new `relayhistory` step).

### Added — load history from your relays

Settings ▸ Devices ▸ **Load history from your relays** pulls every post, photo and video your relays
still hold — including ones you posted from your other devices — onto this one. It shows circles, posts
checked and media progress, can be cancelled at any time (running it again picks up where it stopped),
and ends with an honest summary: "Added N posts and M photos and videos." Relays drop posts nobody has
touched for about 30 days, so very old posts may no longer be there. It never uploads, re-shares or
sends notifications; it's off over satellite, downloads previews only on mobile data or Data Saver, and
pauses media downloads if the phone is very hot. On iPhone, iPad, Mac, Android and desktop.

### Fixed — posts that were marked seen but never loaded

A post that arrived before this device had the key to open it was set aside and marked "seen". The
holding area kept only 512 posts, so a busy circle could push older ones out and they were never
fetched again. Loading history now tracks what was actually loaded, separately from "seen", and
leftovers sealed under long-retired keys are dropped instead of crowding out ones about to open.

### Fixed — desktop: a photo's preview could stay missing for the whole session

When a post arrived, the desktop app could start downloading the same small preview two or three
times at once. One download could catch another mid-write, read an empty file, decide the stored copy
was corrupt, delete it and stop retrying until the app restarted — so a post sent over a satellite or
other very slow link showed no preview until the full photo arrived. Downloads of the same item now
run one at a time, files are written atomically, and an empty reply counts as "not there yet" rather
than "broken".

## 2.0.0 — release candidate 2 (2026-10-02)

Follow-ups from rc.1 testing. Soren release gate green (all 11 suites; e2e 442/0).

### Fixed — the iPhone no longer runs hot

Measured on a real iPhone: every sync rewrote a ~22 MB "already seen" list in full and re-exported the
~55 MB app state 2.5 s after each burst of incoming posts, and a 1.2 MB settings file was rewritten
constantly. The seen list is now append-only, the state export is paced by its size (≥27 s for a large
account; your own actions still save immediately), and large per-media data moved out of the settings
file. The desktop app gets the same append-only seen list.

### Fixed — up to tens of gigabytes of leftover video freed

Videos you picked, dropped in or recorded for stories were never deleted after they were processed —
one phone held 49.5 GB of them. They're now removed once used, and a sweep on launch clears anything
older than a day. Media from before the app's rename is moved into the current store first, then the
old folder is removed.

### Fixed — calls survive a stuck audio system

If the phone's (or Mac's) audio system stops responding, starting or ending a call used to crash the
app. Haven now checks audio first, keeps the call going with video and screen share, shows "Audio isn't
available — trying again" with Retry, and turns audio on as soon as it recovers.

### Fixed — a crash on incoming call notifications

iOS terminates an app that gets a call notification without showing the incoming-call screen. Haven
skipped that for a call it already knew about (the invite often arrives before the notification). Every
call notification is now reported; ones that shouldn't ring are reported and ended at once.

### Added — cancel a device-to-device transfer

Moving your history to a new iPhone or Mac can be cancelled from either device ("Cancel transfer" on the
banner and in Settings ▸ Devices). Both devices stop, nothing already copied is lost, it won't resume on
its own, and you can start again any time.

### Fixed — fewer wasted re-uploads

iPhone and Mac checked their saved photos the way Android stores them, flagged every one as unreadable,
re-encrypted their own media and asked friends' devices to re-upload theirs. The check now matches how
Apple devices store media.

### Fixed — Android: linking a new device never freezes setup

Linking this phone to an existing account during first-run setup now runs in the background with
progress, an error message and Retry.

## 2.0.0 — release candidate 1 (2026-10-02)

Haven 2.0 is a reliability and performance release built from field reports: a phone getting hot
on a call while it streamed media to a friend, sync progress that never moved, Android screen share
that froze the call, new friends taking minutes to connect, and family posting private things to the
whole circle without realizing it. It also brings friends who each run their own relay into the
automated QA suite, which found and fixed several relay-mesh bugs. Everything below is covered by the
Soren release gate, including new cross-device e2e steps (`relayfirst`, `newfriend`, `screenshare`,
`callgate`, `audience`, `launch`, `responsive`, `progress`, `multirelay`).

### Fixed — nothing you write is lost when the app is closed

On iPhone a new post appears at once but is only sent after the state it depends on is on disk, and
circle, DM, approve, block and delete actions save immediately. Android and desktop now write their
state atomically (temp file, fsync, rename): a kill mid-write used to be able to wipe the account
state. The circle's group-key tree is now saved too — after a kill, a creator could start a second,
competing key history and friends stopped being able to read new posts. Key and tree state is always
on disk before the envelopes that depend on it leave the device, and a device that briefly sees a
stale branch now converges on the circle's agreed one.

### Fixed — no more silent-push storms or idle churn

A relay host re-offers already-seen control messages on every poll; each one was being forwarded to
your other devices with a silent push — thousands an hour. Only real changes now fan out or push.
Relay announcements are stored once per relay instead of a fresh copy each time (one relay held 194
copies of the same announcement). Android no longer rewrites its relay table on every successful
request, which caused the long disk stalls behind several Android freezes.

### Fixed — Android stays responsive

Engine start-up, call handling, screen-share start/stop, resume-time sync and every engine read during
drawing moved off the main thread; the engine boots on its own thread the moment the app opens (first
feed in ~6 s on a loaded emulator, down from never/33 s). Two Android crashes from relay lists being
changed while read, and one from a call being torn down twice at once, are fixed.

### Fixed — relays that work together

A member removed from one circle is revoked only for that circle; relays pull fresh posts from each
other promptly (newest first, one sync loop per sibling, immediately when introduced); an expired post
can't be revived and copied back; a relay that is down isn't hammered; a hosted relay comes back on its
usual port after a restart; and the desktop's network requests can no longer hang for hours.

### Fixed — satellite links

Full-size photos and videos stay held on a satellite (ultra-constrained) link — including the copies a
phone sends to your own other devices — while previews still go out, and the held originals follow as
soon as the link improves.

### Changed — your relay does the heavy lifting for photos and videos

Media is queued for upload to the circle's relay **before** the post is broadcast, and freshly
authored media jumps the upload queue. When a friend asks the author's device for media the relay
holds (or is about to), the author answers with an "it's on the relay" hint instead of streaming it;
direct device-to-device streaming to friends only happens when a circle has no relay. Missing media
is requested from the author first, not from every contact at once, and thumbnails, posters and
previews follow the same rule. Android serves media from a file stream instead of loading whole files
into memory. (Apple, Android, desktop.)

### Added — heavy work pauses during calls, heat and Low Power Mode

A shared heavy-work policy suspends big background transfers, full-size prefetch, backfill and
history handoff during any Haven call, a phone/FaceTime/VoIP call (CallKit observer on iOS, audio
mode on Android), serious thermal state, and Low Power Mode / Battery Saver — and resumes them when
the condition lifts. Your own new uploads to the relay continue at low concurrency so friends aren't
kept waiting.

### Added — it's always clear who sees a post

The composer shows exactly who a post reaches ("Everyone in *Circle* · N people"), the send button
says **Post**, and the first post in each circle asks once — "Post to everyone" or "Send privately
instead…", which carries the draft into a private message. Replies are labelled as visible to the
circle, and profiles and circle member lists have a **Message** button. (Apple, Android, desktop; all
nine languages.)

### Fixed — new friends connect in seconds, not minutes

Ticket relays are adopted into your default circle at accept time and polled immediately (iOS filed
them under a bootstrap circle it never polled); invite hints are dialled concurrently before the
account id; the core parks an epoch key commit that arrives before its sender is a member and replays
it once they are, instead of dropping it; approving a friend enrols them on your relay (including a
relay you host yourself), re-announces it, and wakes their device; a fast poll runs during the
handshake; dial back-off is forgiven when you add or approve someone; and a new friend's relay that
refuses uploads until you're approved is retried on a short, flat hold instead of a back-off of up to
an hour.

### Fixed — Android screen share reaches the other side

Capture now waits for the media-projection foreground service to be running (Android 14+ refused it
before), is scaled to at most 1280 px on the long side with a 2.5 Mbps cap, renegotiates safely, and
also rides the relay (hairpin) fallback. Consent runs in its own task so choosing "A single app →
Haven" no longer cancels itself. Every client now tells a screen stream from the camera by stream id,
so a shared screen can't overwrite the camera tile — the "frozen video" on iPhone, and a silenced
peer on desktop.

### Fixed — calls on a busy or misbehaving audio device

Ringtone and ringback start off the main thread, so an audio output that hangs (seen with a virtual
output device) no longer freezes the app for 15–30 s and times the call out. The desktop re-sends a
call invite until it's answered, like the phone apps, so one lost invite no longer means the other
side never rings.

### Changed — faster launch, smoother app

The feed paints before private conversations finish warming up; the active circle is remembered and
fetched first; mailbox polling runs circles, relays and key fetches concurrently. Incoming media is
hashed, written and posterized off the main thread; thumbnails decode off-main; feed lists are built
once per change; screens observe only what they show; the story viewer no longer redraws 20× a
second; taps jump ahead of background work in the engine queue; and saves are skipped when nothing
changed (no full-state saves while idle). In the Rust core, bundle/history sealing, media crypto and
received-envelope verification/decryption now run outside the engine lock (a 2,000-event bundle held
it 555 ms, now well under 1 ms), and the desktop coalesces saves instead of re-saving on every frame.

### Fixed — sync status tells the truth

The sync pill shows real counts ("Sending 2 of 5", "Syncing 3…", "Retrying (1 waiting)"), ignores
background upkeep, and Android's "Syncing" badge works. Download spinners stay up until the bytes
land or progress truly stalls, count direct transfers too, and never flip to "No longer available"
mid-transfer. History handoff shows counts on both phones and says so when the other device doesn't
answer.

### Fixed — friends who each run their own relay

Sibling relays now replicate only the circles they serve (sharing one circle had mirrored a friend's
private-circle and DM mailboxes onto your relay), and media is tagged with its circle so private
photos and videos stay on that circle's relays. Removing a member revokes them on the circle's
relays; a rotated relay token is re-learned; two relays can no longer silently share one port;
stopping a hosted relay actually closes it (including for connected members); an expired mailbox
entry can't be revived by a member's touch and copied back by a sibling; and re-announces of a relay
that's down no longer send every device straight back to it. The desktop reaches parity (token
re-learn, revocation, learning a relay added on another device within seconds).

### Added — the relay keeps itself up to date

`haven-relay` can update itself from **signed** GitHub releases (`--auto-update off|stable|rc`,
Docker default `stable`): Ed25519 signatures over version + asset name + SHA-256, verified against
keys built into the relay; a new version must pass a health check or it is rolled back and never
retried; Docker updates persist on the data volume and the node id never changes. Also: a Docker
HEALTHCHECK and supervising entrypoint, a disk guard that refuses new uploads before the disk fills,
store-wide cleanup of stale partial uploads, and bounded HTTP memory. Release CI signs every relay
asset and refuses to publish unsigned.

### QA — a stronger automated gate

The e2e fleet's desktop now runs an optimized `qa` build profile; the Android QA channel moved off
shared storage into the app's private files (no more stale dumps); the emulator boots cold with public
DNS and recovers a dead network or package manager; each run builds its own worktree's apps; and new
iOS/Android UI tests cover the audience flow and the sync pill.

### Fixed — Apple: the feed banner, call header, "You" and "My Circle" now follow your language

Several labels were built as plain strings in code, which SwiftUI does not translate, so they
stayed English in every language: the feed's connection line ("Connected · internet", "Offline —
posts sync when you reconnect", "Online — looking for your circle…"), the call header ("Calling…",
"Connecting media…", "3 participants", "Couldn't start audio"), "You" on your own stories, posts
and comments, and the default circle's title "My Circle" (its name on the wire stays as it is — only
the on-screen title is translated). All now come from the string catalog in the eight other
languages.

### Store — App Store screenshots captured in all nine languages

The iPhone and iPad App Store sets had been uploaded as the English captures in every locale, and
French and Simplified Chinese had no sets at all. `apple/Tools/capture_screenshots.sh` now captures
all seven scenes per locale on dedicated simulators (`HAVEN_SHOTS_UDID_IPHONE` /
`HAVEN_SHOTS_UDID_IPAD`), and its macOS leg loops the same locales (`CAP_LOCALES=big8
./Tools/capture_screenshots.sh mac`) instead of producing English only. The Mac leg also stops
killing any installed Haven (it now kills only the harness binary, finds the window by PID, and
refuses to run while another Haven is open). The screenshot demo's call now reads as connected. The
website's localized renders were refreshed from the new captures.

### Docs — the website's front page is a short magazine now

`web/index.html` (wemiller.com/apps/haven) drops the feature spreads, pull quotes, privacy and
security card grids, relay teaser, stat row, pricing card and the seven-card download grid for:
one promise, one download button that adapts to the visitor's device (label now translated),
four stories with localized renders (feed, story, thread, call from `apple/screenshots/iphone-6.9`
in all nine languages; the Windows laptop from `desktop/screenshots/windows`, English until a
localized capture exists), one trust beat, a six-question FAQ with the EU/France note last, and a
closing button with every other platform as one quiet line of links. Linux and Steam Deck links
still resolve from the latest GitHub release's assets — and no longer pick the relay's `.deb`
(it sorted first) over the desktop app's. The honest-limits and security detail lives on in
`docs/` and the FAQ. `web/i18n/i18n.js` is synced with the portfolio's runtime so renders swap
per language via `web/assets/screens/manifest.json`.

## 1.8.11 — 2026-09-23

### Fixed — Android: you can see yourself on a video call again

The mirrored corner self-preview was drawn but never visible. Every WebRTC renderer is its own
`SurfaceView`, and the full-screen view of the other person was composited over the small one.
The preview tile now renders as a media overlay above the remote video. The local camera track
is also Compose state now, so a preview that composed before the camera came up rebinds when it
does, instead of staying attached to nothing. With the camera off, the tile shows a camera-off
glyph instead of an empty black chip.

## 1.8.10 — 2026-09-22

### Fixed — moving to a new iPhone keeps your identity, and your feed survives identity switches

Restoring an iCloud (or encrypted Finder) backup onto a new iPhone came up signed in, but as a
**brand-new identity**. The account key lives Secure-Enclave-wrapped and device-only, so it never
made the trip — while the "onboarded" flag, the old feed file and even the old phone's device key
(a plaintext UserDefaults mirror) did. The app read the missing key as a fresh install, minted a
stranger, skipped onboarding, merged the old account's feed into it, and ran on the old phone's
device id.

- **Device-backup escrow.** A second copy of the account key is kept in a keychain item that is
  migratable but never iCloud-Keychain-synced (`kSecAttrAccessibleAfterFirstUnlock`,
  non-synchronizable), so it moves only when a whole backup is restored. A restored phone now
  adopts it and re-wraps it into its own Secure Enclave: same account, same feed, its own new
  device key. On by default (Settings ▸ Identity & backup ▸ "Include in device backups"); the
  trade is that a forensic keychain extraction of an unlocked phone yields the seed, and the iCloud
  copy is end-to-end only with Advanced Data Protection. Existing installs plant it once after
  unlock, off the launch path. It also rescues an encrypted backup restored to the *same* phone,
  which brings the wrapped seed back without the Enclave key that opens it.
- **Restore detection.** A random install sentinel in both a device-only keychain item and
  UserDefaults tells "restored onto a new device" apart from a reinstall. A restore drops the old
  phone's device key mirror, linked-device credential and seedless enrollment. Without an escrowed
  key (an older backup, or opted out) the phone no longer pretends: it shelves the restored feed
  under its owner, drops the stale roster, and opens on Welcome with Link / Move offered.
- **Each identity keeps its own feed.** Switching identities moved the feed into one
  `haven-feed.prev.json` slot that the next switch overwrote and nothing ever read — so switching
  back came up empty, despite the dialog promising otherwise. Feeds are now shelved per identity
  and come back on switch. A feed an older build set aside can be merged back from Settings
  ("Recover earlier posts & messages"); the stray identity's own keys, roster, profile card and
  circle membership are stripped first so they can't displace the real account's.
- The iCloud toggle said the active key was backed up; it only ever covered past identities (and
  `saveSeed`'s `synced` flag was ignored). It is now labelled for what it does, and the docs no
  longer describe a passphrase that never existed.

### Fixed — a new or restored phone gets your whole history, without both phones staying open

A new device got history in small chunks and only while both phones were open and awake: one
push of the posts the old phone had authored, then the newest 6 envelopes per circle every
5 minutes with no cursor (skipped when the phone was even slightly warm), and relay copies sealed
under keys the new device never held. For a big, old account that meant days of babysitting.

- **History handoff through the relay** (`HistoryHandoff.swift`, docs/MULTI-DEVICE.md). The new
  device leaves a request on the account's private relay lane and wakes its siblings (silent push
  + frame 36). Any device holding the history uploads it there in pages — newest first, round-robin
  across circles, friends' posts and DMs included — resuming on every wake it gets, including an
  idle-time background processing window. The new device downloads and ingests pages whenever *it*
  runs. Neither has to be open, and they never have to be awake at the same time.
- Requested automatically on a restore onto new hardware, a transfer-code link and seedless
  enrollment; any device can ask from Settings ▸ Devices ▸ "Get full history from my other
  devices".
- Core: `export_history_page` (all members' events, cursor + count returned). Paged exports now
  select by time, not position, and never split a timestamp tie across pages — the events vector is
  in arrival order, so the old positional "newest N" could skip events permanently.

- **It now actually transfers, and shows progress** (rc.2). Proven end to end on two simulators
  through a local relay (1,200 posts, 10 pages, about a minute from link to done). rc.1 had two
  bugs that the real run exposed:
  - The new device's pages were **unopenable**: in a circle whose members are all current, the key
    commit is sealed to known DEVICE ids only, and the old device had never seen the new one. The
    request now carries the new device's account-signed roster; the source union-merges it (seed
    holders) before exporting, so every page's key commit includes the new device.
  - The new device was **refused on its own account lane** for up to five minutes after linking —
    the relay only admits devices named in a verified roster, and the roster publish waited for
    its timer. The request now publishes the roster first (and waits for the relinked engine).
  - Progress: a banner over the feed on both devices ("Bringing over your history — 340 of 1,200
    posts and messages", "Sending history to your new device") and the same bar in Settings ▸
    Devices. Manifests carry the total (`history_event_count`) so the bar is real.
  - An open device checks for requests every minute (was three). A failed roster HTTP put now logs
    why instead of silently backing the URL off.

- **Photos and videos come with it** (rc.3). rc.2 moved every post but left the media to the old
  lazy per-post fetch, so a restored phone showed history full of grey tiles. Now each handoff page
  names the blobs its events carry (photos, videos and their thumb/preview/poster/original
  companions — core `export_history_page` returns them), and the new device fetches them as part
  of the same progress ("… · 57 of 180 photos and videos"):
  - **Device to device first.** While the old phone is awake, the new one asks it directly over the
    existing own-device media stream (mesh + iroh, own-media key) — nothing is copied to a server.
  - **Relay only as a fallback, per page.** When direct makes no progress for 90 s (or the old phone
    is asleep), the new device leaves `history-need/…/<page>`; the old phone uploads just that
    page's media on its next wake — circle-sealed to a FILE and put up in 8 MB chunks, so a large
    video never sits whole in memory — and marks it ready. The new device downloads, opens to a
    file, verifies the content address by streaming, stores it, and blanks the relay copies. A need
    is withdrawn if the page completes directly first.
  - Fixed on the way: a freshly linked device's own-device list stayed empty until something else
    refilled it, so its direct asks went nowhere. Every ingested page now refreshes it.
  - Proven on two simulators through a local relay: 240 posts + 180 media files, direct with both
    awake (no relay copy at all), and relay with the old phone put to sleep mid-handoff (all media
    after it woke, every relay copy blanked afterwards).

- **Big libraries no longer stall, and it resumes** (rc.4). On a real 2,068-item library rc.3 got
  10 items across and stopped:
  - The new phone asked for EVERY blob directly at once (and re-asked all of them every 45 s); the
    old phone tried to stream thousands concurrently and choked. Direct asks are now a moving window
    of 12; the relay fallback takes three pages at a time, never the whole library.
  - The work only ran on the mailbox poll, which stretches to minutes when idle — ~20 s of transfer
    every few minutes. A dedicated loop now runs back-to-back while either side has work, restarts on
    launch/foreground (so a killed app resumes), and gets a background grace period to finish the
    item in hand when the app is switched away.
  - Nothing kept the phones awake, so the old one auto-locked and suspended mid-transfer. Both hold
    the screen on while a transfer is active (derived like a call's hold, never latched), and the
    old phone's banner says to keep Haven open.
  - The relay marks a page's media ready after EACH upload, so downloads start immediately instead
    of after the whole page (often hundreds of MB) is up.
  - A source streaming media directly now keeps its manifest fresh, so the target doesn't mistake it
    for asleep after two minutes and detour through the relay.
  - Proven on simulators at scale: 420 posts / 1,261 media files in ~3 min, surviving the new phone
    being killed mid-transfer and the old phone going away for 45 s (relay took over, direct resumed).

- **Proven on Blaine's real phones** (rc.5): a 1,875-post, 2,293-item library (4.4 GB, incl.
  225 kept-story blobs) finished iPhone 17 Pro Max → iPhone 18 Pro Max, all direct. What the live
  logs found and fixed along the way:
  - A source only counted as busy while actively sending, so after a relaunch it looked asleep,
    stopped its heartbeat, and the target never asked it directly — each side waiting on the other.
    A source now stays active (loop, banner, screen on, 30 s manifest heartbeat) until the target
    marks its request done; abandoned runs expire after three days.
  - The stall test counted finished FILES, so a 130 MB video streaming fine read as "stalled" and
    its page went to a relay that was unreachable. It now counts chunks; direct asks go smallest
    first; the source caps own-device streams at three; a relay page that never starts is pulled
    back to direct after 5 min; a page that stalled stays on the relay instead of flip-flopping.
  - Own-device media now also goes to the handoff target's device id over iroh (the cached roster
    lagged the new phone), and the mesh rate cap lifts 256 KB/s → 3 MB/s while a handoff runs.
  - rc.3 queues had put every page on the relay; pages the source hasn't started are reclaimed for
    direct. Relay pages are served in page order. rc.3-era ready markers without `complete` count
    as complete.
  - Kept stories: their media (snapshots, no live event) now rides a media-only page.
  - DEBUG `HavenLog` echoes via NSLog so `devicectl --console` shows it on a real device.

Not yet: Android and desktop neither request nor serve the handoff (they ignore frame 36).

### Fixed — Android: photos in posts older than a week never loaded

A friend on Android saw media on the newest few posts and a permanent "loading" on everything
older. The background media sweep skips FULL-size media for posts older than a week (a rule meant
for bulk archive imports, keyed on the post's own date), on the promise that it "downloads when it
is actually opened" — but on Android nothing fetched a photo on screen (only videos and file
downloads did). iOS has always requested media when a tile appears. Android now does too: a photo
placeholder (feed, grid or viewer) that comes on screen without its bytes asks for them — relay
first, then a direct ask to peers — throttled to once a minute per ref (direct peer asks capped at 8 per 20 s so a fast scroll can't
burst at friends' phones), and never for media the user deliberately removed from the device.

### Fixed — hundreds of silent pushes to a circle while a friend browsed old posts (iOS + Android)

When a friend's phone reports it can't get one of your photos, your device re-uploads it — and the
upload lane then announced it to the WHOLE circle as if it were a brand-new post: a silent push to
every member plus call-lane frames to all their devices, per blob. The "just posted" test looked at
when the upload was queued, not when the post was made. Seen live as 1,000+ pushes from one phone
during a transfer. Now only a post made in the last 10 minutes is announced; the asker is still
answered on its own path.

## 1.8.8 — 2026-09-12

On the App Store this release also carries 1.8.7's work below: 1.8.7 was tagged and shipped to
Play, Linux and the Microsoft Store, but Xcode Cloud never produced a build for it (the submission
died on a 500 from App Store Connect), so Apple skips the number rather than waiting on it.

### Fixed — in the full-screen viewer, the song chip is off the page dots and a zoomed photo follows your finger

Two things the new song chip landed on, both on iPhone.

The chip and the **page dots** were drawn in the same corner of the screen by two different
things that had never had to agree: the dots come free with the pager and sit in the bottom
centre, the chip is drawn over the top of it in the bottom leading corner, and a song with a
long enough title reached the middle and printed itself across them. The viewer now draws its
own dots — the same ones the feed carousel has always used — in the same stack as the chips,
one row above the other. The collision is not tuned out, it is impossible: they are no longer
in a position to overlap at any title length, on any screen width.

**Panning a zoomed photo** did not follow your finger. It sat still while you dragged and then
jumped to wherever the finger had got to by the time you lifted it, which is a worse feeling
than not being able to pan at all. The cause is that the page lives inside the pager, and the
pager is a scroll view: a SwiftUI drag gesture has to win the touch from that scroll view's own
pan recogniser, and it loses — its updates arrive late and coalesced, and only the final
translation ever really landed. Gesture masking cannot fix that, because the competition is
with a UIKit recogniser that never fails.

So zoom and pan are now a real scroll view, which is how every photo browser on the platform is
built and something the system already knows how to resolve against the pager around it. A
zoomed photo tracks your finger at the display's full refresh rate, with momentum and
rubber-banding, and panning is clamped to the picture — you can no longer fling a photo clean
off the screen and be left looking at black. Double tap zooms to the point you tapped rather
than to the middle. At rest nothing changes: swiping still pages, and a swipe down still
dismisses.

## 1.8.7 — 2026-09-11

### Added — the song keeps playing when you open a photo full screen

Tapping a photo on a post with music used to kill the music. Everything that covers the feed
silences it — a picker, a composer, a viewfinder — and the full-screen viewer went through the same
door, so the one place you would most want to sit and listen to the song paired with a photo was the
one place it stopped. The viewer is not a sheet over the post; it is the same post, bigger. It now
owns that post's audio for as long as it is up.

Page between photos and the song plays straight through. Land on a video that carries sound of its
own and the clip takes the stage — the song ducks under it and comes back on the next photo, without
a tap. A clip that CANNOT be heard takes nothing: "is a video" and "makes sound" are different
questions, so the file is probed rather than guessed from its name, and a screen recording, a
time-lapse or a clip muted before posting leaves the song exactly where it was. The song has its own
mute in the bottom leading corner, naming what is playing; the clip keeps its speaker in the bottom
trailing corner, where the feed's has always been. An explicit tap on the speaker outranks the
automatic duck for the rest of the viewer.

The rule is a table rather than branches in a view body — `ViewerAudioPolicy` in Swift and
`core/ViewerAudioPolicy.kt` in Kotlin, field for field — because it is exactly the kind of rule that
drifts once it lives in two view bodies. Both are covered by test files asserting the same cases,
including an exhaustive sweep of all 1,152 input combinations for the invariant that matters: a
post's song and its own clip are never both audible. Android's viewer applies the same table to its
30-second preview. Desktop still does not play post music at all — no library to drive and no licence
to stream — so it has nothing to keep playing, which is unchanged.

## 1.8.6 — 2026-09-10

### Fixed — a friend loading your media no longer freezes the app

A peer that cannot fetch a blob from a relay asks its origin device directly, and the origin
treats that direct ask as the one signal it has that a stored copy went bad — so it re-probes its
own backup. Working out WHICH circle holds the ref walked every circle's feed, and the throttle on
that walk was per-ref. A friend added on a never-expiring link holds none of your media and asks
for all of it at once, so every ask is a distinct ref and the throttle never fires once.

Each walk then took the one global engine lock and held it for the whole reduce. Measured at 4,000
events in a single circle: 8.327 ms held of an 8.329 ms call — 99.98% of it. `Engine` is documented
"one call at a time" and `FeedStore` alone calls it from 87 sites, so N refs across M circles of
that starves every engine call the interface needs. From the outside it looked like the app locking
up shortly after launch, while a friend — most likely a newly added one — loaded photos and videos.

`activity()` already had the answer and said why: "the reduce runs with the lock released, so a
large history can't stall every other caller (the mac beachball lesson)". `feed()` never got the
same treatment. Both copies now clone out under the lock and reduce with it released, guarded by a
test that measures the ratio rather than a wall-clock threshold. On the client, the circle lookup
remembers its answer instead of re-walking, re-probes are now rate-limited as a whole rather than
only per-ref, and the media request path stats its file once instead of twice.

## 1.8.5 — in development

### Fixed — the Italian story-clip label read the length as text

`%llds clip from %@` takes a number of seconds and a timestamp. The Italian
translation numbered its two placeholders the wrong way round — `Clip di
%2$lld s da %1$@` — so it handed the seconds to the slot expecting text and
the timestamp to the slot expecting a number. Numbered placeholders are read
by their number, not their order on the line, so this was not a display
glitch: the label dereferenced an integer as an object. Every other language
had them the right way round.

### Fixed — tapping "add friend" no longer freezes the app

Opening the invite sheet built its link inside the view body: every evaluation could mint a
post-quantum invite ticket and render the QR image on the main thread, and the body reads that
link twice. On an account with relays — which is every real one — that is seconds of frozen UI and
then the system's watchdog ending the app, which is what "the add friend button crashes it" looked
like from the outside.

The link and its QR now resolve once, off the main thread, and the sheet shows a placeholder until
they are ready. Rolling to a fresh link does the same. Nothing about the link itself changed.

And the test that should have caught it exists now: it walks the real path — Circle, manage circle,
add friend — and fails both if the sheet takes more than eight seconds to appear and if the app is
not still running afterwards. The freeze reproduced as a UI query timing out, which is what a
blocked main thread looks like to a UI test.


## 1.8.4 — in development

### Fixed — the Android QA channel is proven before the run, not assumed by it

`adb push` reports success even when MediaProvider's row for the destination is orphaned and the
bytes never become readable there. The command never reaches the app while dumps keep working,
because the app writes those itself — so the leg looks alive and quietly ignores what it is told. A
release gate lost the entire android call matrix to this: `call_accept` was pushed, the phone rang
for its full sixty seconds, and the driver's log shows only the `dump` ops on either side of it.

The fleet now proves the channel with a round trip before the matrix starts, clears the stale
MediaStore rows if the probe does not come back, and says plainly when the channel is dead so the
run's android results are read as the harness's view rather than the product's behaviour. It is
checked once, up front, on purpose: the driver deletes each command as it applies it, so a
read-back after every write cannot tell "already consumed" from "never landed" — and re-pushing on
that guess would apply a second `call_accept`.

### Fixed — a second QA run no longer guts the one already running

The e2e fleet is a set of machine-wide singletons: one macOS stub, one desktop client, one
emulator, one simulator. The bootstrap's hermetic wipe kills the stub and the desktop **by name**,
so a second run never queued behind the first — it silently ended it. On 2026-09-02 a run lost both
processes within sixteen seconds of each other, with no crash report and no shutdown trace, and
spent its remaining minutes measuring a fleet that was no longer there; the new dump-freshness
check caught it, which is how it was found at all.

Three changes: the suite takes its own lock before it touches anything and a second invocation
refuses with the holder's pid (or waits, with `E2E_WAIT=1`); a stale lock whose process is gone
clears itself. The bootstrap refuses to wipe when another run owns the lock, so running it on its
own is safe too. And teardown kills the processes *this* run started, by recorded pid, instead of
every process wearing the name.

Also: importing the suite no longer runs it. `import('./qa-e2e-full.mjs')` — someone's idea of a
syntax check — created a run directory and started a fleet at module load. `node --check` is the
safe check, and now the mistake costs nothing.


### Fixed — a relay that blinks once no longer takes the desktop app off the air for two minutes

The desktop client reaches a relay over plain HTTP, and a URL that fails to answer is put in a
back-off window so that a dead LAN address doesn't cost a four-second connect timeout on every chunk.
That window was two minutes long, and it started at two minutes on the *first* failure. For a relay
that publishes several addresses this is invisible — the other URLs carry the traffic while the dud
sits out. For the shape most people actually run it is not: a NAS or Docker relay behind one
hostname, a free-tunnel front door, a phone and a laptop sharing a single relay. There the HTTP lane
*is* the relay — a host that speaks only HTTP is never dialled the other way — so parking its one URL
parks the mailbox, self-sync, device hellos and media together. The app isn't slow at that point; it
is off the air.

One refused connect was enough to start it. A laptop opening its lid a moment before Wi-Fi is up, a
relay restarting, a tunnel re-establishing — the first request fails, and the next two minutes are
dark, with nothing in the log that says so. Five of the last eighty cross-device test runs hit it. In
the worst of them a profile edit made on the iPhone took 94.6 seconds to appear on the desktop, while
the same edit reached the other devices in seconds and every step after it converged in 2.5. The
self-sync log read `listed=0` throughout, which sounds like "the relay is empty" and actually meant
"we never asked".

So the back-off escalates now instead of opening at its own ceiling: five seconds, then ten, twenty,
forty, eighty, and two minutes from there on. An address that is genuinely dead still lands exactly
where it used to, about two and a half minutes in, so the connect-timeout-per-chunk this was written
to prevent is still prevented. A one-off transient costs a single heartbeat instead. Measured against
a relay that disappears at launch and comes back two seconds later, the app used to notice 120.1
seconds after start-up and now notices at 10.0 — the same moment a run where nothing went wrong first
reaches its relay. And the parking is no longer silent: it names the URL, how many failures in a row,
and how long the window is.

### Fixed — on Android, a photo in a DM no longer vanishes the day after it is sent

A story reply used to be a resealed copy of the story's own media, so the Messages bubble tried to
spot those after the fact and swap them for "story no longer available" — story media is not meant
to outlive the story. The test it used was "exactly one photo or video, and older than 24 hours."
Nothing in that asks whether the message was a story reply at all. Any ordinary DM carrying a single
photo or clip matched it the day after it was sent, and from then on the picture was gone — no
thumbnail, no tap target, a placeholder for good, for both people in the conversation.

There is no shape to test instead. A story is an ordinary post with the story flag and a 24-hour
retention, so it carries whatever the author picked; the tall 9:16 frame belongs to the story
viewer, not to the media. Checking for it would still miss a landscape story reply and would swallow
every ordinary portrait video, which is 9:16 exactly.

So the guess is gone. Since 1.4.5 a story reply carries a story **link** and no media copy at all,
and that card resolves the real post and says the story expired precisely when it has — guessing was
never what protected the current path. Replies from the few weeks before 1.4.5 now render as the
photo they are, which is what iPhone and Mac have always done with the very same message.
### Changed — the Android build is warning-free again, and the QR scanner keeps the camera buffer it always had

Fourteen Kotlin warnings had collected since the last sweep, and this repo treats them as errors.
Ten were Material's auto-mirroring deprecations: `Chat`, `VolumeUp`/`VolumeOff`, `InsertDriveFile`,
`ScreenShare`/`StopScreenShare` and `HelpOutline` now come from `Icons.AutoMirrored.Filled`, so they
flip in right-to-left layouts the way the rest of the app's chrome already does — `StoryEditor`'s
volume toggle and every back arrow were on the mirrored set already. One asymmetry is worth knowing
rather than hiding: the call overlay's speaker button pairs `VolumeUp` with `PhoneInTalk`, and
Material deprecated only the first, so in RTL that one button's two states mirror differently.

The QR scanner's `ImageAnalysis.Builder.setTargetResolution` gave way to `ResolutionSelector`, and
that one is not a rename. `setTargetResolution` read its `Size` in the target rotation's frame: in
portrait a `1280x720` request became a request for `720x1280`, and the rule was "the smallest
supported size not smaller than that" — which only a tall 4:3 buffer can satisfy. The scanner has
therefore never analysed 720p frames. Measured on the API 35 emulator, whose camera offers YUV
output at 640x480, 1024x768, 1280x720 and 1856x1392, the analysis stream came out **1856x1392**.
Writing the migration the obvious way — pinning 16:9 next to the same `1280x720` — compiles clean
and quietly hands the decoder a literal 1280x720 instead, which is a resolution cut on every device.
Haven's own invite QR carries a roughly 800-character payload, so pixels-per-module is the margin
keeping it scannable at arm's length.

The selector therefore keeps `ImageAnalysis`'s default 4:3 and lets that same "closest not smaller"
rule choose, reproducing the old pick. Confirmed by building both versions and reading the stream
configuration back off the camera HAL rather than off a clean compile: preview 1024x768 and analysis
1856x1392, identical before and after, with frames reaching the analyzer and no CameraX errors.

The two "condition is always true" warnings in the DM thread were tautologies rather than drift.
`showsStoryCard` is *defined* as `storyTarget != null`, so `&& (storyTarget == null)` and
`showsStoryCard && storyTarget != null` each restated their own neighbour, and `git log -L` shows
both were already tautological in the commit that introduced them — nothing had been checked and
then lost. Removing them changes no behaviour.

Clearing them is what surfaced the vanishing-photo bug above: the heuristic sitting beside those
conditions decided a message was an expired story reply from nothing but "one visual, older than a
day". That was a product decision rather than a warning fix, so it was split out and is written up
in its own entry.

### Fixed — on iPhone and Mac, a connection request no longer blanks out everything older in Activity

The bell's list is a merge of two sources: rows the engine reduces out of your circles, and
app-layer moments that never enter an event log — "someone wants to connect", "you were added to a
circle", "a device was linked". The engine half is fetched incrementally, and the window it asked
for was measured from the newest row in the list *regardless of which half that row came from*.
App-layer rows are stamped with the clock, so one of them moved the engine's window to "the last
hour" — and left it there, because that same row was still the newest one on the next pull, and the
one after that. Every reaction, comment, message and post older than an hour that the list had not
already collected was skipped, permanently. One connection request could empty the bell of
everything that came before it.

The same clamp fired with no connection request in sight. The ingest pass mirrors the newest inbound
item into the list and *then* refreshes from the engine, so a phone catching up after a stretch
offline noted one fresh message and cut the very refresh that was meant to fetch the rest of the
backlog down to an hour.

Activity now tracks what the engine has actually handed it, separately from what the list holds, and
only a completed refresh moves that mark — to an event's own time, never to the clock, so history
that arrives late still lands. The first launch on this build asks for everything once, which fills
back in whatever the old behaviour had already dropped.

### Fixed — the offline harness is genuinely offline on Android and desktop too

The same gap as the Apple one below, on the other two clients, plus one that was worse.

On **Android** the flag was read *inside* the `haven_demo` branch, so asking for an offline run
without also asking for the synthetic dataset did nothing at all — and all it ever gated was the
iroh node. Both Android screenshot scripts pass only `haven_demo`, never `haven_no_net`, so every
capture ran the synthetic cast **online**: the node bound and published this device to the public
discovery service. `haven_no_net` now stands on its own, `haven_demo` implies it (a fictional cast
must never reach a real peer — the rule desktop already had), and it is enforced at the relay HTTP
lane, iroh dials, nearby discovery, relay hosting, S3/pre-signed media, the call hairpin, the
moderation ledger, music search and artwork, and the schedulers behind them.

Android also ran a mailbox poll underneath its own test suite. `HavenApplication.onCreate` schedules
a periodic `SyncWorker`, and that Application is created in the instrumented-test process too — on a
device that carries a real identity and real relay records. `connectedDebugAndroidTest` now runs
under a `HavenTestRunner` that arms the gate before the Application exists, so the whole process is
hermetic by construction rather than by each test remembering.

On **desktop** `HAVEN_NO_NET` skipped `Engine::start` and nothing else, which left every Tauri
command the UI can invoke free to use the relay HTTP lane, S3, the push worker, the moderation
ledger and the iTunes lookups — none of which need a node. Each refuses at its own entry point now.

An offline run also stops asking for permissions to capabilities it has just disabled: the
nearby-devices and notification prompts no longer fire, so they stop photobombing the Play Store
captures the way they did on a fresh install.

Measured on the emulator, same binary, only the flag differing: 60 seconds without it produced
`node started`, `discovery published devices=1` and two `uploadEvent` passes; 120 seconds with it
produced one line, `offline: this process talks to nothing`.

### Fixed — the offline test harness is now genuinely offline

`HAVEN_NO_NET=1` is the flag the UI tests and the screenshot capture run under, and it only ever
skipped bringing the iroh node up. That was never the whole app. The relay **HTTP** lane is a plain
`URLSession` against relay records already on disk — no node, no discovery, no handshake — so a
simulator that had ever carried a real identity kept talking to the world with the flag set. A
captured `HavenUITests` run put hellos on a relay, fanned out to five accounts, and pulled in an
inbound connection request from a stranger's account that raised a live "wants to connect" banner
in the middle of a test.

The leak was structural rather than a missed call site: the timers that drive the fan-out are
re-armed by every foreground transition, which never passed through the launch-time guard at all.
So the flag is enforced where the bytes leave. No relay reports a usable HTTP interface; the raw
relay HTTP primitives refuse behind that; and S3 and pre-signed URLs, the push relay, the
moderation ledger, the WebSocket call hairpin, cloudflared, the hosted relay server, Multipeer
discovery and the notification extension's mailbox prefetch each refuse at their own entry point.
The schedulers that would seal envelopes for a lane that will drop them don't arm either, so a
harness run is quiet and cheap instead of merely doomed.

Measured on the same binary, same simulator, same log predicate, with only the flag differing: 150
seconds under the flag produced zero network lines, where 35 seconds without it produced a hello
fan-out, a relay HTTP PUT and 127 further transport lines. That non-determinism is what turned the
Activity ordering bug above into an intermittent one.

### Changed — Android in-call audio routing now uses the API the platform still supports

The speaker button drove `AudioManager.isSpeakerphoneOn`, which Android deprecated in API 31 in
favour of naming an output device outright (`setCommunicationDevice` / `clearCommunicationDevice`).
Android 12 and newer now take that path; the deprecated flag stays for API 29–30, which Haven still
supports, so both are real shipping code rather than one path and one leftover.

The two APIs are not interchangeable, and the difference is the headset promise. The old flag was a
*hint* the framework weighed against whatever was plugged in, so "a connected headset wins" came for
free. `setCommunicationDevice` is an *override*: naming the earpiece when the speaker is switched
off would have yanked a live call out of a paired headset and into the user's ear. Speaker-off
therefore names the earpiece only when there is no external route to honour, and otherwise clears
the selection and lets the framework choose — the behaviour the old flag had on its own. Hangup now
releases the selected device explicitly, and while still in communication mode, so a route can no
longer outlive the call that chose it and greet the next one.

Verified on the emulator across the e2e call matrix rather than on a clean compile: the speaker
toggle was driven through both routing paths in live calls on both android legs, asserting the route
the OS reports back rather than the app's own flag, and the second leg runs after a full teardown.
One honest gap — the emulator models no earpiece at all (it offers only a loudspeaker), so the
API 31+ *earpiece* selection is the one thing that still needs real hardware to confirm; the pre-31
fallback exercises both directions there, and the suite now says which case it ran instead of
carrying a check that can never pass.

### Fixed — on Android, the call that just ended no longer hangs up the next one

An Android phone could stop ringing for an incoming call about a second after it started, and then
refuse to ring for that caller at all — the caller sat listening to a dial tone that could never
connect. The BYE frame names the session it ends, and every handler is supposed to ignore one that
names a call this device has already left; Android's read that session id with the *signal* parser,
whose legacy branch hands back the caller-supplied fallback — our own live session — for any body
with no JSON after the id. A hangup never has one. So the gate compared the live session with
itself, passed every frame, and was the same as no gate at all.

Hangups are sent three times and relays replay them, so the BYE of the call that just ended lands a
second or two into the next one. Caught in the release matrix: the phone rang at 10:09:26.809,
the previous call's replayed BYE arrived at 10:09:27.697 and tore the ring down, teardown tombstoned
the *new* session, and all thirty-odd invite retransmits over the next 34 s were dropped as "we
already left it". Android now reads the session the frame actually names — what iOS `handleHangup`
and the desktop's `parse_hangup` already do — and ignores a BYE for anything but the live session.

Answering is tightened the same way: `accept()` refuses when nothing is ringing. Picking up a call
that had already gone away (a notification tapped after the caller gave up, or a ring a stale frame
had just killed) used to park the device *in a call* with no session — nobody to send the ACCEPT to,
nothing to negotiate, and only the local hangup button to get out.

### Fixed — the desktop leg stopped fighting itself for its own relay slot

Release QA showed the Tauri desktop leg doing three things the phones never did: its log filled
with iroh net-report lines (2,000–6,000 `QADv4/QADv6` / `reportgen-actor` warnings a run), the
relay kept answering it with *"Another endpoint connected with the same endpoint id. No more
messages will be received"* (63 times in one run), and its QA dump parked for 5–53 s at a time —
which the harness read as posts "received after the budget" and a photo post that took 36 s to
reach anyone. One tree, three causes:

- **Two iroh stacks.** `desktop/src-tauri` has its own lockfile, and it still pinned iroh 1.0.0 /
  noq 1.0.0 — the path-management OOM build the core moved off on 2026-07-10 (iroh 1.0.2, noq
  1.0.1). The desktop had been shipping the crash the phones were fixed for, and iroh 1.0.0 also
  opens every net-report span at `warn`, which the desktop's log bridge prints. The desktop lock
  now pins the exact iroh/noq/netwatch/portmapper versions the core lock does.
- **A second endpoint under the device key.** When the messaging node was down — at boot, or
  during the fabric rebind's stop→start window — `relay_client_for` fell back to
  `RelayClient::connect(device_seed, …)`: a fresh iroh endpoint bound under the SAME key, which
  then stole the relay registration from the real node the moment it came back (the "another
  endpoint" message is the relay saying so), stayed cached so the fight never ended, and ran its
  own net-report loop — a full QAD + HTTPS probe of every relay every ~20 s per extra endpoint,
  which is what the storm was. Measured: one endpoint = 3.2 reports/min; the e2e leg ran at
  5–7.4/min. With no node up the client is now simply not minted this tick (no backoff, no clone),
  and the rebind clears the client cache again once the new node is live.
- **Roster verification held the locks.** A self-sync pass re-verifies every contact's device
  roster (an ML-DSA check per device), and it ran (a) inside the engine lock and (b) on desktop
  inside the prefs lock too — so the feed, DM threads, the profile and the QA dump all waited for
  the whole apply. In a debug build under a loaded host that was the 16–53 s dump. The core now
  decodes and signature-checks a roster with no lock held (`ingest_roster_wire`, the mailbox arm
  of `receive`, `ingest_device_roster`) and only the version check + store run under the lock;
  the desktop ingests synced rosters before taking prefs, and warns when a pass's rosters took
  over a second. (Every platform gets the shorter engine hold — the Apple side measured 1.4–1.9 s
  of it per foreground sync in 1.8.3.)

The desktop QA dump also names where its time went now (`feed=…ms dms=…ms meta=…ms diag=…ms
write=…ms`), times its 5 s heartbeat like an op — a 19 s heartbeat used to park the next command
silently, which is where most of that 36 s photo post went — fetches the circle list once and
answers each `media_present` stat once per dump. That breakdown is what found the last holder:
with the rosters out of the way the feed still parked 17–49 s behind single `receive()` calls,
because the e2e desktop is the only leg of the fleet running the Rust core UNOPTIMIZED (Android
links a `--release` `libhaven_ffi.so`, the Apple apps the release XCFramework), and one key/tree
commit's ML-KEM decapsulations under the engine lock take that long at `opt-level = 0`. The
desktop's dev profile now optimizes the core and its crypto crates (the app crate itself stays
unoptimized), which is also where "desktop converges on a materially longer cycle than the mobile
legs" came from. And the engine lock itself now carries a hold watchdog on every platform: any
hold over a second is logged with the call site that took it
(`engine lock held 1840 ms by …/lib.rs:7091`), so the next stall names itself.

### Fixed — the e2e harness survives a missing leg

- A leg that never came up (the android emulator missing its boot window) is REPORTED, as
  promised — but the author matrix, the DM matrix and the call matrix still dereferenced it and
  threw, taking the whole run down with every later step unscored and no ledger row. Absent legs
  are now skipped in those loops and scored absent in the call pairs.
- The emulator's cold boot (no snapshot) takes 5–6 minutes on a host that is also building the
  iOS app and the desktop; the bootstrap waited three. Two consecutive release-QA runs skipped the
  android leg while its emulator finished booting a minute after the deadline. The waits are eight
  and five minutes now, still bounded.
- `haven_ffi`'s `bundles_auto_drop_sender_expired_content_after_the_reseal_grace` read the wall
  clock while a parallel rotation test skewed the engine's test clock by days, and flaked (1 of 70
  under load). It holds the shared clock guard now, like the rotation tests.

### Changed — the app never touches the engine from the main thread

1.8.3 fixed the launch/foreground freeze one stack at a time: a stall detector named each place
the main thread parked behind the engine's lock, and each one was moved off. That left the shape
that produced them. `FeedStore` — the SwiftUI layer's store — held the engine handle directly,
and ~175 of its calls still ran on the main actor: every post, comment and reaction sealed its
event on main (a hybrid post-quantum signature each); approving a friend re-sealed the whole
history on main; the circle, member, device-id and DM-thread reads that views paint from fell
back to the engine on a cache miss; and the mailbox drain, roster ingest and media backfill hold
that same lock for seconds. Any of those reads was a lottery against an unfair mutex.

The durable fix is structural:

- **One door.** A new `Engine` actor owns the engine handle; the only way to call it is
  `await engine.run { … }`, which runs on the actor — one call at a time, never on the main
  thread. Nothing else in the app holds a `HavenSocial` any more (`FeedStore`, self-sync, the
  media backup/restore paths, the activity list, the device roster, the demo seeder and the QA
  driver all go through it), so a synchronous main-actor call no longer compiles.
- **A read model.** Views and the other stores read plain value snapshots that engine passes hand
  back: the circle list and every circle's members, each contact's dialable device ids, my
  identity, bundle and signed profile card, per-circle feed snapshots for the DM threads and the
  Messages list, the active circle's sensitive-media set and reports. A cache miss answers with
  what it has and schedules the pass; the pass publishes when it lands, so a view that asked
  repaints with the answer. The boot itself is two engine passes (construct + import + register,
  then the default circle, the superseded-circle heal, the removal reconcile, the crypto switches
  and the first snapshot) with the main actor publishing at the end.
- **Mutations are requests.** A post, reaction, comment, edit, DM, circle change, invite step or
  call frame is a fire-and-forget request whose engine work runs on the actor; the seal, the
  event id the engine derived, the member list and the epoch head come back from one pass and
  the broadcast fans out from those values. Awaitable forms exist where a caller needs the
  outcome (the share-sheet drain, the QA driver, which dumps after each op completes).
- **A tripwire.** In development and QA builds every engine call asserts it is off the main
  thread and crashes with the caller's name if not — so the four-client e2e fleet (all DEBUG) is
  now the proof that nothing slipped back, not just that the features work. Release builds
  compile it out.

`FeedStore` moved into its own file (`FeedStore.swift`); `FeedView.swift` keeps the views.
Measured on a fresh simulator account, demo dataset seeded through the engine at launch: the
one 0.49 s main-thread stall from before is gone, and no engine call runs on main at all.

### Docs

- **The documentation stopped telling people Haven is less secure than it is.** Seed-drop and the
  MLS-style tree layer shipped in 1.0.7. The docs largely did not notice, and eight minor versions
  later they were still describing both as unbuilt — in the present tense, as current fact.

  The public docs page was the worst of it, because it contradicted itself in view of itself. One
  paragraph read "Today a linked device holds a *copy* of your account seed" and called the re-key
  "planned for release 1.0.7 — not yet shipped"; a callout a few elements down the same page already
  said correctly that the re-key "is enabled in 1.0.7 and stages per circle as everyone updates", and
  the features page had said since 1.0.7 that a linked device no longer has to hold a copy. A reader
  could see both halves without scrolling. That paragraph and the doc-card blurb under it are
  rewritten across all nine locales — reusing each language's own already-correct wording from the
  features page rather than inventing new phrasing, because three of them (Spanish, Korean,
  Simplified Chinese) had the stale claim in the *future* tense, promising a re-key that had already
  landed.

  Behind the page, the same framing ran through `THREAT-MODEL.md`, `SECURITY.md` and
  `MULTI-DEVICE.md`, and both design documents — `SEED-DROP-DESIGN.md` and `TREEKEM-DESIGN.md` —
  still opened "Status — design spike, not built … no product code accompanies it" for designs the
  release notes cite by name. That pair is the trap the whole sweep started from: they are what the
  corrected source comments now point at for ground truth, so the files a reader is sent to for
  proof that the code exists were the last ones still denying it. `SECURITY.md` was flatly
  wrong rather than merely dated: it called device revocation "advisory, not cryptographic" and said
  per-message forward secrecy "needs MLS, which is not built". `MULTI-DEVICE.md` carried a "Known
  limitation — revocation is not yet adversary-proof" warning and pointed at the roadmap's
  Outstanding list for a fix the roadmap has filed under Shipped since 1.0.7. `DECISIONS.md` D3 still
  prescribed RFC 9420 via `mls-rs` with nothing marking it superseded.

  Re-dating these would have replaced one wrong claim with another, because the code moved
  underneath them. Every citation was re-checked against the tree instead. `SECURITY.md` named
  `recipients_with_devices` as the function that "always" adds the account key, at a line range that
  is now unrelated code; production has sealed through `recipients_with_devices_gated` since 1.0.7,
  which drops the bare account key once every member is affirmatively capable. The `mls-rs`
  attribution was wrong independently of any timing — there is no such dependency in the workspace,
  and there cannot usefully be one, since every ratified MLS ciphersuite is classical and
  interoperating would cost the post-quantum posture the product exists for.

  One thing nearly got recorded backwards. `SWITCH-FLIP-1.0.7.md` says the 1.0.7 crypto "ships
  **dark** — every switch defaults OFF", which reads as the whole story and is not: all three clients
  perform the enable sequence at launch, and the gate lives in core, so a circle with one un-upgraded
  member stays on the dual-seal path while everyone keeps reading. That distinction — the switch is
  on, the gate decides — is what the corrected pages now say, and it is why the per-circle rollout
  language was already right.

  The honest limits survive intact, because they are still true: activation is per circle, and
  circles predating 1.0.7 have no recorded creator to anchor the tree layer, so they keep
  sender-keys-and-epochs unless their creator offers a successor each member chooses to follow. The
  tree layer's only audit remains the internal adversarial review — `TREEKEM-DESIGN.md` §9 had gated
  a third-party review on flipping the master switch to default-ON, and the switch went first, so
  that review is outstanding and the document now says so rather than leaving a design doc to be
  waved as audit evidence. And a fully compromised **primary** device — the one that still holds the
  seed — is a full account compromise whose remedy is a new identity, not revocation.

- **The source comments were the last holdout, and the most misleading.** Four files still described
  shipped crypto as pending, and two of them instructed the reader to disbelieve the code they sat
  in: `device.rs` said "NO SUCH LINK FLOW SHIPS TODAY" and "do not describe revocation as
  cryptographic", and `DeviceRoster.swift` closed with "Don't let this file's existence imply
  otherwise". `treekem.rs` introduced itself as "**Types + serialization ONLY.** No tree math, no key
  schedule, no signing" — 4,469 lines that contain all three, referenced 101 times from `haven-ffi`.
  `social.rs` credited forward secrecy to `mls-rs`. All four now describe what the code does, keeping
  the caveats that hold: the legacy dual-seal path still is what a mixed-version circle falls back
  to, no engine wiring lives in the tree module, and `PersistTree` really is written by nothing in
  production — kept as an explicit caveat rather than tidied away.

  Correcting those comments left one citation self-refuting. `MULTI-DEVICE.md` opened its
  "receiving on all devices" section with "**This is not MLS.** MLS is **not implemented** … it
  appears only in comments describing future work", and named `social.rs:14-16` and `device.rs:13-17`
  as the proof — the exact two comments rewritten above. The "no `mls-rs` dependency" half is true
  and stays; the section now says what it actually documents, which is the sender-key/epoch path a
  circle uses until the tree layer is active for it.

- **A sweep of every remaining "not built" claim in the docs, which found one wrong rating.** Most of
  that language is honest and stays: the LoRa, satellite, preview-tier and resilience documents
  really are design-only, Tor really was evaluated and declined without product code,
  `DECENTRALIZED-DISCOVERY.md`'s shim really is staged behind a flag that defaults OFF — checked, not
  assumed: nothing in `haven-ffi` or the desktop app references the relay policy — and `MEDIA.md`'s
  recompress-on-receive really is unshipped.

  `WINDOWS-PORT.md` was the exception. It rated desktop sensitive-content blur "**Not built** — no
  classifier *and* no blur", and said a photo an iPhone flags sensitive "renders **unblurred** on
  desktop". Half of that had shipped: the desktop app fetches `sensitive_refs` and draws the
  tap-to-reveal cover, so a flagged photo does blur there. The rating is now **Partial**, which is
  the useful answer rather than the flattering one — there is still no classifier on desktop, so it
  consumes flags an Apple device authors and can never originate one itself. A parity table that
  under-reports a shipped safety feature is the kind of error that gets a gap planned twice and a
  real one missed.

## 1.8.3 — 2026-09-02

### Fixed — the freeze after launch and foreground is gone (and so is the 2 AM watchdog kill)

Field report: Haven locked up for a few seconds right after launch or foregrounding, then ran
silky. A main-thread stall detector in development builds made every freeze name itself, and the
answer was always the same shape: the main thread waiting on the engine's lock while a background
job held it, or doing engine work itself. Every one of those, in the order they were caught:

- **The mailbox drain is sliced.** One monolithic pass re-acquired the engine lock back-to-back for
  the whole backlog, so any main-thread engine touch parked for the entire drain. Now 6 envelopes
  per hold with 3 ms of air between slices — a parked main thread wins the lock within a slice.
- **The upload queue is off cfprefsd.** The retry queue persisted full sealed envelopes into
  UserDefaults on the main actor per enqueue/flush — a synchronous cfprefsd round-trip caught
  blocking main 0.65 s on launch's first enqueue. The queue now lives in an Application Support
  file written by a serialized background actor, with a one-time migration off the prefs blob.
- **Self-sync roster ingest runs off-main, one wire at a time.** Every roster wire drains pending
  epoch events and re-verifies device credentials (ML-DSA key expansion per contact device):
  1.4–1.9 s blocked per foreground sync, and later a single 9.5 s hold of the engine. The loop runs
  off the main actor and holds the engine one wire at a time with air between wires.
- **The relay LIST-delta parse runs off-main.** Tens of thousands of newline-split keys were split
  on the main actor (0.5 s caught).
- **Contact device hints decode once.** The invite-hint dictionary was re-read out of UserDefaults
  and bridged to `[String: [String]]` on the main actor on every send (0.40–0.50 s each); it, and
  the per-DM "cleared before" watermark on the chat-body paint path, now decode once into a typed
  mirror the single writer keeps in step.
- **The engine lock is no longer taken on the main actor during launch or foreground.** The sync
  burst lost the engine's unfair mutex to the launch export and the first drain: 2.05 s in
  `dialTargets → myNodeHex()`, 4.09 s in `handleRelayNode → contactNodeIds`, 0.98 s in `sendIroh`'s
  device-id expansion, 0.49 s in the own-device live-deliver lane. The account and device ids are
  cached once identity is adopted (47 lock-taking reads become string copies); the sync pass
  snapshots its inputs, gathers every engine read in one gated pass off-main and applies on main
  against that snapshot; `sendIroh`, live-deliver, relay announces, the epoch-head publish and the
  held-media probe follow the same shape; and `persist()` is a 2.5 s trailing-edge debounce so the
  launch export runs after the launch reads instead of under them (the mailbox drain keeps an
  immediate export ahead of its seen-marks; backgrounding and identity teardown flush).
- **The engine boot, the launch flush, media backfill and the DM member reads followed.** The
  boot's ML-DSA key expansion ran under the first render (0.83 s); the launch upload flush hashed
  keys and loaded the seen-set on main (0.6 + 0.5 s); the Watch snapshot read every DM's members
  from the engine on every store publish (2.59 s); the media backfill walked feeds on main
  (1.66 s); `SharedStore`'s roster publish/adopt/fetch called the engine from the main actor. All
  of it now runs off the main actor — the boot in one gated pass, circle members from a cache that
  is filled right after boot and kept fresh by the off-main readers — and the media-backup seal
  runs under the same gate as everything else, so nothing holds the engine lock unseen.

Measured on the reporting phone across successive launches: 2.05 s → 0.49 s → **zero** blocked
entries after the first render.

The same parks were the 2 AM background scene-create watchdog kill (0x8BADF00D): the system created
the scene to drain an overnight push, the main thread parked behind that same drain, and it crossed
the 30 s watchdog. One root cause, two symptoms.

### Fixed — a cooler phone

Per-chunk download progress was published on the whole feed store — most of a captured
`1101 publishes in 5 s` — and every publish re-rendered every visible post. Transfer state now lives
on its own small observable that only the media placeholders watch, publishing on change and at
most ~10×/s. Measured after launch on the reporting phone: 7 store publishes and 1 post-body
evaluation per 5 s (from 1101 and 24), and the main thread's share of the first 30 s of CPU fell
from ~55–70 % to ~24 %; the thermal state stayed nominal through every sample.

### Fixed — the Shazam song-credit chip actually works

The chip that names the song playing in a video (`Title · Artist` with the Shazam mark, the video
keeping its own sound) existed only for imported Instagram reels — and rarely even there:

- **Videos you post are now identified.** Nothing you filmed yourself was ever fingerprinted; the
  only callers were the importer and its retry drain. A post or story with an audible video, no
  chosen song and no mute now goes through the same retry queue with no first delay, so the credit
  lands seconds after the post. **Default on**, with *Settings → Song credits → Name the song in my
  videos* as the opt-out — only a short audio fingerprint goes to Apple's Shazam service, never
  the video or the post.
- **Signatures were 0.1 s too long.** Shazam's catalog takes 3–12 s signatures; whole reader
  buffers were appended "until 12 s" and overshot to 12.07–12.15 s, so every query came back as
  error 201 (`signatureDurationInvalid`) in 0.0 s — which the code read as a rate limit and
  retried, for an hour, per post. The signature is now clamped half a second under the catalog's
  maximum, 201 is treated as the deterministic answer it is, and only genuine refusals (202, 500,
  no answer) are retried.
- **Credits reached the wrong feed.** Attaching looked the post up in the *active* circle's items,
  so a credit for any other circle attached to nothing while the queue deleted the entry as done.
  It now resolves the post in its own circle (off the main actor) and keeps the entry when the
  attach fails.
- **Older videos inherit their chip when you play them.** The first time one of your own untagged
  videos (an imported reel included) starts playing, it is scanned — after playback has started,
  off the main actor, through the same one-at-a-time queue — and the chip lands on that row in
  place. A per-post scan ledger (a small file in Application Support) remembers the answer, so a
  clip is fingerprinted at most once for a definitive one and re-asked only after a back-off for a
  transient refusal, a bounded number of times. Other people's videos are never scanned.
- **Settings → Song credits → Rescan imported videos** walks every video of yours that still has
  no chip — the import backlog — through that queue, with a "12 of 81 checked · 9 named" line.
  Manual on purpose: a bulk pass never runs unasked.
- **Import sheet:** "Name the song playing in reels (Shazam)" is its own switch, on by default and
  needing no Apple Music authorization, separate from the opt-in "Suggest a song for silent posts".

### Changed — the Mac app ships Apple-silicon-only, and its frameworks follow

Apple's 2026-09 notice lets Mac App Store apps that require macOS 13+ drop Intel, and macOS 27
is Apple-silicon-only, so the Mac app now builds `arm64` only. Xcode thins what it links, but the
upstream WebRTC binary is copied out of its xcframework whole, so a post-embed build phase (ported
from Enter Space) strips the slices the app is not built for and re-signs: the Release bundle goes
from 121 MB to 107 MB.

### Also in 1.8.3

- **Completed invite acceptances linger for a day.** An accepted ticket used to be forgotten the
  moment the inviter's grant completed the friendship, so re-scanning the same link parked a
  fresh drop for a friendship that already existed. The record now stays 24 hours and a re-scan
  is a no-op. (This also let the release QA observe the completion instead of racing it.)

## 1.8.1 — 2026-08-29

### Fixed — a smooth feed that no longer cooks the phone

The feed had gone choppy and the phone ran hot browsing media *already* on the device — worst
since the Instagram import landed. Two independent causes, both about feed-sized bytes:

- **iOS feed thumbnails now persist to disk.** `MediaStore.thumbnailAsync` re-decoded the
  multi-MB source on every scroll-back once the 48 MB in-memory cache churned. The decode is
  off-main, but the sustained CPU saturated and thermal-throttled the phone into dropped frames —
  the choppiness *and* the heat-on-open with nothing to sync. Each ref now decodes to a feed
  thumbnail once and persists it as a small JPEG in Caches; re-scrolls reload the tiny file.
  Content-addressed refs never need invalidation, and Caches stays evictable under pressure.
- **The Instagram import's raw fallback no longer seals full-res originals.** When the webview is
  closed or refuses a file, the importer sealed the archive original untouched — a multi-megapixel
  still that then synced to every phone. It now re-encodes in Rust to the composer's own feed
  target (1600px / JPEG q62, mirroring `ui/app.js` `STILL_LONG_EDGE`) and mints the matching
  ≤32 KB `thumb:` companion. Undecodable bytes (e.g. HEIC) seal the original as before.
- **A scroll no longer re-renders every visible card.** Each `PostCard` observed the audio
  coordinator solely to compute "am I the centred post?" — a signal that changes as each post
  crosses centre while you swipe (~once every couple of seconds). That re-evaluated every visible
  card's ~1,500-line body, dropping the frame (the swipe felt like it "stuck") and adding heat. The
  check moved down to `PostMediaView`, the media leaf that already observes that signal to start and
  stop its player, so a scroll now re-renders only the two cards whose centred-state actually flips.
- **Presence updates no longer re-diff the feed on every packet.** `FeedStore` republished on every
  received packet — each one refreshed a peer's "last heard" timestamp — and the feed observes the
  whole store, so ordinary traffic periodically re-diffed the list mid-scroll (the occasional
  remaining stick). The timestamp now refreshes at most once every 2s per peer, well inside the 120s
  window both recency consumers use, which collapses that publish churn.

### Fixed — network path churn no longer spins up a rebind storm

The 1.8.0 delivery-recovery work rebinds the transport when the network path changes; on some
devices the path signature flapped, firing rebinds in a tight loop that itself heated the phone.
The path signature now keys off the primary interface class only (wifi/wired/cell/other), and
rebinds are rate-limited to once per 60s.

### Changed — offline invite links are yours to control

Offline friend-invite links gained a configurable lifetime — 7 days, 30, 90, a year, or never —
and a one-tap regenerate that retires the live ticket and mints a fresh link. Persisted per
device; "never" links stay live until you roll them.

## 1.8.0 — 2026-08-28

### Added — add friends without being online together

Offline friend invites (`docs/OFFLINE-FRIEND-INVITES.md`): invite links now carry a one-time
ticket (secret + the inviter's relays + dial hints), and both halves of the first-contact
handshake become sealed blobs parked under unguessable token-derived keys on the inviter's
relays. Accept while the inviter's app is closed; they get the normal approval prompt next
launch; approve while the acceptor is offline; the acceptor completes from the parked grant
alone. The relay lane sits above the membership gate (the token path IS the write capability),
bodies are structurally verified on both transports, everything is sealed + MAC'd from the
ticket secret — relays stay blind. Live handshakes still run first and win when both are online.
All four platforms; e2e `invite_offline` kills the inviter mid-handshake and proves the async
path (drop lands 2.5s with the inviter dead; completion in ~6s per side after relaunch).

### Fixed — authored content no longer waits for an app relaunch to reach anyone

Field report: posts and reactions/comments authored on a device sometimes reached nobody until
the AUTHOR closed and relaunched Haven. Root cause was structural: every authored event got
exactly one best-effort attempt on each delivery lane and no per-event retry — all recovery was
bulk re-asserts that a relaunch (and little else) re-arms. Five fixes, all platforms where they
apply:

- **Apple mailbox outbox actually retries.** `BackgroundUploader` had two wedges: an event
  enqueued while a flush was in flight was kept but NOTHING was scheduled to send it (every
  reaction burst hit this), and a failed upload had no retry timer at all — both waited for the
  next launch/scene-phase/BGRefresh. Every pass now re-arms itself: immediately for work that
  arrived mid-pass, capped exponential backoff (3s→2min) for failures.
- **Network path changes now recover the transport instead of wedging it.** Wi-Fi↔cellular, VPN
  toggles, sleep/wake and router reboots kill every socket under the iroh endpoint while leaving
  the DERP set — the only thing that used to trigger a rebind — unchanged; relay/blob backoffs
  (up to 30 min) had all grown against the dead path. A real path transition now resets the
  backoff state and forces the same transport rebind + re-announce + re-sync an app relaunch
  performs. (Apple; desktop/Android port next wave.)
- **Asymmetric black-hole detection in core (all platforms).** On a path where inbound
  keep-alives arrive but outbound vanishes, QUIC's idle timeout never fires and `send()`
  "succeeded" into local buffers forever. `send` now watches `stopped()` — the transport-level
  delivery ack — and evicts the cached connection after 20s without one, so the next send
  re-dials. The blob/mailbox client likewise drops its cached connection after a failed put/get
  instead of feeding every retry to the same doomed connection.
- **Desktop authored-event uploads retry until they land.** `upload_event` now reports whether
  the envelope reached ANY durable mailbox, and the author path retries with backoff (~10 min
  worst case) instead of stranding the event until the next launch's daily backfill.
- **Desktop interaction commands no longer vanish on an empty circle id.** `comment`/`react`/
  `unreact` now get the same DEFAULT_CIRCLE normalization as `post` (an empty id made the core
  return an error the engine silently swallowed). Apple comments with media also gain the same
  preview/thumb markers + relay blob backup as posts (a photo reply's bytes were never queued).

QA: the e2e `react`/`comment` steps now author from EVERY leg (iOS/Android were never reaction
authors — a broken send path there was invisible) and converge in parallel.

### Changed
- **Haven is free.** The $9.99 one-time price is gone on the App Store (set via
  `rocket price Haven`), and the website, README, App Store promotional text (en-US + 8
  locales) and docs now say so: no ads, no tracking, no subscription, no in-app purchases.
  Development is funded directly — the site's pricing card became a **Support future
  development** block linking GitHub Sponsors (`github.com/sponsors/blaineam`), Ko-fi
  (`ko-fi.com/wemiller`) and `wemiller.com/support`. Google Play and the Microsoft Store
  prices were switched to Free in their consoles on 2026-08-23 (Play's is one-way); see
  `docs/STORE-AUTOPUBLISH.md`.
- **Store policy is data.** `appstore-metadata.md` gained `## availability` (`exclude: france,
  china`) and `## price` (`free`) sections that `rocket territories` / `rocket price` /
  `rocket compliance` audit and apply. France (ANSSI crypto filing) and China (ICP filing)
  stay excluded; the EU stays **on** — a free app with no IAP needs no DSA trader
  declaration. `docs/EXPORT-COMPLIANCE.md` rewritten to match the exempt
  `ITSAppUsesNonExemptEncryption = NO` answer the binary has carried since 1.0.

### Added
- **Settings → "Support Future Development"** (MillerKit 1.2.0): a heart row in the
  *Enjoying Haven?* block that opens wemiller.com/support — the page listing GitHub
  Sponsors, Ko-fi and a one-time tip. Only the free, donation-funded apps carry it.
- **App Store submission from CI** (`.github/workflows/apple-store.yml` +
  `Scripts/asc-autosubmit.mjs`). A plain `vX.Y.Z` tag now submits iOS + macOS for review from
  the **Xcode Cloud build of that exact commit** — it finds the XCC run by source commit
  (starting one on the tag if auto-cancel ate it), waits for both uploads to go VALID,
  creates the App Store version, sets What's New on every localization from
  `appstore-metadata*.md`, attaches the build, answers export compliance if asked, and opens +
  submits the review submission. Gated on `ASC_API_KEY_ID` / `ASC_API_ISSUER_ID` /
  `ASC_API_KEY_P8` (skips with a notice until set); `APPLE_STORE_SUBMIT=false` stages without
  pressing submit. The notes gate refuses to ship a `whats_new` that doesn't start with the
  version, and a locale still on an older version gets the English notes with a warning.
  `-rc.N` tags do nothing on Apple, as before.
- **Google Play release notes ship in every locale.** `android.yml` used to copy only
  `en-US/changelogs/default.txt`; it now builds `whatsnew-<locale>` for all nine locale dirs
  (which had drifted — de-DE sat at 1.3.1, zh-CN at 1.4.0) and counts the 500-character cap in
  Python instead of `wc -m`, which counts bytes under a non-UTF-8 locale. All nine files carry
  the 1.6.1 note (free + stability wave), each under 500 characters.
- **Microsoft Store publish is back**, opt-in: with the repo variable `MSSTORE_PUBLISH=true`
  (set 2026-08-23, after the Partner Center price went Free) `release.yml` runs `msstore
  publish` on a `vX.Y.Z` tag — free products are the case Microsoft supports over Actions. Not
  `continue-on-error`: a Store failure goes red instead of the old false-green.

## 2026-08-23 — 1.7.0 (the calls-you-can-trust wave)

Gate: the full matrixed suite green — six caller×answerer call pairs across every
platform direction, content authored from every platform, real-click UI assertions,
unanswered-death scenarios, and the satellite tier — in one run.

### The call protocol, settled
- **Transport events never answer calls.** Media connecting is recorded (truthful
  "Connecting media…"/Connected states) but `in-call` moves ONLY on an explicit accept —
  on every platform. This ends the whole family at once: callees that silently
  self-answered under their own ring screen (accept then no-op'd forever), callers that
  showed Connected before anyone answered, and callers stuck on "Calling…" over live audio.
- **Accepts can no longer get lost.** The ACCEPT frame was sent once, link-cold; a missed
  one deadlocked the call. Answerers now re-send it whenever the caller's own invite
  retransmit arrives — the retry loop already in the protocol becomes the delivery
  guarantee, and it stops the moment one lands.
- **Stale accepts can no longer connect the wrong call**: session ids are validated on
  every platform (Apple checked the sender but never the session — a relay-replayed
  accept from a finished call connected a fresh unanswered one, killed the caller's
  retransmits, and rang the victim forever).
- **Unanswered calls die** — 60s dial bound on callers everywhere (desktop had none),
  ring bounds on callees, and both proven by suite scenario.

### QA (the reason the above is trusted)
- **Caller × answerer matrix**: {iOS, Android, desktop} → stub and stub → each, asserting
  ring, early-media survival, accept-clears, caller-live-on-accept, sibling stand-down,
  and ended-everywhere per pair. Android could previously neither place nor answer a call
  under test.
- **Content author matrix**: Android and desktop author posts (text + photo, blob-checked)
  and DMs; every other leg must receive and every sibling must echo.
- Desktop real-click assertions (computed visibility) for minimize / Call-tab / hangup.

## Superseded pre-release notes (1.6.2) — desktop calls actually usable

Found by hand-testing desktop↔stub calls minutes after 1.6.1 shipped; every fix is now
locked in by a new suite lane that places the call FROM desktop and clicks the real buttons.

### Fixed
- **Every call-screen button looked dead** (minimize, the Call tab, hang up). One selector:
  the "no call → clear" branch matched the old `.call-overlay` class, not the rebuilt
  `.call-screen` — when call state dropped, the screen stayed as a ZOMBIE whose buttons
  correctly mutated state and then re-rendered into a clear branch that found nothing to clear.
- **Callers stuck on "Calling…" while audio already flowed — then killed at 60s.** The
  answerer's ACCEPT (frame 11) is sent exactly once, link-cold, and can vanish (frame-level
  logging proved it never arrives from an Apple answerer to a desktop caller); the caller UI
  waited for it forever and the new dial bound then hung up a LIVE call. A caller now
  promotes to in-call the moment a peer connection actually connects — media IS the call.
  (Apple-side 11 retry: backlog.)
- **The mesh no longer waits on the mic prompt.** getUserMedia can block indefinitely;
  signalling now proceeds after 6s with audio+video transceivers (same m-line shape), and
  tracks replace in live when acquisition completes. Hang-up is local-FIRST: teardown runs
  before the network invoke, so no rejected call can seal the user inside a dead screen.
- **Faces, finally**: a caller's own devices resolve to your profile (emoji/photo), and a
  one-shot boot backfill hellos every appearance-less contact so the card desktop dropped
  for its whole life finally lands — initials only remain for peers not seen since.

### QA
- New suite lane: desktop PLACES the call, stub answers, caller must go LIVE, then REAL DOM
  clicks (minimize → Call tab → restore → hang up) asserted on computed visibility. The
  engine logs every call frame (the single-slot last-event diagnostic was overwritten by the
  ICE flood in seconds, which is why the missing ACCEPT was undiagnosable).

## 2026-08-22 — 1.6.1 (stability wave: the fork is dead)

Two full QA gauntlets green back-to-back (91/91 twice, zero forks) — the first releases
where the recurring MLS "welcome-election fork" cannot recur by construction.

### Fixed
- **iOS launch crash (watchdog 0x8BADF00D, TestFlight build 536).** Scene-create ran a
  synchronous keychain write (`SecItemAdd` → securityd XPC) inside a `@StateObject` init;
  on a cold unlock that blocked past the watchdog budget and the OS killed the app at
  launch. Steady-state startup now performs **zero** keychain writes; the one legacy-seed
  migration that needed one waits for `protectedDataDidBecomeAvailable` on a utility queue.
- **The welcome-election fork (root cause).** Every device of a circle-creator account
  validly authors a competing genesis (multi-master), and the keying election picked by
  (adds, hash) without asking which genesis the commit CHAIN had actually grown on. When
  the grown branch lost, every member's replay found no child of the winner and froze one
  epoch behind, while any device holding a direct Welcome onto the grown branch sailed
  past — one device sealing at epoch N+1, the rest at N, unreadable in both directions.
  The election now prefers **chain height, then adds, then hash** — deterministic from
  the shared commit set, and self-reinforcing: the first extension makes its branch the
  winner everywhere. Committers also read the genesis hash JOIN acks always carried and
  automatically re-Welcome any device that announced a losing branch.
- **Force-reseal-everything is gone.** The remaining roster-event sites (three on
  Android, one on desktop) re-sealed EVERY circle's history on any roster change — the
  ~100s stall class. All now drain the engine's per-circle `epoch_moved` flags (scoped,
  consuming, throttled). Measured: Android own-device echo **104s → 2.6s**; iOS→Android
  full-photo completion **18.8s → 6.7s**.
- **Desktop dropped every peer's profile card.** The hello handshake has always carried
  the signed card; desktop never read it, so every peer rendered as initials forever.
  Cards now ingest on all established hello paths (emoji, avatar, bio, link) — Apple
  `ContactsStore.setCard` parity.
- **Desktop calls rendered only after `getUserMedia` resolved** — a caller stared at an
  idle app through the OS mic prompt while the far side was already ringing. Both the
  dial and answer paths render the call screen first.
- **Google Play 16 KB page-size compliance.** Play flagged the production release: every
  packaged native library must carry 16 KB-aligned ELF segments on Android 15+. Two
  offenders: our own Rust core (NDK r27 does not align by default — r28+ does; the build
  now passes `-Wl,-z,max-page-size=16384` per Android target and readelf-verifies every
  produced .so, failing the build on any 4 KB segment) and the avif-coder codec stack
  (2.1.0 shipped 4 KB libs; 2.1.4 is fully aligned on the same API line — newer 2.2.x is
  built with Kotlin 2.3 and won't link here). Verified: all 28 .so in the release bundle
  are 16 KB-aligned.
- **Outgoing dials never timed out on desktop.** An unanswered dial now ends after the
  same 60s bound as incoming rings (proper hangup: far side stops ringing, session
  tombstones against invite retransmits).

### Changed
- **Desktop call screen rebuilt to macOS parity.** Full-window brand-gradient stage; 1:1
  shows the other person full-bleed with your mirrored camera as a corner PiP; groups get
  the adaptive tile grid; the active speaker glows (full-stage border in 1:1 — which now
  actually lights: the level detector used to disable itself with a single peer); avatars
  resolve photo → emoji → initials; circular glass controls anchored bottom-centre with
  mic/speaker device pickers.
- **Minimized calls dock into the tab bar** as a "Call" tab beside You (green pulse dot)
  instead of a floating pill that covered the composer. Audio keeps playing; the tab
  exists exactly while a live call is minimized.

### QA
- Desktop gained webview-driving ops (`ui`: call_start/accept/end/minimize/expand +
  `probe`, which reports the rendered DOM through the trail channel) — the desktop leg
  can now PLACE and ANSWER calls under test, and layout states are assertable without
  screen capture.

## 2026-08-22 — 1.6.0 (satellite wave, final)

### Satellite / low-data (the headline)
- **512px AVIF preview tier verified end to end** across MLS circles, legacy "My Circle", and DMs:
  only the ~6 KB preview crosses an ultra-constrained link; the full photo completes automatically
  on return to coverage. The negative gate (full media must NOT cross) is asserted per keying path.
- Ultra-constrained link policy (Text/KeyConvergence/Preview allowed; media deferred) exercised in
  both directions on every platform pair.

### Fixed — silent content loss (most serious)
- A contact's roster arriving by relay pull never replayed parked envelopes, and an already-held
  roster reported as *refused* — content could arrive and stay unreadable forever, with nothing
  logged. Both paths fixed; regression-tested (fail-without-fix verified).
- Epoch advance (rotation, tree commit, sibling-device registration) now triggers a history re-seal
  via the engine's own `take_epoch_moved` signal, replacing the roster-change proxy that missed the
  MLS tree-driven case and stranded receivers on unopenable envelopes.

### Fixed — crashes and aborts
- Android: opening the circle switcher crashed the app every time (uniffi `UInt` into `%d`);
  guarded by a source-scanning unit test.
- Desktop: a clock-step underflow in a stale-timer check aborted the entire app via mutex
  poisoning; all four sites now saturate, and **desktop mutexes no longer poison at all**
  (parking_lot) — a panic now costs one operation, not the process.
- iOS: feed video looped audibly with the app backgrounded and the phone locked; background pause
  now stops every registered player and looping asks the coordinator (foreground-aware).

### Fixed — media correctness
- EXIF orientation was dropped when minting previews/thumbnails on all three platforms and when
  drawing feed photos on Android (sideways photos, "flipping" on full-res arrival). All decode
  paths now normalize to upright; Android also banks post-rotation dimensions.
- Desktop still-loading placeholder collapsed into a 38px "pill"; now sized like real fitted media.
- Shared locations show selectable coordinates + "Map unavailable offline" when tiles can't load
  (off-grid is exactly when a pin matters). "Open in Maps" remains the offline path.

### QA infrastructure (why the above became findable)
- Per-leg delivery diagnostic (`parked` / `held_slots` / `missing_keys`) distinguishes "never
  arrived" from "arrived unopenable".
- Dump liveness (`dump_seq` + heartbeat) on desktop and Apple drivers — a frozen dump now reports
  itself instead of impersonating 20 delivery failures.
- Fail-fast for targeted runs; pixel-distinct fixtures per scenario; DM dump rows carry companion
  markers; Android dump reports markers/companions; call dumps report session + last frame handled.


## [Unreleased]

### Added — the 512px preview tier

- **Photos now carry a picture small enough to cross a satellite link.** Attaching a photo mints a
  512-pixel AVIF beside it — about six kilobytes, under two text messages, against the ≤32 KB thumb
  companion that already existed and a full photo measured in megabytes. It rides the signed media
  list as a `preview:` marker, the same shape as `poster:` and `thumb:`, so an older client simply
  ignores it.

  It uploads before anything else in the post, which stopped being a matter of politeness: on a
  constrained link the upload may only get through the first rank before the pass ends, so what is
  first decides what a recipient can see at all. It is fetched even under data saver, being the
  cheapest thing in the post. And it never draws as its own tile — without that guard a post would
  show the same picture twice, small then full, the moment the real bytes landed.

  AVIF rather than JPEG because JPEG cannot reach the budget: measured on real device photographs at
  512 pixels its floor is twelve kilobytes and it looks worse there than AVIF does at half the size.
  All three platforms encode to the same **byte** budget rather than a shared quality number, which
  would have silently meant three different things — their encoders' scales do not line up.

  **Off-grid, only the preview goes.** On a satellite link the upload queue sends the six-kilobyte
  picture and holds everything else back — the optimized copy and the original cannot cross that
  bearer, and trying would spend the whole pass failing. The post itself has already gone: it is
  real, signed and sealed. What is deferred is bytes, not authenticity. Nothing is dropped, only
  queued, and the moment service returns both halves finish on their own — the sender's remaining
  blobs upload and the recipient's deferred fetches run.

  **You can react to a picture before you can see it properly.** A post arrives complete in every
  way that matters — readable, with a real if small photograph — while the full copy is still on the
  sender's phone. Reactions and replies are text, and text crosses. What was missing is that the
  full picture then lands silently and nobody tells the person who engaged with it. Now they get one
  notification when it does. That is remembered entirely on the device; what you looked at and
  reacted to is not something anyone else learns.

  All three platforms mint previews at attach time. Desktop is the odd one out mechanically: it
  downscales and re-encodes photos in the webview, and Chromium's canvas can write PNG, JPEG and
  WebP but not AVIF — so that one encode happens in Rust instead, on the same sanitized bytes the
  composer is about to attach.

### Docs

- **A design for pictures that survive a satellite link.** [`docs/PREVIEW-TIER-DESIGN.md`](docs/PREVIEW-TIER-DESIGN.md)
  works out a fourth media tier small enough to cross the bearer low-data mode was built for. Nothing
  is implemented; the arithmetic decides the feature, and this time the arithmetic is encouraging.

  A 512-pixel preview costs about six kilobytes — under two text messages — but only in AVIF. JPEG
  cannot get there at all: its floor at that size is twelve kilobytes and it looks worse at the
  bottom than AVIF does at half the bytes. Measured on real device photographs and scored against the
  uncompressed original rather than eyeballed, because a size without a quality number attached means
  nothing.

  Every claim about what the platforms can do was checked rather than assumed, which mattered,
  because the requirement is not just reading these files but writing them — any device can be the
  sender. iPhones turn out to encode AVIF natively, confirmed by running the check on a simulator
  rather than trusting documentation that only ever mentions reading. Desktop cannot do it in the
  webview where it encodes images today, so that work moves into Rust, where it takes about twenty
  milliseconds. Android is the one gap and needs either a bundled library or a higher floor — a
  decision the document states plainly rather than burying.

  The rest is what the small picture buys: sending a photograph from a place with no signal, and
  other people being able to see it, react to it and reply before the full-resolution copy exists at
  all. Everything needed to make it complete itself later is already there — the reference travels
  inside the message, the bytes are fetched separately, and a missing blob already draws an honest
  "waiting for sender" placeholder. What is missing is a nudge at the moment service returns, and a
  note to anyone who reacted to a picture they could not fully see yet that it has arrived.

### Fixed

- **The Apple logic-test suite compiles again in CI.** It had been failing on every push since the
  carousel work — not a failing assertion, but the Swift type checker giving up on a single
  expression in the perceptual-hash tests: one `UInt8(…)` initialiser wrapping a mix of `/`, `&*`,
  `&+` and `%`, which leaves it enumerating integer overloads until it times out. The whole target
  fails to build, so all 81 tests were cancelled rather than run, and a red suite that stays red
  stops being read.

  Rewritten as typed statements. Worth recording that this does **not** reproduce on a fast local
  machine — the suite passed there both before and after — so the fix was verified against CI, not
  against a green run locally that proved nothing.

- **iOS now declares itself eligible for a carrier satellite network too.** The Android half of this
  shipped with the manifest declaration; the Apple half was written down as an open question,
  because the opt-in Apple documents is a per-connection Network.framework flag and Haven's mailbox
  traffic is QUIC and HTTP from Rust over ordinary sockets, with no object to set it on.

  That framing was wrong, and Signal's own repository settled it: the real mechanism is a pair of
  *entitlements*, which apply to the process rather than to individual connections. Signal shipped
  satellite support in a thirty-six line, code-free commit that adds nothing but those keys to every
  target that touches the network. Haven now carries the same two keys — optimised-for-carrier-network
  and an app category of messaging — on the iPhone app, the notification service extension and the
  share extension.

  Not on the Mac targets: Apple lists the entitlement for iOS and iPadOS only. Not on the broadcast
  extension either, which exists for screen sharing during calls, and calls are refused outright on a
  satellite link.

### Added — all platforms (low data mode)

- **Android now declares itself satellite-optimised.** A one-line manifest declaration is what gets
  an app access to a carrier satellite network when it is the only network available, and what lists
  it under the system's satellite settings. Without it the rest of low-data mode is a well-behaved
  app that never gets offered the link it was built for.

  The Apple equivalent is unresolved and is written down as unresolved: the opt-in Apple provides
  governs Network.framework connections, and Haven's mailbox traffic is QUIC and HTTP from Rust over
  ordinary sockets, with no object to set the flag on. Whether the restriction bites there too is a
  question for a real bearer, not a guess, and `docs/SATELLITE-DESIGN.md` now says so plainly rather
  than implying the box is ticked.

- **The wire savings are now real, not just available.** The compact envelope container landed able
  to be read but not written, because emitting it to a client that cannot parse it costs that client
  the message outright and there is no renegotiation once the bytes are in a mailbox. Circles now
  flip to it, and the trigger is unanimity: every member must have affirmatively advertised that
  their build can read it before a single byte changes shape. One member on an older app, or one
  whose profile has not reached you yet, keeps the whole circle on the old container. Silence always
  means legacy, never downgraded — the same reading of absence the seed-drop and MLS gates use.

  The capability rides inside the account-signed profile card, so a relay can neither forge it — which
  would push a circle onto a container someone cannot read — nor strip it, which could only ever cost
  bytes. A forged card teaches nothing and is covered by a test.

  A real bug got caught on the way: the marker was being learned only in the call desktop makes, and
  not in the one iOS and Android make. The gate would have opened on desktop and stayed shut forever
  on the two platforms that matter, and it would have failed *silently* — everything working, simply
  3.5 times more expensive for good. Both entry points now teach, and the test that covers it was
  confirmed to fail without the fix rather than merely assumed to.

  Measured end to end: the same message that took 12,953 bytes now takes 3,632.

- **Haven now notices when the network can't afford what it was about to do.** On a metered hotspot,
  a bandwidth-constrained cell, or a satellite bearer, it sends your text and holds the rest back
  until you ask. There is a three-way switch in Settings — automatic, always on, off — and automatic
  is the default, so it works without anyone finding it.

  What each level does is a deliberate choice rather than a slider. On a merely metered link a
  conversation still feels like a conversation: text, reactions, typing and calls all carry on, and
  thumbnails still load, because a feed with no pictures in it is a broken feed and not a thrifty
  one. What stops is the speculative and the bulky — stories, link previews, older history you
  haven't scrolled to, and syncing with your own other devices. On a satellite link only text moves,
  plus the key material needed to decrypt it. Photos and videos sit between the two at both levels:
  never fetched behind your back, never silently dropped, always available if you tap them. Silent
  refusal is worse than an informed expensive choice.

  **Nothing about the encryption changes at any level.** Every message is sealed exactly as before,
  with the same hybrid Ed25519 and ML-DSA-65 post-quantum protection, whether it crosses fibre or a
  satellite. Low data mode decides *whether* to send bytes, never how they are protected.

  "Off" is honoured everywhere except a genuinely ultra-constrained bearer, where it stays on and the
  UI says why — the operating system will refuse that traffic regardless, and an explanation beats a
  send that fails for no visible reason.

  The detection uses what Apple and Google actually shipped rather than what was announced. Apple's
  is the ultra-constrained path family from iOS 26 — there is no satellite framework, and the one
  reported for iOS 27 is not in the beta SDK. Android's is the API 36 bandwidth-constrained
  capability plus the satellite transport. Both sit behind availability gates, so the iOS 17 and
  Android 10 floors are untouched.

  The rule for what may cross lives in the shared Rust core, and all three clients ask the same
  function: iPhone and Android over the FFI, the Tauri desktop by linking the core directly. That is
  the point — a policy written three times is three policies. A test sweeps every combination of
  link and traffic kind and requires the FFI mirror to agree with the source on all of them.

### Core (low-data mode, stage S0)

- **One policy table, consulted by both platforms.** Low-data mode now has a definition rather than
  an implementation: `haven_p2p::transport` gained a three-level link constraint — normal, low,
  ultra — and a table saying what each level permits for each kind of traffic. Apple detects the
  level with `NWPath` and Android with `NetworkCapabilities`, but both then ask the same Rust
  function what may cross, so the two clients cannot drift into different ideas of what the mode
  means. That drift is exactly what the parity rule exists to prevent, and mirroring the enums
  across the FFI boundary would have reintroduced it, so a test sweeps all thirty-three
  link-by-traffic cells and requires the mirror to agree with the source on every one.

  The shape is deliberate. Low Data Mode keeps a conversation feeling like a conversation — text,
  reactions, typing, calls all still work — and stops what is speculative or bulky: stories, link
  previews, history you have not scrolled to, and syncing with your own other devices. An
  ultra-constrained link, which is what a satellite bearer reports, keeps only text and the key
  material needed to decrypt it. Media is the one thing that sits between allowed and refused at
  both levels: never fetched in the background, never silently dropped, but always available if you
  ask for it and accept the cost. Silent refusal is worse than an informed expensive choice.

  Two invariants are pinned by tests rather than intent. Text and key convergence are permitted at
  every level, because the moment either becomes conditional this has stopped being a messaging
  feature. And tightening the link may never loosen the policy — a sweep asserts that every category
  is at least as strict on ultra as on low, so a future row cannot be added the wrong way round.

- **A Haven message is about to stop costing thirteen kilobytes to send a word.** The envelope every
  message travels in was still serialised as JSON, which renders each byte of ciphertext as three or
  four characters of ASCII. Measured on a one-word direct message: **12,953 bytes on the wire, of
  which 3,632 are real** — the other nine and a third kilobytes are decimal digits and commas
  describing them. The same waste was found and fixed for sealed media envelopes, where it had been
  turning a 48 MB video into a 167 MB blob, but the epoch envelope never got the same treatment.

  It now has a compact binary container alongside the JSON one, tagged so the two can never be
  confused, and it is **3.57x smaller across every message size measured**.

  Nothing about the encryption changes, and there is a test that says so rather than a comment
  claiming it. The hybrid Ed25519 and ML-DSA-65 signature is computed over a transcript that hashes
  the envelope's *fields*, never their serialised form, so the identical envelope in either container
  carries the identical signature bytes and verifies identically. The test asserts that equality
  directly, then opens a compact-encoded envelope through the real verify-and-decrypt path, then
  flips a bit in its signature and requires the open to fail. Post-quantum protection is exactly what
  it was on both containers; only the packaging got smaller.

  **Nothing sends the new container yet, deliberately.** Reading it ships first. The mailbox key is a
  SHA-256 over the envelope's exact bytes, so a client that started emitting the compact form would
  both move every key in every mailbox and hand un-upgraded members a body their parser cannot read.
  So this release only learns to *read* both, and the send path is unchanged and byte-identical —
  pinned by a test, because that hash is load-bearing. Writing flips in a later release once a circle
  is known to be fully capable, the same staged pattern the seed-drop and MLS gates already use.

  One trap worth recording: postcard is non-self-describing, so struct fields are positional with no
  names on the wire. The ratchet index is `skip_serializing_if` — correct and byte-saving for JSON —
  which would have written six fields and then expected seven back. The compact form uses an explicit
  wire struct that always encodes it, costing one byte, with a regression test covering both the
  absent and present cases.

### Docs

- **A design plan for carrying Haven over carrier satellite data.**
  [`docs/SATELLITE-DESIGN.md`](docs/SATELLITE-DESIGN.md) works out what it would take for Haven to
  be usable on T-Mobile's T-Satellite bearer, and on the direct-to-cell services arriving behind it.
  Nothing is implemented. It is a sibling of the LoRa spike below and deliberately reuses that
  document's byte-budget stages rather than restating them, because the two transports have the
  same disease three orders of magnitude apart.

  The platform half turned out to be easier than the reporting suggested. Apple did not ship a
  satellite framework and the one rumoured for iOS 27 is not in the beta SDK — diffing the iOS 26.5
  and 27.0 SDKs turns up two cosmetic lines in the networking headers and nothing else. What Apple
  actually shipped, in iOS 26.0, is a third tier below expensive and constrained: a path can now
  report itself ultra-constrained, and report a link quality of minimal, moderate or good. A
  connection will not touch such a path unless the app explicitly asks for it, which is the whole of
  the story about Apple discouraging satellite reliance, and is the right default. Android's
  equivalent is older, wants a line in the manifest declaring the app satellite-optimised, and warns
  that the system may cut off an app that transfers too much. Both are available today; there is
  nothing to wait for.

  The hard half is not code. A one-word Haven message is about twelve kilobytes on the wire, which
  is survivable on a bearer that carries real IP where it was fatal on radio, but it is still mostly
  waste and the fix is the same postcard encoding the LoRa spike already proposes. Past that, the
  carrier admits apps by private allowlist, and the apps on it share a property Haven does not have:
  a small fixed set of backend endpoints. Haven dials arbitrary peers and user-run relays that did
  not exist when any list was written. Whether that matters depends on whether admission is enforced
  by app identity or by destination, which is not publicly documented, and the document's first
  recommendation is to ask before building anything that assumes an answer.

  The rest is a policy table of what may cross the bearer — text yes, media and calls and stories and
  history backfill and self-sync no, as hard refusals rather than throttles — a per-pass governor,
  and an open question about whether push reaches a third-party app over satellite at all. If it
  does, Haven is unusually well placed, because the ciphertext already rides inside the notification
  and a delivered message costs almost nothing to receive. If it does not, off-grid Haven is a
  foreground experience and should be designed as one rather than apologised for.

- **A design spike for carrying Haven over LoRa radio.** [`docs/LORA-DESIGN.md`](docs/LORA-DESIGN.md)
  works out what off-grid text messaging between two people with no internet, no cellular and no
  Wi-Fi would actually take. Nothing is implemented; the document exists because the arithmetic
  decides the feature, and the arithmetic is unflattering.

  A one-word direct message is about twelve kilobytes on the wire. A radio packet carries roughly
  two hundred bytes. Two things account for almost all of the difference: the epoch envelope is
  still serialised as JSON, which renders every byte of ciphertext as three or four characters of
  ASCII — the same waste that was found and fixed for sealed media envelopes but never for this one
  — and ninety-three percent of what remains is the post-quantum half of the signature. Fixing the
  encoding is worth doing on its own, for every message on every transport, and the spike proposes
  it as a stage that ships independently of any radio.

  The rest of the document is honest about what the link cannot do rather than optimistic about what
  it might. You cannot meet someone new out there — an identity is thirty-two hundred bytes and
  buying the post-quantum property is exactly what makes it too large to send. If a circle rotated
  its keys while you were away, that conversation stays dark until someone reaches the internet.
  And a radio transmitting is a beacon that anyone within kilometres can hear, which is a worse
  position than any transport Haven has today and belongs in front of the user before they switch
  it on, not in a support thread afterwards.

## [1.5.0] — 2026-08-14

### Changed — Apple (history arrives as it is read)

- **Adding someone no longer hands them your whole history at once.** It used to re-seal every event
  you had ever authored to that circle — real cryptography per event — send the lot, and drag the
  entire media backlog behind it, all before the new member had looked at anything. On an account
  carrying an imported archive that is hundreds of envelopes and a gigabyte of media for a first
  screenful nobody had scrolled past yet.

  They now get the newest 60 up front and ask for the page before their oldest post as they scroll
  back — the same way media has always been fetched only when a tile appears. The reply is ordinary
  event frames, so the receiving side is the path that already ingests and deduplicates; only the
  ask is new. Requests are membership-checked, so a stranger cannot make you re-seal anything.

  The periodic full re-send is unchanged and remains the backstop: a page can be dropped, or
  answered by nobody, and history still reconciles on its own. Direct messages are exempt — a
  conversation is read from the beginning and is small enough that paging it would cost a round trip
  to save nothing.

  Apple only in this release; the core API it rests on (`sync_envelopes_page`) is shared, so Android
  and desktop need the request handler and the scroll trigger to follow.

### Fixed — Apple (the You tab after an import, and importing twice)

- **The You tab built every post at once and the app was killed for memory.** Both profile lists —
  your own and a circle member's — used a plain `VStack`, so opening the tab instantiated every card
  with its media, its blurred backdrop bitmap and its own view graph. With a handful of posts nobody
  noticed; after an Instagram import there are hundreds. A device report caught it at 59% CPU
  sustained for two and a half minutes, its samples 254 SwiftUICore / 160 UIKitCore / 103 QuartzCore
  / 43 AttributeGraph against 33 in Haven's own code — a view graph being built, not work being done
  — with the app dying shortly after the tab appeared. Both lists are `LazyVStack` now, the stories
  strip is a `LazyHStack`, and the cards are `.equatable()` so a feed republish doesn't re-evaluate
  every one of them. The circle feed had been lazy all along; these two were simply never given the
  same treatment, and no ordinary account had enough posts to expose it.

- **Importing the same archive twice imported everything twice.** Resuming by index only ever helped
  the run it was written for: pick the same export again — because the first attempt was killed, or
  to bring over the stories you skipped the first time — and every post landed a second time.
  Imported items are now recorded against an identity taken from the archive itself (the media
  entry's path plus its capture time), checked *before* anything is read, so a re-import skips what
  is already here without decoding, transcoding or identifying its way through it again. The preview
  screen says how many will be skipped, so a re-import that finds nothing new doesn't look like an
  import that silently failed.

- **An interrupted import couldn't resume.** The checkpoint is keyed on a security-scoped bookmark of
  the archive, and that bookmark was being taken *outside* the file's security scope, where the
  system needn't allow it — written with `try?`, so when it failed no checkpoint was recorded at all
  and the per-item checkpointing that depends on it never ran either. The bookmark is now taken
  inside the scope, and every path that abandons a pending import says so in the log instead of
  failing invisibly.

### Fixed — Apple (a post wider than the phone)

- **One post in the feed rendered wider than the screen**, its picture cut off at both edges, while
  the post directly below it was perfect. The cause was a single modifier. A post whose full-size
  bytes have not landed yet draws its small `thumb:` companion instead, and that placeholder used
  `.scaledToFill()` — which returns a size that COVERS its proposal rather than fitting inside it.
  Nothing upstream shrinks an oversized child: the page's `.frame(maxWidth: .infinity)` grows to fit
  it, and the `.clipShape` after that then clips to the grown width instead of the card's. Measured:
  a 512×288 thumb inside a 325pt page claimed **1208pt**; a panorama claimed 2720pt.

  A **tall** source — a cropped screenshot, which is what was reported — breaks differently and just
  as visibly: there the page's width comes out correct, and the picture is instead drawn 325×705
  inside a 325×406 page and clipped to a magnified vertical slice. One modifier, two symptoms,
  depending only on whether the photo is taller or wider than the page it lands in.

  It only ever hit posts still waiting on their media — once the bytes land, a different code path
  draws them with `.fit` — which is why it struck one post and not its neighbour, and why it lasted
  this long. The placeholder now fits, which is also what the full-size image cross-fading in over it
  does, so the swap no longer re-frames the picture. The page additionally proposes its own size to
  that branch (the one branch that wasn't given it), and the strip either side of a fitted thumb
  carries the blurred wash rather than the card's flat surface.

  Covered by `PostMediaPageWidthTests`, which asserts two invariants rather than the modifier — a
  page never claims more width than the card offered it, and the placeholder shows the whole photo
  rather than a slice of it. The second exists because the first is green for the tall case: the
  frame around the picture reports a clamped size however big the picture inside it goes, so the test
  has to measure the image, not its container.

### Fixed — desktop (the import shakedown)

Running a real 1.28 GB archive end to end on desktop found a long tail of faults, several of them
long-standing and only exposed by the volume:

- **Nothing was optimized.** The importer runs headless in Rust and the only encoder this app has
  lives in the WebView, so archive bytes were sealed exactly as they came out of the zip. It asks
  the WebView now, over a job-id bridge, and falls back to the raw seal whenever that cannot answer.
  Stills are encoded in a worker, off the thread that paints.
- **Video re-encode wrote SILENT clips** — imports *and* anything posted from the desktop composer,
  which shares that path. It muted the element to keep playback quiet and then took the audio from
  its `captureStream`, which carries nothing usable when muted. Audio is decoded from the source
  bytes now and mixed straight into the recorder.
- **Only oversized clips are re-encoded.** The encode plays a clip through a canvas in real time on
  the main thread, so doing it to every video cost each clip its own duration — the beachballing.
  An Instagram export is already ≤1080p, so most clips need nothing.
- **Media was clipped, not cropped.** A percentage `max-height` resolved against the page's
  aspect-ratio height rather than its capped one, so a 9:16 clip laid out 1229px tall inside a 460px
  page and `overflow: hidden` cut the rest.
- **Neither feed paged.** The You tab appended every post — hundreds of cards with their own media.
- **The feed re-read every envelope in the circle** on each of the engine's frequent change events.

Also on desktop: autoplay follows the centred post (video and its song, one at a time, super data
saver the only kill switch); clips have a mute control; stories auto-advance, play their attached
song, and layer their chrome over the story rather than around it; the song picker searches the
catalog and auditions a track before attaching it; the post editor changes media, song and location;
and every dialog has a visible way out.

### Added — all platforms (bring your Instagram archive over)

- **Import from Instagram**, in Settings. A guided walkthrough — open Instagram's download page,
  request the export, come back days later and hand Haven the `.zip` — because there is no API for
  this and the wait is on Instagram either way. The one irreversible mistake (choosing their HTML
  format, which contains no importable data and cannot be converted) is called out at the step
  where it is made rather than in the error afterwards.

  Nothing publishes until a preview is confirmed: what was found, the date span, the total size,
  and any files referenced but missing from the archive. Posts and reels arrive **backdated** and
  **silently**; photos and videos are re-encoded through Haven's usual optimizer with a poster still
  cut for every video, so imported media behaves like media posted by hand. Carousels stay a single
  post. The import runs in the background with a progress banner, survives the app being killed, and
  resumes where it left off.

  Verified end to end against a real 1.28 GB export: 372 items (203 posts, 85 reels, 84 stories),
  1129 media files, zero unresolved references.

- **Stories are opt-in and off by default.** Instagram archives *every* story automatically, so an
  export holds all of them rather than the ones added to a Highlight — and it records no marker
  distinguishing them. Turned on, they are saved as **kept stories** on your profile, never
  published to the circle.

- **Song suggestions.** Open the song picker with nothing typed and the top tab suggests tracks
  drawn from what the photo shows and what the caption says. Available in the feed composer, the
  post editor, DMs and the story composer. Explicit tracks are never suggested, and neither are
  songs in a language you don't read.

- **Shazam song credits.** A reel that shipped with its soundtrack gets the real song named on it.
  The credit never becomes a second audio source — the video keeps its own sound — and requests
  that Shazam declines are retried later in their own queue rather than lost.

### Added — Desktop (Instagram archive import)

- **Import from Instagram** on Windows, Linux and the desktop Mac build, in Settings — the same
  guided walkthrough Apple ships. Three steps (ask Instagram, wait for their email, pick the `.zip`),
  the JSON-not-HTML warning at the step where that mistake is made, then a preview of exactly what
  was found — posts, reels, photos and videos, total size, date span, and any file the archive
  references but does not contain — with nothing published until it is confirmed.

  Posts and reels land **backdated** and **silently**, newest first so the feed grows downwards and
  never jumps under whoever is reading it. Carousels stay a single post. The run lives on its own
  thread in the Rust backend, so closing the sheet does not stop it, a floating pill keeps the
  progress visible wherever you browse, Stop takes effect immediately (mid-album, not at the end of
  it), and quitting Haven resumes from the last completed item on the next launch.

  The parser is verified against the same real 1.28 GB export the Apple build was: 372 items
  (203 posts, 85 reels, 84 stories), 1129 media files, zero unresolved references.

- **Stories are opt-in and off by default here too**, and land as kept stories on your own profile —
  never published to the circle.

- **Song suggestions for silent posts**, from the free iTunes Search API (the source Android already
  uses), chosen from the caption's subject words and the post's era. A post that already makes a
  sound keeps its own audio and is never given one — desktop reads the MP4 track table directly to
  tell a muted clip from an audible one. Explicit tracks are never suggested, songs in a script you
  don't read are rejected while accented Latin titles are kept, and no track is attached twice in
  one run.

### Known gaps — Desktop

- **Imported media is not re-encoded, and videos get no poster still.** `desktop/src-tauri` carries
  no encoder by design: the only one a WebView exposes emits VP8/Opus in WebM, which no other Haven
  client can play, so transcoding an Instagram export here would replace working H.264 with video an
  iPhone cannot decode. The bytes are imported as Instagram already encoded them (≤1080p), and the
  re-optimize scan still reports anything genuinely oversized. Apple's build does re-encode and does
  cut a poster.
- **No Shazam song credits.** Identifying the song already playing in a reel is Apple-only; desktop
  only ever *suggests*, and only into silence.
- The importer's UI strings are English-only for now; the six shipped languages fall back to English
  until the generated dictionaries catch up.

### Added — Android (Instagram archive import)

- The same importer on Android: walkthrough, preview, background progress banner and resume. Media
  goes through Android's normal optimize-and-poster ladder, stories are opt-in and kept to your
  profile, and the feed's recompose is coalesced so a several-hundred-post import doesn't thrash it.
  No Shazam credits (that is Apple-only), though a credit attached on an Apple device still syncs
  here and shows on the post.

### Changed

- **Nobody is notified by an import, and nobody is made to download it.** Several hundred posts
  would otherwise mean several hundred notifications for content that is often years old. Members
  fetch only thumbnails and video posters until they actually open something, so a large import
  costs the rest of your circle almost nothing.

- Relative times roll over to years — a 2023 post reads "2y", not "32mo".

### Fixed

- **The feed no longer moves under you while posts arrive.** Two independent causes: cards changed
  height as their media landed (a card is sized by its media's shape, which was re-guessed on every
  render), and imported posts were being inserted above whatever you were reading. Media shape is
  now remembered from first sight, and imports fill in from the bottom.
- Story songs stop when the story is skipped or dismissed, and a story silences the feed behind it.
- Song previews play without an Apple Music subscription.
- Android compiled again (broken since 1.4.5 by a duplicate accessor).


## [1.4.7] — 2026-08-12

### Fixed — Apple (battery)

- **Haven asked iOS to wake it every 15 minutes forever, whether or not anything was waiting.**
  1.4.1–1.4.6 made each background wake cheaper; none of them stopped the app from *requesting*
  wakes. A `BGAppRefreshTaskRequest` was chained unconditionally on every background entry and again
  at the end of every refresh, so each granted window ran a full mailbox LIST across every circle
  plus a media-backup pass and then immediately booked the next one — a self-sustaining treadmill on
  a phone where nothing had happened, and every grant of it counted toward Settings' "Background
  Activity".

  A refresh is now requested only when there is work we already know is unfinished — authored
  envelopes still queued for a mailbox, media still owed to a relay, or a mailbox backlog mid-drain
  — and the next wake is chained *after* the pass, based on what is still owed rather than booked up
  front. With nothing outstanding, Haven schedules **one** wake at the moment a 6-hourly safety-net
  sweep comes due (≈4 idle wakes a day instead of ≈96), and a wake with no backlog and no sweep due
  flushes what it owes without listing any mailbox at all. Push hints are still fetched on every
  wake (targeted single-key GETs), so delivery is unchanged: APNs remains the delivery path.

- **The 15s/30s heartbeats were gated, not stopped.** Backgrounding parked their due-gates but left
  both repeating `Timer`s scheduled on the main runloop. For as long as anything kept the process
  unsuspended — an upload flush, a media-backup assertion, a push wake, a BGAppRefresh grant — they
  kept firing and hopping the main actor purely to compare two integers and return. They are now
  invalidated on background and re-armed on foreground, and a cold *background* launch (push, VoIP,
  BGAppRefresh after a kill) no longer arms them at all. A PushKit VoIP launch still arms its
  live-call frame poll, which is the one timer a backgrounded call genuinely needs.

  Net effect: a pocketed Haven with no circle activity has nothing scheduled and nothing to wake it
  but a real push. MARKETING_VERSION 1.4.7, build 471.

## [1.4.6] — 2026-08-12

### Fixed — Apple (battery)

- **Still multi-hour Background after 1.4.1/1.4.2 with zero activity.** Residual warm paths that
  survived the earlier parks:

  1. **Live Multipeer sessions stayed up in the pocket.** Discovery was parked, but a connected
     (or flapping) `MCSession` kept AWDL/Bluetooth warm; peer-left then re-opened Bonjour for 45s
     with no foreground check.
  2. **Push-hint media `requestMedia` armed a 5s retry timer** that outlived
     `fetchCompletionHandler` / `setTaskCompleted` and kept restore Tasks + peer asks running.
  3. **Cold pocket configure still started media-backup drain + upload flush** under their own
     background-task assertions, stacking with the push/BGAppRefresh work.

  Now: on background, fully disconnect Multipeer (not just park discovery) and kill the fresh-media
  timer; refuse peer-left rediscovery, `requestMedia`, and `requestMissingMedia` while pocketed;
  slim wakes skip media fetch entirely (envelopes only — media loads on open / NSE prefetch);
  remint-only cron does remint and reports `.noData` with no flush/LIST; re-park after every wake
  completes. MARKETING_VERSION 1.4.6, build 470.

## [1.4.5] — 2026-08-12

### Changed — Apple + Android + Desktop (story replies in DMs)

- **Replying to a story now attaches a deep link, not a resealed permanent media copy.** The DM
  bubble shows a **tall portrait crop** of the story (author framing applied) that matches the
  story canvas. Tap opens the real story sheet — progress bars, music, caption framing — the same
  deep-link path as the activity feed. When the story's 24h window ends, the tile becomes
  **"Story expired"** unless the author **kept** it on their profile (kept stories still open the
  full viewer). Localized across the supported languages. Same behavior on iOS, Android, and
  desktop for cross-platform parity with "Message the author" post links.

- **Retroactive for older story replies.** Pre-1.4.5 replies that only resealed media (no deep link)
  are matched back to the peer’s (or your) story that was live when the reply was sent — tall crop,
  full story open when still live/kept. **When the story is past 24h and not kept, the DM tile is
  always "Story no longer available"** — never the eternal resealed media thumbnail (hard 24h
  window + association so purged events still swap out correctly).

## [1.4.4] — 2026-08-11

### Fixed — Apple (feed media)

- **Feed videos still painted black letterbox bars over the blurred poster wash.** 1.4.3 cleared
  `AVPlayerLayer.backgroundColor` and stacked the blur under the player; on device CoreAnimation
  still filled the pillar/letterbox regions with opaque black for the whole loop. Photos never hit
  this because `Image` `.fit` leaves those strips transparent.

  Now: size the live player to the video's own aspect (same layout as a photo tile). The layer no
  longer letterboxes at all, so the blurred poster wash fills the strips for the whole loop.

## [1.4.3] — 2026-08-11

### Fixed — Apple (feed media)

- **Feed video letterbox lost its blurred edge wash as soon as playback started.** Photo posts (and
  a video's poster still) use `Image` `.fit`, so the blurred edge wash shows in the letterbox strips.
  The live `AVPlayerLayer` defaulted to an opaque black letterbox fill, which painted over that wash
  for the whole loop — "thumb has the blur, then it disappears when the video starts."

  (Incomplete: clearing the layer background was not enough on device — fixed properly in 1.4.4.)

## [1.4.2] — 2026-08-11

### Fixed — Apple (battery)

- **The 1.4.1 battery park still left a door open on cold background launches.** Settings → Battery
  could still show multi-hour Background time with zero circle activity after the 1.4.1 fix shipped
  in build 470. Root cause: `FeedStore.appIsForeground` defaulted to `true`, and a pure background
  launch (content-available push, VoIP, BGAppRefresh after the process was killed) never fires a
  `scenePhase` `onChange` — so `setForeground(false)` never ran, the 15s/30s heartbeats kept the
  "on screen" cadence, Multipeer still opened a discovery window, and the daily mailbox re-assert
  could seal+upload under a background assertion. Same trap `AudioCoordinator` already fixed for
  silent overnight music.

  Now: seed `appIsForeground` from `UIApplication.applicationState`; re-sync at configure, remote-
  notification, and BGAppRefresh entry; skip Multipeer discovery + daily backfill + immediate
  self-sync fan-out on pocket boots; re-nudge Multipeer only when the user is actually frontmost.

## [1.4.1] — 2026-08-09

### Fixed — Apple (battery)

- **Haven ran for hours in the Background with zero activity.** Settings → Battery showed multi-hour
  Background time while nothing was happening in the circle. Three things stacked:

  1. Every `content-available` push wake (including the storage-owner remint cron) called
     `forceSync()` — Multipeer discovery for ~45s plus hello/roster fan-out to every contact — and
     always reported `.newData`, so iOS never treated the wake as empty.
  2. Backgrounding only *stretched* the idle timers. Any leftover `UIApplication` assertion (media
     backup drain, envelope flush) kept the main runloop alive, so the 15s/30s heartbeats kept
     LISTing and fanning out for the whole assertion window.
  3. The media-backup drain could re-arm every 2s while pocketed whenever the backlog was non-empty,
     holding a background-task assertion each pass. Background tasks also had no expiration handler.

  Now: hard-park Multipeer and park timer due-gates on background; mailbox/sync timers and
  `syncWithContacts` no-op while pocketed; push and BGAppRefresh use `slimBackgroundSync` only
  (inbox + mailbox pull + one upload pass) and report `.noData` on an empty poll so the process can
  suspend immediately; remint-only cron does not sync; media backup does one budgeted pass while
  pocketed and does not re-arm; upload drains install expiration handlers.

### Fixed — Apple + Android + Desktop + relay core

- **A large video could get permanently stuck at "No longer available", with the original sitting on
  your other device.** A chunked blob is 8 MB windows at `haven/media/<ref>.p/<i>` under a tiny
  `HVCHUNK1` manifest at `haven/media/<ref>`, and four separate places treated the manifest as if it
  were the blob. Together they made an incomplete relay copy permanent and undetectable:

  - The **backup probe** asked only whether the manifest key existed. A manifest over a partial chunk
    set therefore read as a finished upload, went into the write-once backup ledger, and was never
    looked at again — so the author's device reported the post as safely backed up while nobody could
    fetch it. It now verifies the final window too, and re-uploads when it doesn't check out.
  - The **own-relay upload discarded its own failure**: `localPut` returns a `Bool` that was thrown
    away, and the caller's `try?` swallowed thrown errors before marking the ledger regardless. A
    window that never landed let the loop run on and write the manifest anyway. A failed window now
    stops the upload before the manifest is written and is not recorded as backed up.
  - **Restore pinned the manifest's source** and pulled every window from it, so a source holding a
    manifest but not all of its chunks was a dead end even with a sibling relay holding the complete
    blob — it was never asked. Missing windows now fall through every reachable relay/bucket, and a
    window that is absent *everywhere* is reported as an incomplete stored copy (repaired in place if
    this device holds the plaintext) instead of retrying the same hole forever.
  - **Relay mesh replication** pulled a manifest and its windows as unrelated keys, in lexicographic
    order — which puts `<ref>` *before* `<ref>.p/0`, so the 100-byte manifest reliably landed and the
    8 MB windows were what got cut off by the per-pass cap. Windows now rank ahead of manifests, and a
    manifest whose windows aren't local is skipped until they are.

  The probe fix, the ledger invalidation and the own-device ask land on all three clients. Android and
  desktop already failed over to the next relay when a reassembly stalled, so only Apple needed the
  per-chunk source fallback; the mesh-replication fix is in `haven-net`, so every relay gets it —
  including standalone Linux/Docker ones.

- **Your own media could only move between your own devices over the local network.** The media ask
  (frames 3/33) fanned out over iroh to *contacts* only, and your own devices are not contacts — they
  live in the account's device roster. The own-device *serve* was likewise nearby-only, while the
  friend path has always mirrored each chunk over iroh as well. So one of your devices could hold a
  video the other needed, both online, and no transport connected them off a shared LAN. Both lanes
  now include your own devices, and a nearby rate-limit no longer abandons a transfer that iroh is
  carrying successfully.

- **"Notify me when it's back" did nothing for your own posts.** `requestMediaWhenAvailable` treated
  "I authored this" as "no peer is needed" — true of the account, false of the device. On a device
  holding no plaintext (a post made on your phone, viewed on your Mac) it logged and gave up. It now
  asks your other devices, which is exactly who has it.

- **A peer asking us directly for media we hold now re-checks our backup.** That ask means a relay
  failed to serve them, which is the only signal in the system that a stored copy has gone bad — and
  nothing listened to it. Throttled to once an hour per ref, and a probe rather than a forced
  re-upload: it re-sends only what a destination actually turns out to lack.

- **Some posts drew no blurred backdrop, apparently at random.** `BlurredMediaBackdrop` loaded once
  via `.task(id: ref)` and, on failure, left itself unloaded "so a later run retries" — but `ref`
  never changes and the view observes nothing, so there was no later run. Both ordinary failures are
  transient (bytes not on disk yet; a video poster that hasn't been cut), so any card built before its
  media arrived kept a flat black letterbox for the life of that card. It now retries on a widening
  backoff for ~2 minutes, ending as soon as the card scrolls away.

- **Videos pillarboxed on a wide window when they could have filled it.** The single-media page height
  was capped at a flat 460pt on anything but a portrait phone. At the ~820pt of card width a normal
  Mac window gives, that page is 1.78:1 — so every clip narrower than that (3:2, 4:3, 1:1) was fitted
  by height and drew blurred pillars either side. The cap is now a minimum page *aspect*, which is
  width-independent: 4:3 and 3:2 fill the card, and only genuinely tall media letterboxes.

## [1.3.1] — 2026-08-03

### Fixed — Apple + Android + Desktop

- **"Post unavailable" for every activity row about a comment.** Reacting to (or replying to) a
  comment is ordinary — the core's `react`/`comment` work on ANY event id — so those rows and their
  push notifications carry the **comment's** id as their tap target. But a comment is not a top-level
  feed item: it lives inside its parent post. Every deep-link screen looked the target up with
  `feed(circle).first { $0.id == target }`, matched nothing, and reported the one failure message it
  has for deleted / not-yours / not-synced. The post was sitting right there in the feed the whole
  time.

  All three clients now resolve an id that names a comment **up to the post that carries it**
  (`FeedStore.post`, `PostLinkScreen`, `openPostLink`) — which also fixes the same tap arriving from
  a notification, since every entry point funnels through that one lookup. The linked comment is
  shown (never hidden behind "show all N comments") and tinted, because landing on a post with a
  dozen comments doesn't answer *which* one was reacted to.

## [1.3.0] — 2026-08-02

### Added — Apple + Android

- **Share into Haven from anywhere, and pick who it goes to.** The share sheet now takes text,
  links, photos, videos **and files** (PDFs, zips, .docx, audio), and asks where they should go: a
  post in one of your circles, a story, or a conversation — a friend or a group DM.

  Files are the new content type on both platforms. On Apple the extension prefers
  `public.file-url` over `public.url`, which is the subtle part: a document shared from Files
  conforms to both, and the URL branch had been turning a real attachment into a `file:///…` string
  nobody could open. The document keeps the name the sender saw. On Android there's a new
  `application/*` + `audio/*` SEND filter, and the ingest moved off the main thread — a shared file
  can be hundreds of megabytes, and reading it on the looper is an ANR. Both platforms cap the
  attachment at the same size, and Android checks the size *before* reading rather than after.

- **Your Haven conversations now appear in the row at the top of every app's share sheet** — the
  same place Messages, Signal and Slack put theirs. Tapping one skips the "where should this go"
  step and opens straight into that thread's composer.

  Apple donates an `INSendMessageIntent` per conversation (`ShareSuggestions.swift`); Android
  publishes long-lived sharing shortcuts with a `<share-target>` (`ShareShortcuts.kt`). Both are
  ranked by recency, both carry the conversation's name and avatar and **never any message
  content**, and both are retracted when the thread is deleted, its circle is locked, or the account
  is wiped. There's a **Settings ▸ Privacy ▸ Share sheet** switch (default on) — turning it off
  erases what was published.

  Locked circles are never suggested, on either platform. A locked circle hides that it exists,
  which a tile bearing its name in every other app's share sheet would not — the same rule Spotlight
  indexing already followed.

- **Android can open a file someone sent you.** It could receive a `file_` attachment and show a
  tile for it, and that was the end of the road — no way to read it, save it, or pass it anywhere.
  A document now has a real page in the feed and in DMs: name, size, **Open**, **Share**, and a
  Download when the bytes aren't on the device yet.

  A `file_` blob is a ZIP, always — the ref carries no filename or type on the wire, so the real
  name only survives inside an archive. Android has no built-in zip viewer, so handing it the
  wrapper would be a dead end for the ordinary one-document case; a single-entry archive is
  unwrapped and the *document* is what gets handed over. Entry names are treated as hostile
  (`../` in a zip entry is the classic path-traversal, and this one is written to disk), so only
  the basename is ever used. The decrypted copy is staged in a cache directory served by a
  `FileProvider` with a one-shot read grant and swept after an hour — never a world-readable path,
  and never Haven's own sealed store.

### Fixed — Apple

- **Tapping Haven in the share sheet looked like the sheet just closing.** The extension had no UI:
  it extracted the attachments, tried to launch the app by walking the responder chain for an
  `openURL:` selector, and completed. That trick isn't a supported way for an extension to open its
  host app, and when it's refused there's no feedback at all — the sheet dismisses and nothing
  happens until you open Haven yourself.

  The extension has a **composer of its own** now: attachment thumbnails, a caption field, and a
  destination list — conversations, circles, or your story. It still doesn't *send* (no identity, no
  engine, seconds to live); it records the decision beside the media and Haven performs the sealed
  send the moment it's frontmost. The difference is that the tap always opens something, and the
  app-launch hand-off is no longer load-bearing: if iOS refuses it, the share is queued rather than
  lost, and Haven no longer asks you a second time where content you already routed should go.

  The picker reads a small snapshot of destinations the app mirrors into the App Group — names,
  ids, and small avatars. **No message content, and no biometric-locked circles**: the extension
  runs outside the app's Face ID gate, so a locked circle is omitted at write time rather than
  filtered at read time.

- **Haven's conversations never appeared in the share sheet's suggestion row.** The donations were
  correct and the `NSUserActivityTypes` declaration was there, but the share extension didn't
  declare `IntentsSupported: [INSendMessageIntent]`. Donating tells the system the conversations
  exist; without an extension that says it can *receive* that intent, iOS has nothing to hand a
  tapped suggestion to, so it draws no tile — silently. Nothing warns about this.

- **One shared video showed up as three attachments**, one of them a document icon. The routing
  sheet drew `refs` verbatim, and a video is three refs — the playable clip plus its poster and
  original companions. It renders `MediaVariants.displayRefs` now, the same contract the feed uses.

- **A direct message sent from the share sheet could vanish.** `FeedStore.sendMessage` returns
  quietly when the engine isn't configured — which is exactly the state a *cold* launch is in when
  `onOpenURL` fires — and the queue entry was deleted regardless of whether anything was sent. The
  only copy of the message went with it. Sending now reports success, the queue keeps anything that
  wasn't delivered, and the drain waits for the engine (and retries) instead of racing it.

- **Tapping a share action didn't open Haven.** A share extension *can* launch its host app — the
  trick is SwiftUI's `@Environment(\.openURL)` fired from the button action itself, while the
  extension still owns user interaction. Requested any later (after `completeRequest`, or from a
  controller callback) iOS drops it silently, which is what made it look impossible. Every action
  now asks for the launch first and commits the share second. Two backstops sit behind it:
  `NSExtensionContext.open` (which does work for share extensions on modern iOS, docs
  notwithstanding) and a responder-chain walk that now matches **`UIApplication` specifically** — the
  earlier version performed `openURL:` on the first responder that merely answered the selector,
  which isn't necessarily the app and quietly does nothing while reporting success.

- **The story editor didn't reliably open, and backing out of it landed on the routing list.** It
  was raised as a full-screen cover over that list by an `onAppear` toggle. When the extension has
  already chosen Story, the composer *is* the sheet — no cover, no toggle, nothing behind it.

- **A share that launched Haven didn't load its editor until you switched tabs and came back.**
  The app opens on `onOpenURL`, which fires before the tab content is composed — so the post draft
  was published to a `FeedView` that had no subscriber yet, and the story sheet was presented into a
  view still mid-launch-transition. Both were dropped silently, and switching tabs just happened to
  re-fire the `onAppear` that pulls the draft. The queue now drains only once the tab UI is actually
  on screen, alongside the existing "engine must exist" gate — same rule, same reason: wait rather
  than proceed and lose it.

- **Sharing twice before opening Haven destroyed the first share.** The App Group inbox was a
  single `payload.json` with the media beside it, so the second share's manifest replaced the
  first's and the app only ever saw the last one. It's a **queue** now — one directory per share,
  each with its own manifest and its own media — and the app drains all of them, oldest first.
  Anything that needs a composer stops the drain and keeps its turn instead of racing for one sheet.

- **A shared post now opens Haven's real composer**, so you get the circle switcher, attached music,
  the location toggle and scheduling — the mini form in the routing sheet had none of it. Same for a
  story, which opens the story editor. A **direct message** is still finished in the share sheet
  itself: it's a person and some words, and making you open the app to type them defeats the point.

- **Backing out of the story editor revealed the routing list underneath** — a "where should this
  go?" question about content whose destination was already chosen. Closing the editor now closes
  the whole thing.

- **People with an emoji instead of a photo showed as a letter** in the share extension's picker,
  the one place in Haven that didn't honour it.

- The extension now asks to open Haven via `NSExtensionContext.open` — the supported call — before
  falling back to the old responder-chain walk. Neither is guaranteed (an extension isn't entitled
  to launch its host app), which is why the share is committed to the queue *before* the attempt.

- Conversations are also donated when you **open** a thread, not only when you send. The suggestion
  row is ranked by donation recency, and donating on send alone under-reported the conversations you
  read most.

- **Stock iOS blue icons in Haven's own share sheet.** A `Label`'s systemImage takes the environment
  tint inside a `List`, and a row `.tint` colours the label, not the glyph — so the icons had to be
  tinted directly.

### Changed — Android

- Shared content no longer lands silently in the Circle composer. That made every share a post in
  whatever circle happened to be active, with no way to send it to one person; it now goes through
  the routing sheet, matching Apple.

### Changed — release process

- **The tag now decides the Play track.** A `vX.Y.Z-rc.N` tag is a release candidate and reaches
  testers only — `internal` + closed `alpha` — and **never production**, not via the `PLAY_TRACK`
  variable, not via a manual `play_track` input. A plain `vX.Y.Z` tag goes straight to
  `production`. Previously *every* tag defaulted to `internal`, so shipping a finished release was
  a manual dispatch somebody had to remember rather than something the tag said.

  Apple's rc channel needs no tag at all: Xcode Cloud already ships every push to `main` to
  TestFlight internal. Submitting to the App Store stays a **deliberate, by-hand step** — an App
  Store version can't be reused, rewound or un-submitted, so it should not be a side effect of a
  tag. Promoting a candidate is tagging the same commit without the suffix, so the build testers
  used is the build that ships.

- `Scripts/asc-new-version.mjs --build latest --wait <minutes>` attaches the newest VALID build of
  a version instead of naming a number. Xcode Cloud assigns build numbers from its own run counter,
  so submitting an XCC build meant looking the number up in App Store Connect first — and hitting a
  build still in PROCESSING meant an error rather than a wait.

## [1.2.3] — 2026-07-31

Apple's 1.2.2 never shipped — it was still in review when this was found, so it is re-cut as 1.2.3
carrying everything 1.2.2 had plus the fix below. Android and desktop 1.2.2 ARE published; Android
takes this fix as 1.2.3, desktop's authoring half is called out as still open.

### Fixed — Apple

- **The phone was still heating up on build 414 — the battery fix had a door left open.** Reported
  on two iPhones, one of them remote over the internet.

  1.2.2 made the media-backup drain honour `MediaBackupBackoff` and stop re-arming every 2 seconds
  while holding a `UIApplication` assertion. That was correct, and incomplete: it assumed `backup()`
  records a stall on **every** failure. Three paths return `false` without recording one —

  - `guard dests.count >= 2 else { return false }` in `mirrorSealedAcrossRelays`, reached whenever
    the local plaintext is gone (an evicted blob, or a queue restored from disk in a later session).
    **A device with one relay is the ordinary case**, so this returns false immediately, does no
    network work at all, and records nothing;
  - the same guard on the mirror path inside `backup()`;
  - `guard await healForbiddenRelays(…) else { return false }`.

  A ref that fails without a backoff entry is never skipped by `shouldSkip`, so the next pass takes
  it again, and the re-arm check sees no window and fires 2 seconds later. Forever — and it is the
  *fastest possible* spin, because the failing guard returns before doing any I/O at all. The
  original battery bug, reaching the same end through a door the first fix did not close.

  The stall is now recorded at the **one choke point**: the drain itself, where `ok == false` means
  "reached no destination this pass" by definition. No path inside `backup()` can escape it.

  Two short gaps (5s, 20s) now precede the long ones. Honouring the backoff everywhere would
  otherwise mean a freshly posted story's media waited a full two minutes after one unlucky attempt,
  and "my friends didn't get it for minutes" is what the priority lane exists to prevent. Two quick
  retries cost 2 wakeups; the spin cost roughly 1,800 an hour.

  Apple-only: Android drains through a coroutine `Channel` rather than a self-re-arming timer holding
  a wake assertion, so it has no equivalent loop.

- **The feed recomputed upload state every second, forever, on the main thread.** Reported as a warm
  phone plus "scrolling the You and Circle feeds is a fair bit choppy — obviously some infinite loop
  eating CPU". It was, and it was in the UI rather than the network layer.

  Each of YOUR OWN media posts renders an upload-state cluster inside
  `TimelineView(.periodic(by: 1.0))`. That ticks once a second per visible cell, forever — including
  for posts uploaded weeks ago whose answer cannot change. On the You feed every cell is yours, so
  the app never stopped. And each tick called, per blob:

  - `MediaBackupLedger.hasAnyRemote` / `hasAny` — implemented as `set.contains { $0.hasSuffix("|ref") }`,
    a linear scan of up to **20,000** strings doing suffix comparisons;
  - `MediaBackupQueue.hasPending` — **four** array scans, `pending` bounded at **10,000**.

  Tens of thousands of string comparisons per second, on the thread drawing the feed. That is both
  the heat while idle and the stutter while scrolling — each frame competed with it.

  Three fixes: the ledger keeps a derived `ref → dests` index (the `dest|ref` set stays the source of
  truth and the on-disk shape) making every lookup O(1); the queue keeps a `Set` of pending refs,
  re-derived at `save()` — the one choke point every mutation already passes through; and a post
  already confirmed on a relay someone else can read drops to an hourly tick, because a
  content-addressed blob's verdict cannot be revoked. Posts still in flight keep the 1s cadence the
  progress ring was built for.

  Found while the phone was unavailable for Instruments — it needs to be unlocked and on USB for
  xctrace to attach, and this was reachable by reading the render path instead.

### Fixed — Apple (feed heat and audio)

Measured on a real iPhone with a device log, before and after, rather than reasoned about.

- **Every feed video was decoded TWICE.** `playerFor` cached the player it built inside
  `DispatchQueue.main.async`, so it returned BEFORE the cache was populated; the next evaluation in
  the same pass missed and built a second `AVPlayer` for the same clip. Both stayed alive, so every
  video ran two hardware decode sessions of the same file microseconds apart — audio playing over
  itself ("static sounding"), a mute toggle that could only reach one of them, and 2x decode per
  video. Hardware decode is not CPU time, which is why six Time Profiler runs showed no hotspot while
  the phone got hot. Instrumented: `player #1`/`player #2` for every clip with an identical cache id;
  after, 17 creations and zero duplicates.
- **`FeedStore` published up to 44 times a second.** `lastSendError` accounted for 64 of 66 publishes
  in a 5-second window: `sendIroh` writes it on every send, and with several targets some succeed and
  some fail, so it genuinely alternates nil → error → nil. Every write invalidated every view
  observing the store — the whole feed. It is a debug-panel value and is no longer `@Published`.
  Idle invalidations went from 44/s to 0.4/s, and idle card body evaluations from 21/s to ~0.3/s.
- **Mailbox key parsing ran on the main thread.** `pollMailbox` filters and sorts every key a relay
  lists, and `SharedStore` is a `@MainActor` enum, so thousands of string operations landed on the
  render thread on every poll — 4.4% of all main-thread samples, and the reason it never reached
  idle. The hosted-relay path already did this off-main; the HTTP and iroh paths now match it.
- **The contact fan-out ran every 1.7 seconds** against a due-gate meant for 60s, because a dozen
  event-driven callers bypassed the timer. A floor in `syncWithContacts` fixed it wherever the
  trigger lives: ~300 log lines/min → 31.
- **A video's audio could start in the background**, and a rebuilt player could start silent while
  the speaker icon read unmuted. Both came from the same shift (players are now built when a card
  reaches the centre): the coordinator now owns a per-post player registry and decides audibility in
  one place.
- **Your own reaction count was pink text on a pink capsule** and vanished into it.

### Changed — Apple (PostCard)

- **PostCard was 1,629 lines; it is 407.** Eleven components came out — header, media, reactions,
  comments, comment field, mute button, pin button, masonry tile, placeholder, carousel dots, file
  page — each owning the state it uses. Three of four global stores are off the card entirely, and
  the media (player cache, carousel page, measured width) is a child view, so paging a carousel no
  longer re-renders a header and a comment list.

### Fixed — calls

- **Public STUN is for users with NO Haven relay — full stop.** A circle that runs its own relay
  never hands its callers' addresses to a third party during ICE, even when that relay announces no
  TURN of its own; the relay's path proxy serves the WebRTC hairpin and media rides that.

  Recorded honestly, because this rule was reverted and restored inside one release: a call came up
  connected-with-no-audio and it was attributed to this rule, since it matches the documented field
  failure the old unconditional fallback was written for. But the same build in the same session
  also placed a call that connected and carried audio over the hairpin, so the rule cannot be the
  whole explanation. **That call remains undiagnosed** and wants a capture from both ends.

  What this makes load-bearing is the hairpin: with a fabric and no usable TURN it is the media
  path, not a rescue. Making it establish reliably is the work — not weakening the privacy rule to
  paper over it.

- **The speakerphone toggle did nothing, in either direction.** The audio session is configured
  `.playAndRecord` with `.defaultToSpeaker`, and under that option `overrideOutputAudioPort(.none)`
  does not mean earpiece — it means *the default*, which is the speaker. Turning speakerphone off
  therefore left the route on the speaker, and `syncSpeakerState` then read `.builtInSpeaker` back
  off the route and flipped the flag returned. The category now moves with the override. The
  audio-recovery path had the mirror bug: it reasserted `.defaultToSpeaker` unconditionally, putting
  an earpiece call back on the speaker mid-call.

### Fixed — battery and responsiveness (Apple)

Measured on a real iPhone with `devicectl --console`, 60s steady-state windows, before and after:
**~300 log lines/min → 31**, and `putHello` drops **~180/min → 2.9**.

- **The media-backup drain still spun after 1.2.2's fix.** That fix honoured the backoff but assumed
  `backup()` records a stall on every failure. Three paths return `false` without one — most
  commonly `guard dests.count >= 2` when the local plaintext is gone, which is a device with a
  single relay, the ordinary case. Such a ref never gets a window, so every pass retook it and
  re-armed 2s later, holding a `UIApplication` assertion. Now recorded at the drain itself, where
  `ok == false` means "reached no destination" by definition, plus two short gaps (5s, 20s) before
  the long ones so a transient blip still recovers fast.
- **The feed recomputed upload state every second, forever, on the main thread.** Each of your own
  media posts renders its cluster inside `TimelineView(.periodic(by: 1.0))` — ticking for posts
  uploaded weeks ago whose answer cannot change. Per tick, per blob, it called ledger lookups
  implemented as a linear scan of up to 20,000 strings and a queue check doing four array scans
  bounded at 10,000. That is the choppy scrolling and the warm idle phone. The ledger and queue now
  answer in O(1), and a post confirmed on a relay someone else can read drops to an hourly tick.
- **The contact fan-out ran every 1.7 seconds.** `startSyncTimer`'s 30s heartbeat and 60s due-gate
  govern the timer only; a dozen event-driven callers bypass it. A floor in `syncWithContacts`
  itself fixes it wherever the trigger lives, with user-visible work (invites, new members) still
  greeting immediately.
- **One call frame became ~60 HTTP PUTs.** The live-call lane was handed every circle; a PUT into a
  circle the destination is not in cannot be read by them. Scoped to member circles.

### Fixed — Apple and Android

- **A video story arrived as a spinner that never finished.** Reported straight after the fix above
  shipped: "my friends got my video story right away but theirs have not loaded yet" — ring present,
  "Downloading story…" forever. Caused by that same fix.

  Selecting the playable ref was right; publishing **only** the playable ref was not. Every video in
  Haven travels with its poster still, and three separate things depend on that companion existing:

  - the receiver has something to draw *immediately* — otherwise the viewer shows a spinner for as
    long as the whole clip takes to transfer, which is what "never loaded" was;
  - `enqueueAuthoredMedia` uploads thumbs and posters **ahead of** big blobs, specifically so the
    placeholder-feeding bytes land first — with no poster there are none to send;
  - `dataSaverPrefetchRefs` skips full videos by contract and falls back to the declared poster, so
    under super data saver a poster-less story prefetches **nothing at all**.

  `CameraView.withPosterCompanions` already existed for exactly this — its own doc records the
  camera path having had the identical bug ("no poster was ever published, so recipients and super
  data saver had nothing either"). The library path now goes through it too, in `postStory`, so the
  companions are re-attached after the picker deliberately narrows to one clip.

  The viewer had to change with it. Companions are published poster-FIRST, so `media.first` is the
  poster — the very trap the picker fell into — and reading it would have rendered every video story
  as a frozen frame again. The viewer now resolves through `displayRefs`, requests the poster
  alongside the clip, and draws that still under the progress ring while the video transfers. A
  still with a spinner reads as loading; a black screen reads as broken.

  **Android had the same bug independently, and older.** Its `postStory` publishes a single ref
  through `withThumbMarkers` and never attached a poster either, so an Android video story has always
  arrived poster-less — same spinner, same dead data-saver prefetch. It now routes through the same
  companion step (`LocalMedia.ensurePosterImage`, which already existed), and its viewer resolves
  through `MediaVariants.displayRefs` for the same reason Apple's had to.

- **An Android camera story uploaded the raw recording.** `StoryCameraScreen` read the finished
  capture's bytes and handed them to `LocalMedia.store`, which only hashes, seals and writes — no
  transcode, no companions. The post, DM and share-sheet gallery paths have always gone through
  `prepareVideo`, and iOS's camera optimizes too (`addVideo` → `prepareVideo`), so this was the one
  capture path on either platform shipping video at whatever bitrate the encoder happened to pick.
  It now runs `prepareVideo`, which also mints the poster still from the OPTIMIZED bytes — the still
  a receiver draws while the clip transfers.

  Worth stating plainly since it bounds the fix above: **Android stories are camera-only.** A story
  can only be captured, never picked from the gallery, so the library-selection flow this release
  fixes on iOS has no Android counterpart yet. That is a feature gap, not a bug.

### Known gap — desktop

- **A desktop-authored video story still publishes no poster.** Same bug, but the fix is not the same
  size: desktop has no video-poster generation (its `posterFor`/`stillFrom` stills are a client-side
  render cache, never stored as a media ref) and `post_story` takes a single `Option<String>` rather
  than a companion list. Deliberately not rushed into a release cut. Desktop as a VIEWER is already
  correct — `storyContentNode` resolves through `displayMediaRefs`, so poster-first stories from
  phones render as video, not as a still.

## [1.2.2] — 2026-07-31

macOS 1.2.1 is live and iOS 1.2.1 was in review, so this began as one fix riding its own version
rather than waiting for them. It grew: build 412 is what shipped, and it carries everything below.

### Fixed — Apple

- **The phone ran hot, and never slept.** Reported as "why is my iPhone warm from using Haven for
  1 minute" — and the battery screen said what the minute could not: On Screen 1m, **Background
  4h 45m**, 15% of the day's battery.

  The media-backup drain took a `UIApplication` background-task assertion, ran five jobs, requeued
  whatever failed, and re-armed two seconds later whenever the lanes were non-empty. On a phone
  whose relays are unreachable that condition is *always* true, so it dialled dead destinations
  every two seconds forever, holding an assertion each pass — iOS was never permitted to suspend
  the app. The log is a wall of `relay dial in cooldown` → `backup NO-DEST` → `RETRY … requeued`.

  The brakes already existed and were correct: `MediaBackupBackoff` grows the retry gap from two
  minutes to an hour, and `backup()` records every stall faithfully. But `shouldSkip` had exactly
  one caller — the enqueue sweep in `FeedView` — and the drain that actually runs the work never
  consulted it. Written, and wired to nothing. The drain now filters both lanes through it, and
  re-arms only when something is genuinely due.

- **A video picked for a story published as a photo.** Reported as "it only loads the first frame".
  That was literal. Picking a video does not yield one ref — it expands to its companion group, and
  `composeVideoMedia` builds that group **poster-first** so a feed tile has something to paint
  immediately: `[poster, posterMarker, playable, original?, originalMarker?]`. The story picker took
  `refs.first`, which is the poster: a still of frame 0. The composer was handed an image, and the
  story faithfully published an image. The clip processed correctly and was then thrown away.

  Selection now runs through `MediaVariants.displayRefs`, which drops posters, thumbs, originals and
  markers. Deliberately still ONE ref: `StoryDraft`'s `refs` are separate *clips*, each posted as its
  own story, so passing the whole group would publish the poster as a second silent photo story
  beside the real one.

### Changed — every platform

- **Public STUN is now a last resort, not a default companion.** Requested rule: reach for ICE/Google
  STUN only when no Haven relay is available to the parties on the call.

  | Fabric | TURN                | ICE                                                    |
  |--------|---------------------|--------------------------------------------------------|
  | no     | none / private only | Google STUN (nothing else can pair two home NATs)      |
  | no     | public              | circle TURN + STUN on the same host                    |
  | yes    | any (incl. none)    | circle TURN/STUN if present — never Google             |

  Before, Google was appended whenever no *publicly reachable* TURN was configured — including when
  a perfectly healthy fabric was present. A circle running its own relay still disclosed its callers'
  addresses to a third party during ICE, purely because that relay had no TURN of its own. A fabric
  counts as an available relay even with no TURN, because the relay's path proxy serves the WebRTC
  hairpin: media has a route that never touches anyone else.

  **The risk, stated plainly, because this re-opens a documented field failure.** The Google fallback
  was added after a relay advertised a Docker-internal `turn:172.20.0.2:3478`, leaving both phones
  with one dead server, no STUN, and host candidates only — calls that "connected" carrying zero
  media. The no-fabric half of that case still applies (an unreachable private TURN is not an
  available relay) and is now pinned by a test on every platform so the last resort cannot be deleted
  by accident. The fabric half is a deliberate trade of a limp-through path for not talking to Google
  — sound now in a way it was not when that fallback was written, because the hairpin did not then
  exist.

  Landed on Apple, **Android and desktop in the same wave.** On Android this meant repairing a split
  brain: `FabricIcePolicy` already encoded the rule, but `CallManager.iceServers()` deliberately
  overrode it and added STUN anyway — and `FabricIcePolicyTest` carried a warning saying it pinned
  "the POLICY OBJECT, not the caller's behaviour". A green run proved nothing about any device. The
  policy object now returns the final server plan, the caller only translates it into WebRTC's types,
  and the tests assert what actually ships. Two stale comments went with it: both claimed Android had
  no media hairpin, which stopped being true when `CallHairpin`/`CallMediaBridge` were written — and
  that claim was the stated reason for overriding the policy in the first place.

### Fixed — every platform

- **Automatic media repair announced itself on Apple and desktop.** 1.2.1 silenced this on Android
  and nowhere else — the commit is `fix(android): …`, and its only Apple change was the version
  number — so an iPhone or a Mac still woke people with "X put back the media you asked for" for
  media they had never asked about. A night of repair, a stack of notifications.

  One set was doing two jobs. The held-but-unreadable sweep asks a post's author to re-seal media it
  cannot decrypt — automatically, constantly, with no user involved — and that ask wrote to the same
  `MediaWantedStore` the "Notify me when it's back" button uses. When the author answered, the gate
  (`isWanted`) could not tell a person's request from the plumbing's, so both notified. The manual
  asks are now a separate, persisted subset, and only they are announced; everything else still
  fetches silently, which is the part that matters — the picture appears either way.

  Two more, found on the way:
  - The **"We'll tell you when it's back"** label read the shared set on ALL THREE platforms, so an
    automatically-asked ref promised a notification that deliberately never comes — and hid the
    button that would have earned one.
  - Android's manual set was **in memory**, so a genuine ask quietly stopped earning its
    notification if the app restarted before the author came back online. Authors are offline for
    days; that is the normal case, not the edge one. Persisted now, like Apple's and desktop's.

## [1.2.1] — 2026-07-30

Tester reports across Android and Apple. Nothing in `core/` moved — these are client fixes, so
1.2.1 is re-cut rather than bumped.

### Fixed — Apple

- **The Mac froze for ten seconds at a time while hosting a relay.** Every local-store accessor on
  `RelayHost` had been made `nonisolated` so its file I/O could not land on the thread drawing the
  UI — every one except `localTouch`, which is the most expensive of the set. A TOUCH is the
  mailbox liveness stamp: one `open` + `set_modified` + `close` **per key**, and `touchHeldKeys`
  hands it every mailbox key the device has ever ingested for a circle. On a real hosting Mac that
  is ~12,000 files of synchronous I/O in a single call, on the main thread.

  What hid it is that the caller looks correct: `backfillMailbox` already wraps the whole sweep in
  `Task.detached`. But `SharedStore` is `@MainActor`, so `await SharedStore.touchHeldKeys(…)` from
  a detached task hops straight back onto the main actor and runs the loop there. Sampling the
  shipping build showed the main thread spending 56% of a 15-second window inside it — `open`,
  `fsetattrlist`, `clock_gettime`, `close`, in a tight loop, which is `touch_now` in
  `core/haven-net/src/blobstore.rs` exactly. `localTouch` is `nonisolated` now like its siblings,
  and both call sites run the batch (and the re-PUT of any misses) off-main.
- **An Activity row opened a blank page instead of the conversation (iOS).** Tapping the row asked
  for the Messages TAB and published the thread to push in the same turn, so the tab received a
  push while it was still becoming visible — and SwiftUI dropped it. Instrumented runs show the
  destination being built three times with the correct circle and its body evaluated once against a
  perfectly healthy thread (`known=true msgs=4`), with an empty page and a lone navigation bar on
  screen. Every path that worked — a list row, a pinned tile — pushed while Messages was already the
  current tab; this was the only one that did not. The tab switch now lands before the thread is
  published, and the push itself still waits a runloop turn (both are needed; neither fixes it
  alone).

  Two plausible-looking explanations were wrong and are recorded so they don't get re-derived: the
  thread id was never bad (one run showed `known=false`, which turned out to be stale demo-seed
  data — on a clean container it is `known=true` and still blank), and pinning was not causal, it
  only shifted the timing by changing what the list draws. A first attempt shipped in build 404 on
  the pinning theory and fixed half of it, which is why the report came back.

  `HavenUITests.testActivityRowOpensDMAfterItWasOpenedAndPopped` now encodes the full sequence —
  open the thread, back out, Circle, Activity, tap the row — because the trigger is the *pop*, and
  two manual checks that skipped it both reported a fix that wasn't one.
- **A video in a DM had no sound control.** The full-screen viewer is where a DM's video plays and
  it carried no speaker chip — the clip opened at whatever the global choice happened to be, with
  no way to change your mind without backing out. Adds the same glass chip in the same
  bottom-right position the feed's videos have always had, writing the same persisted preference
  (not a second, viewer-local one), and the running player now follows a mid-video toggle instead
  of reading the volume once at open.

### Fixed — Android

- **The Circle title bar grew to five lines tall.** The circle name was measured first with the
  whole bar to spend, so a long one ("Android Supremacy") took the width and left the connection
  chip a few dp. A squeezed `Text` wraps by CHARACTER: "Connected" came out as `Co / nn / ec / te
  / d`, the bar grew to match, and the add-friend button was pushed clean off the right edge. The
  name is now the elastic element — the status and the button are measured first and always get
  their intrinsic size, the name takes what is left and ellipsizes — and every status label is
  `softWrap = false`, so the bar can run out of room without ever growing downward. Reproduced at
  a raised display size, where it was five lines; now one row on any density.
- **The DM composer left ~80dp for the message you were typing.** Camera, photo, song, voice and
  a ⋮ menu each held a fixed 40dp slot, so most of a phone's bar was spent before the text field
  was measured. They collapse into a single `+` menu (iOS Messages parity), which also carries
  secret and disappearing; disappearing keeps a chip outside the menu because it is the one choice
  with no other trace on screen.
- **System back always closed the app.** Haven navigates by state, not by a fragment stack, so
  every back press fell through to the activity — from a DM, from Settings, from any tab that
  wasn't Circle. Back now walks back: it leaves a conversation, pops a Settings sub-section,
  closes the Connect / Activity / post sheets, minimizes a call (and is swallowed entirely while
  one is ringing), and returns a non-Circle tab to Circle. Circle is the root, so back from there
  still leaves the app — the one case where exiting is right.
- **An invite link needed two taps to open the right screen.** `MainActivity` ran in the default
  `standard` launch mode, so a tapped link started a SECOND activity while the first was still
  alive and composed. Two `RootScreen`s then raced to consume the one pending link from a
  process-wide inbox; the backgrounded one usually won, and the freshly-launched one found the
  inbox empty and opened Connect on its own invite QR. The activity is `singleTask` now (one
  instance, one composition, links arrive at `onNewIntent`), and the link is taken from the inbox
  by `RootScreen` and passed to `ConnectScreen` as an argument rather than read out of a global
  from inside the screen.
- **The Circle feed could come up empty until you left the tab and came back.** `HavenNet.init()`
  runs from a `LaunchedEffect`, so it necessarily lands after the first composition: `CircleScreen`
  had already called `engine.feed()`, caught the not-yet-initialized failure and cached the empty
  result in a `remember` keyed on `feedVersion`/`circlesVersion` — neither of which init moved. The
  empty feed was then final until some unrelated event bumped a version, which is exactly why
  tapping Messages and back again "fixed" it. Boot now bumps both keys on the way out of `init`.

Also: `CallWireTest` had not compiled since hangup frames started naming their session in 1.1.5,
so the Android unit suite was failing to build rather than failing a test. Updated to the current
wire shape (123 tests, green).

## [1.1.5] — 2026-07-27

Responsiveness and reliability pass on what 1.1.4 shipped, plus a night of live testing on a
real iPhone, a real Android phone and the NAS relay. 1.1.4 was pulled from App Store Connect
and the Microsoft Store before general release.

### Fixed

- **The call-media hairpin has never worked, on any platform.** Three faults stacked. The free
  quick tunnel pointed at the media server (`:8674`) instead of the path proxy (`:8675`), so
  `/webrtc/hairpin` AND the iroh DERP fabric were 404 from the internet — the path proxy exists
  precisely to fan one hostname out to all three. The proxy then relayed backend responses
  verbatim, advertising HTTP/1.1 keep-alive while closing after a single request, so cloudflared
  pooled the socket and the next request died with "broken pipe" (this was quietly costing media
  fetches too). And `Sec-WebSocket-Key` was matched against two hand-picked spellings, while Go
  canonicalises to `Sec-Websocket-Key` — capital W, lowercase s in "socket" — so every upgrade
  through cloudflared fell through to `None` and the handler bailed *before writing a response*.
  That last one hid the longest because `curl` and `nc` send the conventional spelling: direct to
  the origin it always returned 101. It worked on the LAN and failed over the tunnel, every time.
- **Five CallKit transactions assumed they would succeed (iOS/macOS).** Mute, answer, decline,
  end and start each requested a transaction and trusted a provider callback that may never
  arrive — no error to catch, no callback to act in, so the tap did nothing. The worst was start:
  no invite was sent at all, leaving "Calling…" forever while the callee's phone stayed silent,
  which is indistinguishable from being ignored. Mute additionally was never a logic bug at all —
  `callButton` is an `Image`, and SwiftUI hit-tests an image against its rendered glyph, so only
  taps landing on the mic strokes counted.
- **A stale hangup could end any call, on every platform.** The handler never checked the session
  id, and Android and desktop did not even send one. Hangups are retransmitted and relays deliver
  them late, so a BYE from a call that ended minutes ago tore down whatever was running.
- **Incoming calls never rang an Android phone.** The call existed only as in-app UI, so it was
  seen only if Haven happened to be open. Adds a call notification channel with a full-screen
  intent and Answer/Decline. Answering also had to bring the app forward first — Android 10+
  blocks background activity starts from a receiver, so accepting there connected a call with no
  UI and no way to end it.
- **"Start over" kept the device identity (Android).** Every store wiped by the reset committed
  asynchronously and raced `Runtime.exit(0)`. Losing the device seed produced a device whose id
  was unchanged while its account was new, so every peer still mapped it to the old account and
  dropped its call frames as forgeries — calls hung up the instant they were answered, and media
  sealed under it could never be opened.
- **Media that could never arrive starved media that could.** The restore queue is serialized and
  insertion-ordered, so one circle's permanently-unopenable backlog owned it and a DM's media was
  never requested at all. Posters also queued behind full-size video, so tiles fell back to
  generating a poster locally — exhausting VideoToolbox decode sessions to redo work the sender
  had already done and shipped.

### Changed

- **"Add — new posts only" is gone.** A circle is keyed by a shared epoch: joining it hands over
  the key that opens the circle's content, and the relay serves that content to any current
  member. The choice could be honoured in the UI and nowhere else. Adding someone to a circle
  shares that circle, and the dialog now says so rather than implying a boundary the design does
  not have.

### Fixed (from the earlier 1.1.5 pass)

- **Answering a call could kill the app (iOS/macOS).** `WebRTCCall`'s constructor called
  `fatalError` when `RTCPeerConnectionFactory` returned no peer connection — and the factory
  returns nil when it REJECTS THE CONFIGURATION, which is not ours to control: `iceServers` is
  built from `haven.fabric.turnUrls`, whatever the circle's relay advertises. One entry WebRTC
  won't parse invalidated the list, and the accept path (`startMesh` → `connectPeerIfNeeded` →
  the constructor) then terminated the process at the exact moment of picking up. A bad ICE
  server should cost you server-reflexive candidates, never the process: construction now tries
  the circle's config, then plain STUN, then no servers at all, and a genuine refusal surfaces
  as a failed call instead of a crash.
- **Desktop calls had no path across the internet.** Desktop's ICE policy still returned an
  EMPTY server list whenever a fabric was configured — host candidates only, which works on a
  LAN and cannot complete a single call between two home NATs. Apple and Android both corrected
  this after the field report where a relay advertised a Docker-internal TURN host; desktop was
  the last platform still doing it. It now derives STUN from the circle's own TURN host and
  falls back to public STUN only when the circle offers no publicly-routable server itself.
- **Posts took minutes to appear after a relay already had them (iOS, Android).** The mailbox
  poll shared its idle back-off with the contact fan-out, and that back-off measures
  INTERACTION, not attention — so reading the feed for 30 seconds without tapping put an iPhone
  on a ×4 multiplier (45s → 3 minutes), then ×10 (7.5 minutes). The two have very different
  costs: the fan-out is hello + roster sealed to every contact and is the thing that cooked
  phones; the poll is one LIST of your own mailbox. The fan-out keeps stretching exactly as
  hard as before. The poll is now capped at 2× base while the app is on screen, and its
  heartbeat no longer quantises the due time up by half its own interval.
- **A compressed video attached to nothing visible (iOS).** Both composer trays required a
  decoded bitmap before drawing anything, with no final `else` — so an attachment with no
  pixels vanished from the tray entirely. A just-encoded video hits that exactly: the poster
  frame is cached as nil whenever `AVAssetImageGenerator` can't cut one, and the thumbnail
  lookup then returns nil now and on every retry. The clip was attached and would have posted
  fine; the composer just never said so. Every attachment now draws a tile — the picture when
  there is one, a labelled glyph when there isn't. The DM tray additionally drew nothing at all
  for files, and only ever showed the FIRST attachment on Android.
- **"Media still loading…" over a photo you could already see.** A post whose bytes were simply
  still syncing fell through to the spinner branch even when its thumbnail was on screen and
  sharp. Progressive loading needs no narration: the thumb sits there and the full-resolution
  image cross-dissolves over it. Android cross-fades now too, instead of cutting.
- **DM threads scrolled themselves to an unusable position (iOS).** An open conversation
  re-scrolled on every change to the ACTIVE CIRCLE's feed — every sync tick, reaction, comment
  and story anywhere in that circle — which is the "it jumps somewhere random every few
  seconds" report. A DM's scroll may now only be moved by that DM. Scrolling also targets a
  zero-height end-of-thread marker rather than the last bubble, whose `.bottom` anchor resolved
  against the composer-sized content inset (and, for a bubble taller than the screen, against a
  frame it couldn't show) and landed short of the bottom.
- **Notification taps could leave a request stuck (iOS).** `@Published` publishes from
  `willSet`, so the handlers that cleared `openThread` / `requestedTab` inline ran before the
  store had written the value and were immediately overwritten. The request stayed pending
  forever: it replayed on every later subscription, and a second tap on the same conversation
  published a value that was already there, so nothing pushed at all. A `dm:` id from a
  notification is also now matched against known threads by PARTICIPANTS, not just by text, and
  an unpopulated circle list no longer reads as "you don't have this conversation".

### Added

- **Android can relay call media when ICE fails.** Apple and desktop have fallen back to the
  `/webrtc/hairpin` WebSocket for hard-NAT peers all along; Android's references to that fallback
  were *comments describing code that was never written*, so an Android leg whose ICE could not
  pair had no media path at all — the call rang, was accepted, and sat in "connecting" forever.
  That is the report about calls to and from Android never connecting. Android now has the full
  bridge: audio on its own `AudioRecord`/`AudioTrack` pair at 16 kHz mono with the platform
  AEC/NS/AGC bound to the record session, video through `MediaCodec` H.264 with the frame's
  rotation applied on the GPU by WebRTC's own renderer, a jitter buffer, and the same
  `[type][seq][ptsMs]` framing Apple uses — byte-for-byte, since all three platforms relay through
  the same proxy socket. It comes up alongside ICE rather than after it gives up, and tears itself
  down the moment ICE recovers so a call never runs two media pipelines at once.
- **Tapping a story's cloud badge opens "which relays hold this" (iOS/macOS).** The badge
  already answered "did this reach a relay?" with one glyph, and looked like a button
  everywhere else in the app. It now opens the same backup-detail sheet as posts and DMs.
- **"Where this is stored" on Android and desktop.** The which-relays-hold-this sheet was
  Apple-only, so on the other two platforms the only way to learn which relay actually had your
  photo was to read logcat or the desktop log. Both now group by relay with a per-relay count
  ("3 of 4") and call out the case where only this device's own in-process relay has a copy —
  which looks backed up and is unreachable to everyone else.
- **Disappearing messages on desktop.** The engine takes `retention_secs` and desktop passed a
  hard-coded `None` for every post and DM, so the same account could set a disappearing message on
  a phone and not on a laptop. Both composers now offer it (per-post in the feed, sticky per
  conversation in a DM, matching Apple).
- **Active-speaker highlight on Android and desktop.** Apple polled WebRTC's audio-level stats to
  show who is talking in a group call; the other two just showed a grid. Same 0.02 threshold and
  two-poll debounce everywhere, so all three highlight the same person at the same moment, and a
  1:1 call skips the polling entirely.

### Fixed (parity)

- **Apple↔desktop hairpin media never worked.** Desktop sent and expected BARE PCM while Apple
  frames every packet `[type u8][seq u16 BE][ptsMs u32 BE]`. Apple dropped every desktop frame as
  malformed and desktop played Apple's header bytes as audio, so the fallback that exists to rescue
  a call when ICE fails only ever worked between two desktops. Desktop now speaks the shared
  format.

## [1.1.4] — 2026-07-26

### Added

- **Peers find each other without a shared relay (all platforms).** A contact holds
  your ACCOUNT id — that is what an invite/QR carries — but has to dial your DEVICE
  ids, and the only two ways to learn those (your signed roster, an invite `?d=`
  hint) both need a route to arrive in the first place. Two peers with no relay in
  common therefore had no route at all, even with both devices online and iroh
  perfectly able to hole-punch between them. Haven now publishes the account →
  device mapping in the public pkarr directory under the account key, and resolves
  it for exactly the members it cannot otherwise reach. The record is a signed
  packet, so only that account can write it; even so it is treated as a dial hint,
  never an authorization — content stays sealed to the circle epoch key and inbound
  frames stay gated on the signed roster, so a stale or hostile record costs one
  wasted connect and nothing more.
- **Deleted relays can be restored (all platforms).** "Delete now" used to be the one
  action with no way back: it drops the relay entry, every circle association and the
  default pick, and a relay is a 64-character node id. Deletions are now archived for
  30 days and offered on the Relays screen; Restore puts the relay back in the circles
  it served.

- **In-app Activity list (all platforms).** A bell with an unread badge opens a
  time-ordered list of everything that happened to you — reactions and comments on
  your posts, new posts and stories, DMs, votes, connections, circle adds, linked
  devices — each row tapping straight through to the exact post, story, or thread.
  Derived entirely from already-synced circle data (a new `activity()` reduction in
  core, one FFI for all four platforms); read-state syncs across your devices
  (`setting:activitySeenAt`), so reading on the phone clears the bell on the Mac.
  No server, nothing new stored remotely.
- **Notification taps open the exact content everywhere.** Sealed push banners now
  carry the post id (including for freshly-authored posts, via a new
  `last_authored_event_id` FFI) plus targeted fetch coordinates; Android and desktop
  notifications finally attach deep links at all (they used to just open the app), and
  a new story route opens the story viewer directly. Circle taps no longer open a
  blank sheet on iOS/macOS.
- **Push→content gap closed.** The Notification Service Extension now *fetches* the
  announced envelope (single targeted GET via a relay directory mirrored into the app
  group) and prefetches thumbnails before the banner is even shown; iOS alert pushes
  carry `content-available` so a backgrounded app wakes and syncs before you open it;
  app-open consumes push hints first — hinted circles and refs jump the queue ahead
  of the general sweep. macOS does the same in-process; Android/desktop prefetch media
  before firing their local notifications.
- **Media rides with its post.** Photos mint a tiny thumbnail that uploads first and
  renders (blurred, correctly sized) the moment the post arrives; fresh posts' blobs
  upload in a priority lane ahead of backfill; authors announce "media landed" to the
  circle so receivers fetch immediately instead of polling; fresh refs retry on a tight
  bounded backoff; chunked (>256 MB) relay downloads resume from the last chunk instead
  of restarting; and placeholders are honest — downloading with progress, "waiting for
  sender", or a terminal state with Retry / Ask-for-it-back.
- **Relay delta-LIST.** Mailbox polls send a content digest; an unchanged mailbox
  answers `204 No Content` instead of re-shipping the full key list every 30–45 s —
  the single biggest recurring radio cost while idle. Old clients/relays are untouched
  (graceful fallback both ways).
- **Full cross-device E2E suite with perf gates** (`soren run Haven e2e`): iOS sim +
  Android emulator + isolated mac stub + Tauri desktop on one fleet, exercising posts,
  stories + captions, DMs, reactions, comments, files, music cards, profile edits, and
  circle membership — asserting convergence on every device, gating on propagation-
  latency budgets, and failing on >2× run-over-run regressions. The mac leg is always
  the isolated QA stub; personal accounts can never be touched.

- **Bundled Cloudflare Quick Tunnel for desktop + haven-relay.** Serious always-on relays can expose
  the HTTP media interface over a free `*.trycloudflare.com` HTTPS URL without port-forwarding or a
  user-installed `cloudflared` CLI. Desktop (Windows/macOS/Linux) ships the official Apache-2.0
  binary via Tauri `externalBin` (`tools/fetch-cloudflared.sh`); `haven-relay` downloads it next to
  itself on first tunnel use. Auto-on when no stable `--http-url` / public URL is set; `--no-tunnel`
  or a manual public URL disables it. Hostname is ephemeral (changes on restart).
- **Video posters ship with every video.** Attaching a video always cuts a compressed JPEG still and
  publishes it alongside the playable clip (`poster:<video>:<image>` marker). Super data saver and
  Places can render the card without downloading the video bytes.
- **Also send original.** Settings ▸ Also send original (or auto-optimize off) keeps the camera file
  as an `orig:` companion next to the optimized playable. Recipients see **Show original** in the
  post menu only when that companion exists.
- **File / folder attachments.** Posts and DMs accept arbitrary files and folders via Files… — they
  are zipped into a `file_` content-addressed blob and shared like any other media.
- **Super data saver** (Settings). No autoplay of video or attached music; feed prefetches posters /
  images / audio / files only; videos download when you tap play.
- **Public relay URL field** on the in-app relay toggle. Point friends at a Tailscale MagicDNS name
  or free tunnel to `:8674` so the plain-HTTP media path works without leaning on iroh for blobs.

### Fixed

- **Field-test wave (mom test): call media, DM/story loss, relay sleep, blur, copy.**
  (1) *Calls connected with zero audio/video*: the dockerized relay advertised its
  container-internal IP as the TURN host (`turn:172.20.0.2:3478`) and the client ICE policy
  made that dead entry the ONLY server (no STUN). Relay now refuses to advertise
  container/unroutable addresses (absent TURN beats poisoned TURN) and warns how to set
  `HAVEN_RELAY_TURN_PUBLIC_IP`; clients derive STUN from the circle TURN host and add
  Google STUN whenever the circle has no public server. Also: renegotiation answers were
  dropped forever after the first negotiation (`remoteDescription != nil` guard), wedging
  video/screen toggles — answers now apply whenever an offer is in flight. The call label
  says "Connecting media…" until ICE is actually up instead of lying "Connected".
  (2) *DMs/stories silently lost*: the pending-epoch buffer dropped the NEWEST envelope
  when full at 512 — and stalled circles sat at cap full of permanently-dead entries.
  Now evict-oldest, plus a drain-time GC for envelopes whose epoch keys are provably
  pruned everywhere. Stories additionally got a 48 h re-seal grace on the author-side
  export purge so a late receiver can still reconcile (display still hides at exactly 24 h).
  (3) *Mac relay slept*: new "Keep this Mac awake while relaying" toggle (idle-sleep
  assertion; honest copy — a closed lid still sleeps).
  (4) *Black letterbox behind post media on iPhone*: the backdrop discarded its decoded
  bitmap and re-peeked an NSCache that iOS purges under pressure; it now keeps the decode
  like the front tile always did.
  (5) Copy: "Ask for it back" → "Notify me when it's back", plus a settings-wide pass
  shortening thirty-odd verbose explainer strings.
- **The 55 GB jetsam kill: overlapping mailbox pulls stacked unbounded ingest batches
  (Apple + Android).** Keys are marked seen when the ingest batch RUNS (inside the engine
  queue), but the fetch-time filter reads the seen-set immediately — so with no
  single-flight guard, every overlapping `pullMailbox` re-fetched the same 200 unmarked
  keys and appended another duplicate batch. Once a legitimate 8-circle re-open dumped
  ~8k keys, polls outran the batches and the queue grew to a jetsam kill in 8 minutes
  (`+7747 next poll` frozen across polls was the fingerprint). Pulls are now
  single-flight with coalescing on Apple and Android (desktop was already serialized
  with inline marks). Also: the re-open-after-key-commit seen-wipe now waits for a
  POSITIVE fully-drained proof (real listing, nothing new, nothing deferred) instead of
  firing on a 10-minute clock — any wipe cadence shorter than the ~30-minute drain kept
  the backlog permanently full, and a transient empty LIST must not fake "drained".
  While a backlog is outstanding the poll scheduler holds base cadence instead of the
  idle stretch, so drains finish in ~30 minutes rather than hours.
- **Three per-call crypto/syscall storms behind the residual Mac heat (Apple + core).** Live
  `sample`s of the b350 direct-run found the main thread split between (1) a Secure-Enclave
  ECIES unwrap on EVERY `storedSeed()`/`currentNodeHex()` call — RelayClients' self-dial
  guard alone called it per relay per circle per poll (now session-cached, invalidated on
  every seed mutation; the seed already lives in engine memory, so no new exposure),
  (2) a full `getifaddrs` interface walk per URL-plausibility check (now 15 s TTL-cached),
  and (3) `http_auth_header` deriving the ENTIRE hybrid post-quantum identity from seed on
  every signed HTTP request — hundreds per poll while draining a mailbox backlog, ~10 GB of
  Malloc-Small churn (the seed→signing-secret derivation is now cached in the FFI; the
  per-request transcript signature is untouched). Also: the activity bell badge offset no
  longer displaces the glyph — the bell stays centered and the count tucks inside the glass
  circle's own padding.
- **The standing every-few-minutes CPU/heat storm on every device (core + Apple).** The
  periodic full-history re-send was cheap for the *sender* since the b344 gen-cache — but
  every *receiver* still decrypted the entire blast under the engine lock just to discover
  it was all duplicates, every cycle, on every linked device and history-sharing peer,
  scaling with total history forever (100%-duty engine batches in the b349 beachball
  sample; the hot iPhone). Two halves: `receive()` now rejects re-delivered key-commit and
  epoch-event envelopes by outer-bytes BLAKE3 hash *before* the engine lock (sealing is
  deterministic, so identical bytes provably can't change state; session-scoped so a
  restart, circle leave, or member purge always re-ingests; MLS/roster/legacy tags still
  process every delivery — they may legitimately park and complete via re-delivery), and
  the sender now skips blasting a circle whose change generation hasn't moved since that
  target last got it (new-this-session targets still get one; the mailbox upload also
  de-duplicated from once per envelope *per target* per cycle to once per generation).
- **Mac beachball, render half: the feed re-paid a full text scan per message per frame.**
  Every SwiftUI invalidation re-ran an NSDataDetector pass per visible post/comment and
  re-spliced URLs out of every DM bubble (`range(of:)` loops) — during a sync burst that's
  the whole feed, several times a second, on the main thread (the 100%-pegged 5-second
  sample). `LinkScanner.urls`/`stripping` are now memoized on the exact body text
  (NSCache, pressure-evicting), so re-renders cost a dictionary hit.
- **Main thread no longer opens sealed call/media frames.** The call-frame preamble
  (unseal + device→account roster resolution) ran on the main actor per frame — and
  frames 30/31/32 burst during media sweeps, so each one parked the UI on the engine
  mutex for as long as any storm held it. The crypto now hops through EngineGate off-main
  and only the dispatch returns to the main actor.
- **Instant beachball on 348: duplicate envelopes were re-fetched forever (all clients).**
  The mailbox marked a key seen only when `receive()` reported a change. Once epoch-key
  convergence made re-applied commits honest no-ops, any circle whose seen-set had been
  wiped by the earlier storm re-fetched and re-decrypted its whole mailbox — 200 envelopes
  a pass, several passes a second, under the engine lock (6.3 GB in 105 s). A processed
  envelope is now marked seen regardless of the result: `false` means duplicate (nothing
  left to extract) or buffered — and the pending buffer is durable precisely so the
  mailbox copy is redundant. Held hellos still keep their slots.
- **Media stuck on "Waiting for sender…" while the blob sat on the relay (core + relay +
  all clients).** A CLI relay's HTTP front door only ever reached clients as a pasted wire
  string — so a relay that gained (or rotated) its free-tunnel URL after adoption left
  every client fetching media from a front door they never learned: the mailbox kept
  flowing over iroh, media silently died cross-NAT (the blob dial drops datagrams), and
  the post metadata arrived without its picture. Relays now publish their CURRENT
  interface (public URLs + token + DERP/TURN, generation-stamped) into their own store
  under `haven/relay/__interface__`, served read-only to the members/fleet they already
  serve — the same audience the sealed frame-19 announces reach. Clients that reach a
  relay over iroh but hold no usable HTTP interface fetch it, adopt it, and re-announce
  frame-19 so members with no iroh reach (including older builds) learn the URL from the
  mailbox. Hooks: mailbox poll's iroh fallback, and the media-restore full miss. The Mac's
  in-process relay publishes the same doc on every front-door change.
- **Activity bell badge clipped by the toolbar capsule (iOS).** The unread count was
  offset outside the button's bounds and the Liquid-Glass toolbar clipped it; the badge
  now sits inside padded headroom within the clip shape.
- **Runaway re-ingest storm on relay-hosting Macs — 16.8 GB of RAM in five minutes, UI
  frozen, and a push-notification firehose at your own phone (core + Apple).** Since
  device-signed key commits, a contact's devices each mint a random key for the same
  (account, epoch) — and BOTH competing commits live in the content-addressed mailbox
  forever. The engine adopted whichever it saw last and reported "state changed" on every
  flip; the Mac's linked-host control-envelope re-offer turned that into an endless loop:
  wipe the circle's seen-set, re-fetch the whole mailbox, re-ingest everything, push-notify
  per envelope, repeat — every poll. Epoch-key slots now CONVERGE deterministically
  (numerically-larger key wins, same rule the writer's own devices use), losing keys are
  retained so content sealed under them still opens, and re-applying a known commit is a
  reported no-op. Same convergence applied to state-blob imports, which used to pin
  whichever key imported first — one of the ways linked devices ended up seeing different
  things. Belt-and-braces on Apple: seen-set wipes are throttled to one per circle per
  10 minutes, mailbox-ingest self-sync pushes are capped at the newest 3 per circle per
  pass, and the fabric-rebind debounce no longer cancels itself under a caller stream.
- **Self-sync over relays was dead on every platform (core + Apple).** Three stacked
  causes, live-fleet diagnosed: the relay authorized only the legacy bare `self/…`
  namespace while every client keys `haven/self/…` (which fell to the catch-all deny);
  the owner gate required `peer == account` while device-id-everywhere makes clients
  connect under device ids; and Apple's self-sync transports were iroh-only, so a relay
  reachable only over HTTP (in-app stub / free-CF / cold DERP) — or wired only via its
  HTTP interface, or hosted in-process — was never used at all. The relay now serves
  `haven/self/<acct>/**` (both transports, one policy) to the account's OWN fleet: the
  account id or any device in its stored account-signed devroster; LIST stays scoped
  per account (F3 — no cross-account enumeration, and the roster gate discloses nothing
  the relay doesn't already store). Apple's `tList`/`tFetch`/`tUpload` climb the same
  ladder as event uploads (own hosted relay's local store → signed HTTP → iroh), and
  HTTP-interface-only relay entries now count as self-sync transports. This is the root
  of "my linked devices each show different things".
- **Circle invites lost in dead hello slots (Apple).** Store-and-forward hellos were
  addressed per DIAL TARGET, so a stale/rotated device id became a mailbox slot nobody
  ever claims — and the invite riding it vanished; hellos are now addressed by the
  member's ACCOUNT hex only (device ids remain iroh dial targets). The receiver used to
  claim-and-mark-seen EVERY hello slot it saw (other members', sibling devices', stale
  ids'), consuming invites on whichever device polled first; it now claims only slots
  addressed to its account or current transport device id, leaves the rest for their
  owners/TTL, skips even fetching them, and runs a one-shot seen repair so previously
  swallowed hellos become claimable. Sender-side dedupe is per (relay, key) instead of
  global, so a relay adopted later still receives standing hellos.
- **Rebuilt QA stubs stop spamming macOS keychain-approval dialogs.** Every re-signed
  `HavenStub` triggered login-keychain prompts because the Secure-Enclave key item (and
  legacy fallback read probes) landed in the file keychain, whose per-binary ACLs never
  match a rebuilt binary. The stub now confines every keychain touch to the
  data-protection keychain (entitlement-governed via its `…qa.stub` access group —
  same storage strength, zero dialogs) and never probes the legacy keychain at all.
  Production keychain behavior is unchanged (migration fallbacks kept).
- **Idle heat, round two (Apple).** The remaining steady-state burners: self-sync no
  longer re-seals + re-uploads an unchanged account state every 2 minutes (content
  hash + 6 h liveness floor; epoch rides the hash so rotations still republish);
  hellos stop re-uploading the same avatar-bearing card to every relay each tick
  (seen-set gate); the 3-minute full-history re-seal now stretches with the idle
  multiplier and reuses cached deterministic bundles; missing-media retries back off
  exponentially (90 s → 6 h, persisted) and park at thermal pressure; background app
  refresh does a slim mailbox pull instead of spinning Multipeer + full fan-out; the
  3-second live-call timer only exists during calls; speaker-stats polling dropped to
  1 s and is skipped for 1:1 calls. A shared ThermalPolicy applies the same gates
  everywhere.
- **Linked devices finally converge (Android + desktop parity wave).** Android marked
  mailbox keys seen *at fetch* — an envelope buffered waiting for its epoch key was
  burned forever (that's "one device gets some things, another gets others"); it now
  marks seen only after successful ingest, persists buffers across process death, and
  runs a one-shot seen-set repair. Android + desktop now route `__hello__` /
  `__relay__` / `__live__` mailbox keys like iOS instead of feeding them to the event
  decoder (desktop was re-fetching + re-crypting every `__relay__` announce on every
  poll, and dropping store-and-forward hellos entirely). Avatar + pinned-DM self-sync
  ported to both; desktop's retention setting used a different CRDT key than the
  phones (seconds vs days) and never converged — it now speaks both. Circle re-adds
  lift the engine tombstone on all platforms. Own-device internet catch-up covers ALL
  circles via round-robin (it silently skipped everything past the first two).
  Android + desktop gained the push-wake leg (authored/ingested events now wake
  recipients' and your own other devices' phones — previously Apple-only).
- **Bonjour teardown crash hardened.** Discovery objects now retire through a static
  main-confined pool that outlives their owner (the `_CFAssertMismatchedTypeID` /
  `CFRunLoopSourceInvalidate` trap fired when a browser freed in the same runloop
  turn as its async cancel), and every transport handoff stops discovery first.
- **In-app copy de-densified everywhere.** Settings/relay/device/onboarding explainers
  across iOS, macOS, Android, and desktop are one plain line each (safety warnings
  keep two), with "Learn more" links into the docs site for real detail — and the
  desktop text claiming linked devices "hold a copy of your master key" is corrected
  (they never do; they get their own revocable key).
- **iPhone scorch + Mac 10 GB / freeze (Apple, field sample build 344).** Live profile: Mac host
  at **237% CPU / 10.6 GB RSS**, path-proxy log **~98% `__live__` LIST** (6–17/sec) while idle;
  main thread still mutex-waiting; Circle Settings sheet re-rendered on every `FeedStore`
  publish. Fix: **no idle live-call HTTP poll** (only while `callInProgress`, one-in-flight,
  ≤6 circles); park Multipeer harder on launch; slow sync/mailbox/media cadences; Circle
  Settings no longer `@ObservedObject`s the full feed store; opening a DM no longer
  `forceSync()`s the world.

- **Mac beachballs / main-thread engine lock (Apple, field sample build 343).** Sample of a
  linked Mac host: main + ~14 cooperative utility threads all stuck in `__psynch_mutexwait` on
  the single `HavenSocial` mutex (2.1–2.6 GB RSS). Root causes: (1) `messages(in:)` re-ran full
  `feed()` decrypt on every SwiftUI chat body paint and per-envelope after mailbox ingest;
  (2) concurrent `Task.detached` workers (receive / exportRecent / exportState / purge) thrashed
  the same mutex while main waited; (3) `reannounceOwnRelay` sealed on main; (4) `syncEnvelopes`
  history resend on main. Fix: `EngineGate` serializes heavy FFI, 2s messages cache + coalesced
  off-main notify/badge side effects, seal/export/receive/persist behind the gate, Mac host
  adaptive stretch + slower catch-up/reannounce while serving.

- **Linked-device matrix harness (iOS sim + Tauri over HavenStub).** `Scripts/qa-linked-device-matrix.sh`
  links desktop to the sim account seed, injects stub HTTP mailbox prefs, and checks that
  photo/video/story posts land on both fleet devices. Stub host can load
  `qa-authorize-members.txt` (account + transport device hexes) so the mailbox is not only the
  host account. Cross-device mailbox still RED when membership auth fails (HTTP REFUSED) — calls
  over internet deferred while QA auth is fixed.

- **Matrix QA now attaches real photo/video media** (DEBUG). iOS `qa-cmd` / Android intents accept
  `media=photo|video` plus optional fixture paths; synthetic JPEG and 1s H.264 fixtures live under
  `Scripts/fixtures/`. Bidirectional `qa-peer-bundle` ingest seeds contacts without HELLO dial.
  Author-side post/story/DM with `img_`/`vid_`/`poster:` refs proven green on sim+emu; cross-device
  restore still needs a membership-authorized relay (stub REFUSED until roster lands).

- **Call shows Connected but no audio (iOS + Android).** ICE can complete while WebRTC playout stays
  off: iOS used CallKit `useManualAudio` with `isAudioEnabled=false` until `didActivate`, and if that
  never arrived (or arrived after media) the UI said Connected with silence both ways. Now enable
  and re-assert the playAndRecord/speaker session on mesh start, ICE connected, CallKit activate,
  and a 1.5s fail-open; mid-call CallKit deactivate recovers instead of muting forever. Android
  re-asserts `MODE_IN_COMMUNICATION` + speakerphone after start.
- **Mac host relay beachballs / multi‑GB RAM (field sample 4.6 GB).** Mesh anti-entropy ran every
  ~20s against every sibling (including dead NAS), listing the full store and pulling ≤256 MB blobs
  into memory; media backfill enqueued whole libraries and sealed them in one drain. Host mesh is
  now ≥5 min, only proven/public peers, ≤24 pulls/pass (mailbox first); media backup drains 5 jobs
  at a time with yields; host backfill caps enqueues; Mac sync interval stretches while serving.
- **Nearby videos abort mid-transfer (Apple).** Multipeer rate-limit (~64 KB/s + one 50 ms retry then
  `break`) finished photos (fit the burst) but **stopped multi‑MB videos after a few chunks**. Media
  serve now waits for tokens (`broadcastWaiting`), raises the bulk ceiling to ~256 KB/s, and soft-
  paces backlog instead of hard-aborting. Resume still fills any remaining holes; resume requests
  are no longer blocked for 25s by the serve throttle after a partial abort.
- **Push banner with empty feed (Apple).** Opening the app after a notification only drained the
  inline push inbox; if those envelopes failed to open (or the body never rode the push), the
  mailbox was never pulled. Foreground now always `syncBecauseOfPush`, and failed inbox opens still
  poll the mailbox.
- **Internet media stuck behind a dead NAS while Mac CF is live (Apple).** Media/mailbox dest order
  preferred pool order, so a long-dead NAS was probed (60s timeout) before the live Mac Cloudflare
  front door. Destinations are now sorted (own host → public HTTP → proven-alive → others), HTTP
  GET timeout is 20s, and all-URL failure records `RelayHealth` failure so dead relays drop down the
  list and stop looking "online" in Storage ("Listed · not proven online").
- **HTTP live-call lane when iroh dial is dead (Android + iOS).** Call invite / accept / SDP / ICE
  frames fan out under `haven/mailbox/<circle>/__live__/<dest>/` and poll every 2s, so two-way
  video still connects on HTTP-mailbox-only relays (HavenStub, free CF) instead of hanging forever
  on `dial backoff … unreachable`. Companion fixes: claim-before-dispatch markSeen (no double
  ingest), never markSeen on put (callee must still ingest), ignore duplicate remote answers once
  WebRTC is stable, and live dests are account + roster only (not every historical device hint).
- **Peer epoch keys update on re-seal (core).** `receive_key_commit` always adopts a successfully
  opened commit instead of first-wins `or_insert`, so a peer who re-sealed the same epoch after a
  membership change no longer permanently bricks reverse-path open of later posts/stories/DMs.
- **Video poster stills are not their own carousel slides (core + all UIs).** The poster rides with
  the video page so super data saver / Places tap downloads and plays the clip instead of zooming a
  dead still.
- **Android targets API 36** (`compileSdk` / `targetSdk`) so Play Console accepts new uploads.
- **Push banners name the real activity.** Reactions no longer say "Posted in the Circle", stories
  say "Shared a story…", DMs show a short message preview (or "Sent a photo" / voice note), and
  comments include a clipped preview. The NSE still only decrypts a tiny sealed JSON — richness is
  decided at send time (`PushBanner`) because the extension has no circle engine. Un-reacts and
  moderation flags stay silent so they don't spam the lock screen.
- **Lock-screen privacy for notification detail.** Senders seal both a full body and a private
  kind-only body; the recipient's NSE picks based on iOS Show Previews and a new Haven setting
  (Settings → Lock screen → Notification previews: full / name+type only / minimal). "When
  Unlocked" never quotes message text on the lock screen.
- **DM push inbox no longer leaves sibling devices with a banner and an empty thread.** Inline push
  events now fan out to the user's other online devices, fetch DM media, recompute DM badges, and
  still pull the mailbox for anything that didn't fit in the push payload.
- **Backup / "which relays hold this" sheet is a half-sheet on iOS** (medium detent), not a full-cover
  sheet — for both feed posts and DMs.
- **Device heat under thermal pressure.** Sync/poll cadence stretches further when the device is warm
  (or super data saver is on), on top of the existing idle multipliers.

### Added (prior unreleased)

- **"Re-optimize media I already shared" now works on Windows/Linux/macOS desktop** (Settings ▸
  Advanced ▸ Storage), alongside "Clean up unused media". The compression work above only ever
  applied to the *next* thing you post; everything already out there stayed exactly as big as it
  was, on every member's device. This is the lever for that: it re-encodes photos you shared, then
  re-shares them, so the whole circle gets the smaller copy. Two clicks by design — the first
  measures and tells you what it found, the second commits — and it does at most 25 items per click,
  can be stopped between items, and refuses to start if the disk is nearly full.
- **Desktop covers photos only, and says so.** The desktop app has no video encoder of its own: all
  its media processing happens in the WebView, whose only encoder produces WebM/VP8 — a format
  iPhone cannot play. Re-encoding a video here would take a clip every member can currently watch
  and replace it with one Apple devices cannot open, which is worse than leaving it alone. So videos
  and voice notes are *counted and reported* ("N videos can't be re-optimized on desktop — use
  Haven on your phone for those") but never rewritten. Photos have no such problem and are handled
  in full.

### Changed

- **Photos and videos you send are much smaller, on every platform.** "Auto-optimize" used to cap
  the *dimensions* of a video and then let the encoder pick its own bitrate — around 8 Mbps at
  1080p, an archival setting applied to something meant to cross a network. That is how a single
  clip reached 320 MB. All three platforms now encode to an explicit 4.5 Mbps, and photos to 1600px
  at JPEG q0.62 (was 2048 at q0.70). Measured on a 1080p test clip: 5.80 MB → 2.30 MB, same
  duration, same resolution, still upright. Android was the worst offender and did not look it: its
  "≈4 bits/pixel, clamped to 2–8 Mbps" formula works out to 8.3 Mbps at 1080p, so it pinned itself
  to the 8 Mbps ceiling on every single clip while appearing to adapt.
- **Videos longer than 15 minutes are refused when you attach them**, rather than quietly costing
  everyone in the circle the storage and transfer. Refused before anything is saved, so a refusal
  can never leave a post carrying an attachment with no video behind it.
- **Optimizing will no longer make a file bigger.** A clip already leaner than the target — a screen
  recording, something re-shared, anything already compressed — was being re-encoded *up* to
  4.5 Mbps, paying bytes and a generation of quality for it. Android now keeps the smaller original.

### Fixed

- **Editing a caption on desktop silently removed the post's photos, for everybody.** An edit event
  carries the post's whole attachment list and replaces what was there — it is not a patch — and the
  desktop client was sending an empty list. So fixing a typo detached every photo on the post, for
  every member of the circle. The current attachments are now re-sent unchanged; only the text moves.
- **Same bug on Android, in direct messages.** The circle-post editor was fixed alongside desktop,
  but the DM editor shared the same underlying call and did not pass anything through — so editing
  the text of a message deleted its photo, its video and its attached song, for both people in the
  thread, permanently. Editing a message's text is now text-only by construction: the attachments
  are read back off the message itself rather than handed over by whichever screen is doing the
  editing, so no editor can drop them by forgetting to mention them. Editing a muted video's caption
  also no longer un-mutes it for everyone.
- **A stopped or out-of-disk re-optimize run now tells you it stopped.** The run ends by
  re-measuring, and re-measuring cleared the message it had just set — so "Stopped." and "not enough
  free space to re-encode safely" were both wiped before they could be read.
- **Android and Windows/Linux desktop kept trying to reach a relay at an address that could not
  work.** A relay hosted inside the app announced every local network address it had. To someone on
  the same Wi-Fi those are the fast path; to everyone else a `192.168.4.x` address is simply
  unreachable — and because that path is tried *first* for photos and videos, every remote member
  paid a connection attempt and a timeout on it, per operation, before falling back to the slower
  route that works. Addresses on a network we aren't on are now discarded when they arrive, and a
  relay with a configured public address advertises only that, instead of appending local addresses
  behind it. (Apple already had this fix.)
- **A photo could stay broken forever on Android and desktop once a bad copy reached a relay.** If a
  relay held bytes that arrived but could not be decrypted, the app stored them anyway, decided it
  now had the media, and stopped asking — so the post kept an empty placeholder with nothing said
  about why. It now checks that a downloaded blob actually opens, says plainly when it doesn't,
  drops the bad copy rather than counting it as the media, and stops re-downloading the same
  unopenable bytes. The author's device still repairs it by re-uploading, and that repair is picked
  up on the next run.
- **Android's "backed up" tick counted this device's own relay.** Copying media to a relay running
  inside your own app is a local file copy that cannot fail, so posts showed a confident tick while
  nobody else could fetch them. It now means a relay someone else can read, with a distinct warning
  state for media that has only reached this device's own relay. (Apple parity.)
- **Dragging a photo or video onto the desktop app sent its GPS location and full resolution.** The
  file picker stripped location and downscaled; the drop target sealed the file straight off disk
  and did neither, so which of two identical-looking gestures you used decided whether your capture
  coordinates went to the circle. Drops now go through exactly the same processing as every other
  import.
- **A relay was frozen to whatever circles its link said on the day you set it up.** It read the
  link once at startup and refused everything else for the rest of its life — including every DM
  conversation, which is created the first time two people message and so can never be in a link
  pasted beforehand. Those conversations therefore had no relay holding messages for later at all:
  a DM only arrived if both devices happened to be awake at the same moment, which looked like
  "received DMs only show up on one of my devices". The link is now a one-time **pairing**: once a
  relay is serving you, your app tells it about new circles as you use them, and it remembers them
  across restarts. Nothing to re-paste.
- **A relay in Docker silently reverted itself on every restart.** `HAVEN_RELAY_LINK` in `.env` was
  re-applied each time the container came up, and it overwrites the saved link — so re-linking a
  relay by hand worked until the next restart quietly undid it, with nothing in the log to say so.
  The link is now applied only on a relay's first run; later starts keep the saved one and say so.
  Set `HAVEN_RELAY_LINK_FORCE=1` for one start to re-link on purpose.

### Added

- **You can now shrink media you already shared, for everyone (Apple, Android).** The compression rewrite only
  ever helped the next thing you posted — everything already out in your circles stayed as big as it
  was, and one device was carrying 1.3 GB with single videos at 320 MB. Settings ▸ Storage now
  measures what you shared before Haven learned to compress properly (or shared with auto-optimize
  off), re-encodes it through the same path new attachments use, and quietly re-shares the smaller
  copy so every member gets the space back. Captions, comments, timestamps and feed order are
  untouched, and only your own posts are eligible — nobody can rewrite someone else's. Measured on
  real files: 305.7 MB → 37.7 MB for a video, 10.9 MB → 2.8 MB across five photos. Runs in bounded
  batches, one encode at a time, and can be stopped mid-run. It sits alongside "Clean up unused
  media" rather than replacing it — the two solve opposite halves of the problem, since cleanup
  frees space on your device only while this frees it for everyone. A re-encode that doesn't come
  back clearly smaller is thrown away and the original kept, and the old copy is never deleted here:
  someone who is offline still has the pre-edit post, so those bytes retire through the ordinary
  weekly sweep instead. On Android the same button re-encodes photos and videos; voice notes are
  already recorded at the target and are left alone.
- **Haven's own relays can answer "where is node X".** Today every connection bootstraps through
  Number Zero's public DNS and relay fleet; if those stop, installs that can't hole-punch stop
  connecting. A node can now publish a short, signed record of where it can be reached to a relay it
  already trusts with its sealed mailbox. The relay is a shelf, not an authority: the record is
  signed by the node itself, so a hostile or seized relay can refuse to answer, but it cannot send
  you to the wrong person. Number Zero stays wired in as a fallback rather than the only path.
- **The push relay is no longer welded in at build time (Apple).** It can be pointed at a different
  server, or switched off entirely, on an already-installed app. With it off, Haven checks for
  messages when you open it and opportunistically in the background — slower, but nothing is lost.
- `docs/DECENTRALIZED-DISCOVERY.md` — the design, a full audit of every third-party dependency in
  the connection path, and the threat model.
- `docs/NOTIFICATIONS-FALLBACK.md` — how notifications work with no push server, and an honest
  account of what iOS will and won't deliver.
- `docs/SUCCESSION.md` — whether Haven could outlive its author, what a successor could and couldn't
  legally do with the source, and a checklist. Not legal advice.

## [1.1.4]

### Fixed

- **iPhone overheats with Haven merely open.** Live-call mailbox LIST no longer runs every 2s
  while idle; linked-device catch-up / media backfill / relay re-announce are slower and
  thermal-gated on iOS; Multipeer discovery parks sooner; serious thermal parks radio work
  until the device cools (push still wakes mailbox).

- **NAS Docker image ships `cloudflared`.** Free trycloudflare auto-tunnel works without
  setting `HAVEN_RELAY_HTTP_URL` (hostname still ephemeral on restart). Optional
  `HAVEN_RELAY_TUNNEL_TOKEN` for named tunnels; `HAVEN_RELAY_NO_TUNNEL=1` for LAN-only.

- **Linked iPhone missing newest Mac messages.** Own-device catch-up was iroh-only every 5 min.
  Host Mac now re-pushes the newest envelopes over silent APNs self-sync as well, on a 90s
  cadence while hosting (3 min otherwise).

- **Friends saw no available relays while the host showed them all enabled.** Frame-19 re-announce
  required proof-of-life within 5 min, so free-CF DNS flaps on the phone stopped re-advertising
  a live Mac host. Relays with a public HTTPS URL are announced even without a recent local proof,
  and announces are also written to the mailbox under `__relay__/` so friends learn them over HTTP
  LIST when iroh dial fails.

- **Notification taps only raised the app.** Local + remote notifications now carry a deep link
  (`haven://m/…` for DMs, `haven://p/…` for posts, `haven://c/…` for circles) so a tap opens the
  interaction directly.

- **Mac TestFlight builds silently had no push entitlement.** Native Mac App Store profiles grant
  APNs under `com.apple.developer.aps-environment`; the Mac entitlements file used the iOS short
  key `aps-environment`. codesign intersects by name and dropped push entirely (profile had
  production push; the signed app had none). Mac entitlements now use the Mac-form key so silent
  content-available pushes can register again.

- **Linked Mac host showed none of mom's activity while the iPhone got every notification.** The
  Mac was serving the relay and held hundreds of sealed DM blobs on disk, but peer epoch keys never
  stuck (or key commits were marked "seen" while still unopenable), so the feed never re-opened them.
  Host mailbox poll now re-tries key commits / device rosters even when already seen, prefers control
  plane before content, and after a newly opened key commit forgets that circle's seen cursor so
  events re-drain. One-shot linked-host repair clears stuck DM seen-cursors. Live contact delivery
  also `syncSelf`s to other linked devices (not only mailbox ingest / own sends), and DM live receive
  updates the Messages badge.

- **Friend DMs reached the host Mac but not a linked iPhone.** Mailbox poll on the host already
  live-delivered over iroh, but a sleeping or cellular phone often missed that path and only learned
  events via HTTP poll (flaky free Cloudflare DNS) or a silent APNs self-sync that only ran for
  *own* sends. Ingested mailbox events now call `syncSelf` so linked devices get the same silent
  push path as self-authored posts.

- **iPhone relay status cycling unreachable ↔ reachable.** HTTP mailbox success never stamped
  relay health (only iroh dial did), and a single dial/DNS blip zeroed proof-of-life. Free
  trycloudflare URL cool-down was also 120s. HTTP LIST/PUT success (and 403 roster refusal)
  now count as reachability; proof-of-life clears only after two consecutive failures; trycloudflare
  cool-down is ~25s and clears when a new public URL is announced. iOS mailbox poll base ~20s.

- **Opening the free Cloudflare URL in Safari often downloaded a 0 KB file.** Browsers hitting
  the media mailbox root (or a mis-hopped path) got `401 application/octet-stream` with an empty
  body — Safari saves that as a download. Path-proxy `/` now serves a small HTML status page for
  browsers; media non-API paths return HTML/text 404 instead of empty 401; proxy hops force
  `Connection: close` and rewrite `Host` so keep-alive cannot strand the next request.

- **Relay media URL vs DERP split (free Cloudflare).** After a fabric rebind, media was re-announced
  as LAN-only (`http://10.x:8674`) while iroh/DERP kept the public trycloudflare URL — so messaging
  and live fabric worked and media never reached remote peers. Media announce now always prefers the
  live tunnel / path-proxy public URL; reattach and health watch heal LAN-only wipes.

- **Cloud sync icon missing when a device knows no relay.** Own posts/stories/DM attachments hid the
  backup indicator unless a relay was already configured, so "not syncing" looked like "nothing to
  report." Always show the indicator; orange ⚠️ when no relay is known or upload is stuck.

- **Previous media never re-uploaded to a newly available relay.** Backfill skipped any blob already
  marked on *any* destination, including this device's own in-process relay (a local file copy).
  Backfill now requires confirmation on a relay others can read. Learning a public HTTPS media URL
  for a known relay also re-triggers event+media backfill.

- **Cloudflared diagnostics.** Free-tunnel logs and DNS checks write to
  `Application Support/Haven/logs/` (`cloudflared-main.log`, `cloudflared-dns.log`); Settings has
  "Open cloudflared logs". Tunnel hard-stop no longer crashes the app; free-tunnel DNS NXDOMAIN is
  diagnosed (system vs DoH) without thrashing restarts.

- **Faster cross-device catch-up while hosting.** Frame-19 reannounce every 45s when hosting (was 3 min);
  media backfill every 60s (was 2 min); post/DM with media publishes device roster and reannounces
  the host relay immediately.


## [1.1.3]

### Fixed

- **Hosting a relay made the app crawl — worst on the machines most likely to host one.** Turning on
  "be my circle's relay" left Haven pegging a CPU core and stuttering constantly; on an M1 Mac it piled
  up hangs within seconds of starting. Two separate causes, both the app doing the relay's file reads
  on the thread that draws the screen. Reading everything the relay had just been handed happened in
  one unbroken burst, so the app froze for as long as it took; and, separately, a routine check of
  which media the relay already held was reading every file in full merely to ask whether it existed.
  The first is now spread across passes and done off the drawing thread; the second asks the question
  without opening anything. A faster Mac hid this rather than escaping it.

- **Uploads that could never finish.** Sending a large photo or video to a relay restarted from the
  beginning every time it was interrupted — and on a phone, leaving the app *is* an interruption. Past
  a certain size nothing could ever complete: each attempt threw away what the last one achieved.
  Uploads now resume where they stopped, so a big video finishes over however many sessions it needs.

- **"Auto-optimize" quietly shipping the original.** If shrinking a video failed for any reason — the
  app backgrounded mid-export, low disk, an awkward recording format — Haven silently sent the full
  original instead, which for a 4K clip is hundreds of megabytes nobody asked to upload. It now retries
  at a smaller size first, and records what it actually sent.

### Added

- **You can see uploads progress now.** A post being stored on a relay showed one motionless arrow
  whether it was moving, crawling, or permanently stuck. It now shows a real progress ring, and turns
  orange when an upload has retried enough times to be worth your attention rather than your patience.

- **`haven-relay version`.** A relay is invisible while it seems to work, so a home server could sit on
  an old build indefinitely with no way to ask what it was running — while the symptoms of an outdated
  relay look like ordinary "my media won't load". It now answers, and the Docker image tracks the newest
  release instead of a pinned pre-1.0 one. Re-running the installer is also a working upgrade now: it
  used to fail outright when the relay was already running, and blamed a missing download for it.

## [1.1.2]

### Added

- **Big videos and photos pick up where they left off.** A large item could take a minute or more to
  arrive, and anything that interrupted it — locking your phone, a lift, a dropped signal, closing the
  app — threw away every byte and started again from the beginning. That is why large media often
  seemed to never load: it wasn't failing once, it was restarting forever, and a video that needed
  longer to arrive than you usually leave the app open could never finish at all. A part-finished
  download now survives being interrupted and even survives closing the app, and when it picks back up
  it asks only for the pieces it is still missing. An item that stopped one piece short now finishes in
  a moment instead of downloading all over again. Half-finished downloads that nothing has fed for a
  day clean themselves up, and a part-finished item is never mistaken for a complete one.

- **Android and desktop no longer load a whole video into memory to receive it.** Both used to hold
  every piece of an incoming item in memory until it was complete, which took several times the item's
  own size — so both refused anything past a fraction of available memory, on Android by silently
  discarding it. On a phone with little memory to spare, large videos weren't slow, they were quietly
  impossible, and nothing said so. Pieces are now written straight to storage as they arrive, so
  receiving a 500 MB video takes no more memory than a small photo and the size limits are gone
  entirely rather than merely raised. iPhone and Mac already worked this way.

### Fixed

- **A notification for a message that never appeared (iPhone, Mac).** You could get a banner for a
  message or a reaction in a conversation you were literally looking at, and the thing itself would
  never show up — not after waiting, not after force-quitting and reopening. A notification that
  arrives while you have Haven open is handled differently by the system than one that arrives while
  it's closed, and on that path Haven showed the banner and threw away the message that came with it.
  Nothing then went looking for it either, so it was simply gone. Notifications now hand the message
  over properly, and any notification prompts a check for anything else waiting — so a message can no
  longer be announced and lost at the same time. Reactions were the most affected: a missed message is
  obvious, while a missed reaction just quietly leaves your copy of a conversation wrong.

- **Setting a relay as your default served one circle and quietly refused the rest.** A relay only ever
  authorized what its link granted, and a link carried a single circle — but the apps let you pick a
  relay as the default for every circle. So you set it once, one circle worked, and every other circle
  was refused permanently. This is what "media isn't on any relay" has usually been: the relay holding
  the bytes and declining to hand them over. Relay links now carry every circle they grant. Existing
  links keep working and don't need re-pasting, and a new link pasted into an older relay still
  authorizes at least its first circle rather than failing outright.

- **Media that never arrived because it kept starting over.** Asking for a large item while it was
  already being sent started a *second* copy of the same transfer, then a third — each competing with
  the last, none of them finishing, so the item never landed and got asked for again. One transfer per
  item per recipient now, and a request that arrives mid-transfer is correctly ignored, because the
  bytes are already on their way. This was fixed on iPhone and Mac in the last release; Android and
  desktop have it now too.

- **Sending a large item no longer queues the whole thing up at once (Android, desktop).** Both used to
  hand every piece of a file to the network as fast as they could produce them, without waiting for any
  of it to actually go out — so sending a 200 MB video meant the entire video sat queued in memory,
  once per device it was going to, and the slower the connection the worse it got. Sending now keeps
  pace with the connection itself: one piece in hand at a time, as fast as the link will actually
  carry it.

## [1.1.1]

### Added

- **A story's song now plays on Android, and is named on desktop.** Attaching a song to a story only
  ever did anything on iPhone — everywhere else the story played in silence with nothing on screen to
  say a song was ever part of it. On Android the song now plays while you watch, the clip goes quiet
  underneath it, and a pill names the track and opens it in your own music app. What Android plays is
  a 30-second preview rather than the record: there is no music library for Haven to drive, so the
  song is matched by title and artist the same way the feed's song chip already does it. Desktop shows
  the same pill and deliberately plays nothing — it has neither a library to drive nor a licence to
  stream, and a player that sometimes made noise would be worse than an honest one that doesn't.
  Song chips across the app also stopped being dead links on iPhone-authored posts, where the song
  arrives as a catalog id rather than a web address.

- **Haven now yields the speakers like a normal app.** Nothing on Android had ever asked Android who
  owned the audio, so Haven would talk straight over a podcast, and a phone call arriving mid-story
  left the music playing underneath it. Every surface that makes noise now takes and gives back audio
  focus on one consistent rule: a call or an alarm **pauses** it and it resumes afterwards, a
  notification **ducks** the music out of the way, and another app taking over playback **stops** it
  for good. Voice messages pause rather than duck, because a ducked voice message is just an
  unintelligible one — they used to claim the speakers and then never react to losing them at all.

### Security

- **Link previews no longer load themselves.** A link in a message used to be fetched by *your* device
  the moment the message scrolled into view, without you touching it. That quietly told whoever sent it
  when you read it and what your IP address is — a read receipt you never agreed to — and pointed your
  device at whatever address they chose to name, including addresses on your own home network that only
  your device can reach. Previews now wait for you to tap **Load preview**, and before anything is
  fetched Haven refuses destinations that are not on the public internet: your own machine, your home
  network, and the link-local addresses used to reach cloud metadata. Redirects are re-checked at every
  hop on Android rather than followed blindly. The 256 KB limit on a page is now real — the whole page
  used to be pulled into memory and only *then* trimmed, so an endless reply could exhaust it — poster
  images are capped and size-checked before being drawn, and the preview cache is bounded instead of
  growing for as long as the app is open. See [`docs/SECURITY.md`](docs/SECURITY.md#link-previews-peer-supplied-urls).

### Fixed

- **A message could reach one of your devices and none of the others.** A friend's DM arrived on the
  tablet and never on the phone. Whoever sends you something dials the devices *their* copy of your
  device list resolves — often just one — and nothing passed it on from there, so anything a contact
  sent stopped wherever it happened to land. Now an event accepted from a contact is handed on to your
  own other devices, and a periodic catch-up repairs messages that were already stranded. Previously
  that catch-up only ran over the local network with a second device physically nearby, so two devices
  on different networks never reconciled at all; on Windows and Linux, which have no local-network
  transport, it never ran. The catch-up is deliberately bounded — at most 50 events per circle, no more
  than once every five minutes, one batch at a time — because it re-seals each message as it sends it.

- **"Keep" on a story re-posted it to everyone instead of keeping it.** It published the story again as
  a permanent post, so it reappeared in the circle feed as something new that everyone saw — which is a
  different thing from wanting to hold on to it yourself. Keep now holds the story on **your own
  profile** past the 24-hour window and leaves everyone else's story row on schedule, keeps the photo or
  video from being cleaned up (otherwise a kept story became a row of "no longer available"
  placeholders), reads Keep/Kept so you can tell at a glance whether it is on, and syncs across your own
  devices per story — keeping one thing on your phone and another on your tablet ends with both kept,
  and un-keeping something is not quietly undone by another device. Windows and Linux had no Keep at all.

- **Story controls that lit up and did nothing (Android).** Keep and Delete showed their press effect
  and then didn't fire: the swipe recognizer covering the whole screen was claiming the touch out from
  under them the moment your finger moved a few pixels. The gestures now sit on the story itself rather
  than above the buttons. Press-and-hold also *closed* the story instead of pausing it; it now pauses
  and reliably resumes. The ✕ was only tappable across the glyph itself and now has a real target.

- **A peer who turned their camera off froze on Windows and Linux.** Desktop never sent or understood
  the "my camera is off" signal, so switching your camera off left everyone looking at your last frame,
  and a phone doing the same left desktop looking at theirs. Both directions now show an avatar.

- **"Message the author" sent something you hadn't written (Android).** It immediately sent the post's
  photos and videos into a new conversation and dropped you into the wrong layout. It now opens the
  conversation with a link to the post waiting in the message box, unsent, for you to write around.

- **Haven links opened a web page inside Haven (Android).** Tapping a shared post link took you to the
  web version, which then offered an "Open in Haven" button that could do nothing — you were already in
  Haven. It now goes straight to the post. Where a link preview is shown, the raw URL no longer sits in
  the message text repeating what the preview card already says.

- **The story editor previewed a song against the wrong part of the clip (Android).** Picking a song
  while the video loop was partway through paired it with whatever moment happened to be on screen, so
  the pairing you approved wasn't the one that shipped. The clip now restarts with the song.

- **Android and desktop caught up with the call, media and roster fixes.** Everything above that was
  fixed on iPhone and Mac now behaves the same way on Android, Windows and Linux: a relay's refusal is
  told apart from an outage and self-heals, a contact's device list is *pulled* from the relay instead
  of only ever being announced (so a call between two home networks connects rather than sitting on
  "Calling"), a device that has fallen behind can re-authorize itself instead of being locked out
  forever, answering a call on one device stops your others ringing and joining behind your back, a
  friend's newly-linked device is recognized as theirs instead of arriving as a stranger, and the
  30 KB device list is no longer re-sent to every relay every couple of minutes.

- **Older media stopped being reachable — it was refused, not missing.** A relay now denies any device
  it hasn't been told about (a hardening fix), and media requests are covered by that check. The apps
  still assumed media was permission-free, so a `403 Forbidden` was handled as a transport error: the
  relay got backed off as if it were down, the fetch fell through to asking the author directly, and
  the whole thing was logged as "NOT FOUND on any relay/S3" — for blobs sitting on that relay's disk
  the entire time. That is why fresh media looked fine (the author was usually online to answer
  peer-to-peer) while anything a few days old appeared to have vanished, and why it followed the
  viewer rather than the network. A refusal is now told apart from an outage, reported as a refusal,
  and self-heals: the device re-publishes its signed roster to the relay that refused it and retries,
  so it authorizes itself instead of waiting for someone to notice.

- **Notifications work again — all of them.** Nothing was being delivered: no DMs, no post alerts, and
  no incoming-call ring, on any network, in any direction. The signed push envelope carried the sender's
  full hybrid post-quantum bundle (3,200 bytes) plus a hybrid signature (3,373 bytes), which base64'd to
  roughly 10 KB against Apple's 4 KB ceiling — so APNs rejected every push with `413 PayloadTooLarge`,
  and the push worker checked the response only for success and threw the reason away. That is also why
  calls never rang and no fallback banner appeared: the VoIP push blew its 5 KB limit, and the alert the
  worker fell back to blew the 4 KB one. The envelope now carries the sender's 32-byte node id — which
  already *is* their Ed25519 public key — and an Ed25519 signature, so the doorbell still proves who
  sent it and still can't be forged by anyone holding only your public key. Message *content* remains
  hybrid post-quantum sealed, as does call signalling, which has no size limit to respect. A test now
  asserts the envelope fits inside the APNs budget, and the worker logs the exact APNs rejection reason
  rather than discarding it.

### Added

- **Android and desktop caught up with tonight's four changes.** "Ask for it back" on swept media,
  private circle nicknames, "Message <author>", host-chosen relay media limits and the three named
  onboarding paths now work the same way on Android, Windows and Linux as they do on iPhone and Mac.
  Two things differ on purpose. The author side of "ask for it back" is *bounded* on the new platforms
  — a ten-minute per-blob cooldown and a one-upload-at-a-time guard — because serving one full upload
  per request, as written, lets anyone in your circle spend your bandwidth by asking repeatedly. And
  the desktop story composer still can't zoom out or rotate (it has no such gesture at all), though it
  now *displays* stories framed that way on a phone correctly, over their own blurred colors.

- **Ask a post's author to put media back.** "No longer available" used to be a dead end: relays sweep
  media on whatever retention their operator set, but the person who posted it almost always still has
  the original. Tapping "Ask for it back" now asks them, and it reaches them whenever they next open
  Haven — even a week later — because the request travels the same store-and-forward path your messages
  do. When they put it back you get a notification that opens the post, and the media fetches itself.
  Media now lasts as long as its author keeps a copy, rather than as long as a relay's retention window.
  Notifications on Android also finally open what they're *about* instead of just opening the app.

- **Your own name for a circle.** Renaming a circle renames it for everyone in it, which isn't the same
  as wanting your own name for it. There's now a private nickname alongside the rename: only you see it,
  it never leaves your device, and the circle's real name is still what everyone else sees.

- **Message a post's author.** A post's ⋯ menu offers "Message <name>": it opens (or reuses) your DM
  with them and carries the post's photos or videos, so they know which post you mean. Not the text —
  quoting someone's own words back at them reads like something they didn't write.

- **Relays can be told how much disk to use.** Hosting a relay meant volunteering your whole drive.
  You can now cap it by age and by size — 30 days and 32 GB by default, generous but finite — and
  either can be set to no limit independently. Undelivered messages are never swept, only media.

- **Onboarding says what each choice does to the device you already have.** Starting fresh, adding a
  second device, and moving your account to a new one used to read as the same kind of thing, with two
  of them tucked away as small links. All three are now named, each stating its consequence.

- **Share a post as a story.** A post's ⋯ menu now offers "Share as story": it opens the usual story
  composer (filters, caption, music, reframing) with the post's photos or videos already loaded, and the
  story it publishes links back to the original. Anyone watching sees a "View post" chip that opens the
  post right there in the app. The story goes to the same circle the post is in, so everyone who can see
  the story can already open the post — and if it's since been unsent, the tap lands on a plain "Post
  unavailable" card rather than doing nothing.

### Fixed

- **The website stops asking to open the Haven app.** Browsing wemiller.com/apps/haven — the home page,
  Features, Docs, Relays, the download section — kept offering to launch the app, including from
  ordinary in-page links like "Privacy" or "Download". Invite and post links now live on their own
  page, and that page is the only one the app answers for; everything else stays in the browser where
  it belongs. Links already shared still work: they open the page, which offers a button to continue
  into the app rather than jumping there by itself.
- **Tall, narrow photos get their blurred backdrop again.** A post whose photo is much taller than it is
  wide sometimes drew against flat grey instead of the soft blurred copy of its own colors. The backdrop
  was built from a 64-pixel thumbnail, and at that size a narrow photo shrinks to a sliver a couple of
  pixels across — stretching that far enough to fill the card produced a layer too large for the graphics
  system to draw, so it drew nothing at all. Narrow photos now use a larger source and a bounded fill, so
  the backdrop renders at every shape. Ordinary photos are unchanged.

## [1.1.0] — 2026-07-17

A reliability and polish release focused on multi-device sync and feed smoothness. Everything here
lands on **every** platform — iOS, macOS, Android, Windows, and Linux — sharing one wire format so
mixed-device accounts stay consistent.

### Fixed

- **A story you post reliably reaches a relay — even if you lock your phone right after.** Posting sends
  the post itself and its photo/video to the circle's relay on two separate paths; the media path wasn't
  as durable as the post path, so backgrounding the app before the upload finished could leave the media
  stranded — friends saw the story but its photo/video "failed to load." The media upload now survives
  backgrounding and app restarts and retries until it's confirmed on a relay. Your own media posts now
  show a small indicator: an up-arrow while it's uploading to a relay, a check once it's safely there.
- **Changes you make on one device now hold on all of them.** Removing a circle member, deleting a
  contact, deleting a circle or DM, editing your profile, and changing your synced settings are now
  reconciled by *who changed it last* rather than *who synced last*. Previously an additive merge
  could re-introduce something you'd removed, and two devices with different profile pictures could
  overwrite each other in a loop — both are fixed, across iOS, macOS, Android, Windows, and Linux.
- **Upgrading a circle no longer leaves a duplicate.** The upgraded circle carries its history, and
  the older circle collapses into it on every one of your devices instead of lingering as a second
  row (any duplicates from before this release heal themselves on the next launch).
- **Story screens and story rings show profile pictures.** A friend's story now shows their real
  profile photo in the header, and every story ring shows the sharer's avatar rather than a frame of
  the story's own media.
- **Direct messages open at the newest message** — including long group threads, which previously
  opened scrolled too far down.
- **Smoother feed scrolling.** The feed no longer jumps around as you scroll. Every card now knows its
  size before its photo or video loads, so nothing resizes underneath you: media dimensions are
  remembered between launches, and posts with a big photo grid, a video carousel, or a shared location
  no longer do heavy work while you're scrolling past them (a location post draws a cached map image
  instead of a live map). A post's song also starts only once you settle on it.
- **Interface polish:** the You tab no longer slides sideways on a scroll, and the macOS You tab opens
  cleanly. The story editor's controls sit properly against the screen edges — they were inset twice,
  leaving a band of wasted space above the top buttons and below the Share button.

### Sound

- **Music plays on profile feeds too.** Scrolling your You tab or a friend's profile now plays the
  centred post's song, and coming back to a circle no longer leaves the feed silent.
- **A camera never plays a post's music.** Opening any camera stops post audio outright rather than
  pausing it — previously it could come back by itself the moment a recording ended. Sheets and
  full-screen views that cover the feed (settings, circle membership, pickers) quieten it too.
- **The ring/silent switch is respected while the app is open**, not only at launch — flipping it now
  takes effect within a couple of seconds. Your own in-app mute still wins until the switch actually moves.
- **The story editor can play your story's sound.** A speaker button previews the story as it will
  actually play: the attached song, or the clip's own audio when there's no song. The clip keeps
  looping either way, and the preview no longer cuts out a moment after it starts.

### Camera & capture

- **Story video capture, rebuilt.** Recording is far more reliable — clips no longer cut off after a
  second, and the shutter keeps working take after take. A long hold **auto-splits** into segments (up to
  15s each), a story caps at **90 seconds** (or 8 segments), and the first shutter action locks the mode
  (tap = photo, hold = video). Recorded clips come out upright with sound, and the progress bar and zoom
  controls behave cleanly across each segment.
- **The camera preserves your framing.** A landscape shot keeps its **full wide frame** in the review
  screen (previewed at its true aspect instead of being cropped into portrait), and the extra space shows
  a full **grid of filters** to pick from.
- **Swipe between people's stories.** In the story viewer, a horizontal swipe jumps to the next (or
  previous) person's stories, instead of stepping through one story at a time.
- **Smoother, steadier feed.** Fast flicks no longer flash a half-loaded image or nudge the scroll
  position around — images fade in cleanly and the feed only redraws when something actually changed.

## [1.0.9] — 2026-07-17

Everything in 1.0.7 (below), plus the fixes for bugs caught right after it was submitted —
1.0.9 replaces 1.0.7/1.0.8 so no one receives the broken build.

### Fixed

- **Removing someone from a circle now sticks.** On an account with more than one of your own
  devices, a member you removed could reappear when your other device's still-has-them state synced
  back — circle membership merged additively, and the removal was only tracked in the app layer, not
  the engine that does the merge. The removal is now a durable engine-level tombstone: a removed
  member is never re-admitted by a sync/restore, and a deliberate re-add clears it.
- **A friend's photos and videos load again.** Posted media is signed and sealed so any authorized
  member opens it, regardless of device state (this changes nothing about who *can* open it — the
  media reference already lives inside the end-to-end-encrypted post, which gates access). Media
  posted before this fix could be stuck unopenable because a stored media file is cached once and
  never re-sealed; the next time each person opens Haven, their own affected media is quietly
  re-sealed and the stored copy is overwritten in place, so a friend's previously-stuck photos and
  videos start loading. The repair runs once in the background, only for media you still hold, and
  retries across launches until every reachable copy is refreshed.
- **"Keep on this device" is now in the post ⋯ menu.** The storage screen advertised it, but it was
  only reachable by long-pressing an individual photo. It now lives on each post's menu (pinning all
  of the post's photos/videos so no cleanup ever removes them), on every platform.
- **"Upgrade this circle" now actually appears on the circles that need it.** The offer was gated on a
  per-device record of which circles you created — which the pre-1.0.7 circles that need upgrading
  never had, so it never showed. It now appears on any circle with no verified owner yet; because no
  device can know who made a legacy circle, the offer is shown to every member and the follow prompt
  names each claimant so members pick the real creator.

## [1.0.7] — 2026-07-16

The security-and-polish release. It re-roots multi-device identity so a **linked device never has
to hold your master seed**, lands the entire machinery for **cryptographic device revocation** —
both rolling out **gradually and per-circle as everyone updates**, with nothing to do and nothing
lost — and builds in a next-generation **MLS-style group-encryption** layer for circles with a
**verified owner** (every circle you make from now on). Plus a real **storage-management** suite and
a fixed metadata leak.

> **Two honesty notes up front, because this is a security product.**
> 1. The new crypto activates **per circle, as every member's devices update** — a coexistence
>    (dual-seal) path keeps un-upgraded peers fully working the entire time. It is not an instant,
>    universal flip.
> 2. The MLS-style group layer is **enabled in this release, but it does not switch your existing
>    circles over by itself.** It applies to circles that have a **verified owner** — every circle you
>    make from now on. Circles you already have don't have one (nothing recorded who created them back
>    then), and an owner can't be added after the fact in a way anyone else could trust, so they keep
>    the encryption they already have — which still cuts off someone you remove. To carry an older
>    circle across, whoever made it offers an upgrade and **each member taps once to follow it**; we
>    show who's asking, because that's a judgement only a person can make. Even on a circle with an
>    owner it turns on only once everyone's devices have updated and joined, and it only ever changes
>    *which key* seals content, never *whether* content is encrypted. Its audit to date is an
>    **internal, AI-driven adversarial review** — 0 critical, 0 high — which is a strong first pass,
>    **not** a formal external audit; an independent cryptographer's review is planned and we don't
>    claim it's done. It is **MLS-*shaped*** (TreeKEM mechanisms on Haven's own post-quantum
>    primitives), **not** RFC-9420 wire-interoperable.
>
>    *(Superseded 2026-09-02 — kept as the record of what was said at 1.0.7. The paid external
>    review is **not** planned: Haven is free and unfunded. It is replaced by open review — anyone
>    may audit and report privately to `apps@wemiller.com`, credited by name. See
>    [`docs/SECURITY.md`](docs/SECURITY.md) → Security review. Everything else above still holds.)*

### Security

- **Seedless device linking (seed-drop, D16 Phase 2 · S2–S5 core).** Historically every device you
  linked held a *copy of your account master seed*, so revoking a device was a strong deterrent
  against a **lost/stolen** phone but only advisory against a genuinely **compromised** one (the
  seed it already held kept decrypting, and — because roster authority *was* the account key — a
  seed-holder could re-sign a higher-version device list and re-add itself). This release re-roots
  day-to-day operation on **per-device keys**: a device now authors and signs under its own keypair,
  carries an account-signed `DeviceCredential`, and content seals to authorized **device bundles**.
  A device enrolled through the new **seedless** flow holds *only* its device key + credential and
  **never receives the master seed**; the seed concentrates on one primary device
  (Secure-Enclave-wrapped) plus the existing SE-wrapped iCloud-Keychain escrow. Seedless-enrollment
  onboarding UI ships on **iOS, macOS, Android, and desktop**. See
  [`docs/SEED-DROP-DESIGN.md`](docs/SEED-DROP-DESIGN.md).
- **Revocation becomes a cryptographic cut — content *and* the account-state channel.** With the
  machinery above, revoking a device can now cut it off cryptographically: it is excluded from the
  circle's next key commit (can't read anything posted after) **and** the self-sync key is re-keyed
  on revocation, so a revoked device can no longer read or write your account-state stream
  (profile / contacts / circles / settings). A seedless device also **cannot forge** a higher-version
  roster to re-add itself, because roster authority is the account key it does not hold. Proven by
  the `s5` core test (a revoked seedless device can neither decrypt post-revocation content nor
  re-enter). **Rollout is per-circle:** the account-key seal is retired for a circle only once every
  member's devices affirmatively advertise capability (an all-present-positive signal, never inferred
  from absence), so until your circle finishes updating, revocation stays on the safe dual-seal path.
- **MLS-style group encryption — TreeKEM on Haven's own PQ primitives (D16 Phase 5, enabled for owner-verified circles).**
  A ratchet-tree group layer — propose/commit/welcome, O(log n) path updates, a one-way epoch
  schedule — that adds **post-compromise security** (a device that refreshes its leaf heals a past
  key exfiltration within the weekly rotation, without anyone noticing the compromise), a real
  **forward-secrecy deletion discipline**, and **per-message forward secrecy for DMs** (a sender
  ratchet). It reuses Haven's existing hybrid primitives (X25519+ML-KEM-768 → AES-256-GCM,
  Ed25519+ML-DSA-65) and the shipped epoch/content path unchanged — the tree only changes how the
  32-byte epoch key is *agreed*. It is deliberately **not** RFC-9420 interoperable (every ratified
  MLS ciphersuite is classical; interop would regress the post-quantum posture that is the product's
  headline). The core keying master switch **defaults off**, and the 1.0.7 clients **enable it** —
  but only for circles with a **verified owner**, i.e. circles created from 1.0.7 onward, whose id is
  cryptographically bound to their creator. **Circles that already exist do not switch over by
  themselves:** they have no owner (nothing recorded who created them), and an owner cannot be added
  after the fact in a way other members could trust, so they keep the encryption they already have —
  which still cuts off someone you remove. To carry an older circle across, whoever made it **offers
  an upgrade** and **each member taps once to follow it**; the app shows who is asking, because no
  signature can prove someone created a circle that never recorded an owner — that judgement is a
  person's. Even on a circle *with* an owner the layer activates only **once every member's devices
  have updated and joined** (an all-present/all-joined gate), and until then it stays byte-identical
  to the live sender-keys+epochs path — a device that falls behind reverts within one sync, and it
  only ever changes *which key* seals content, never *whether* content is encrypted. The crypto has had an
  internal, human-directed adversarial code review; a formal external cryptographer's review is
  planned and remains the gate before the core default flips on (design M7). See
  [`docs/TREEKEM-DESIGN.md`](docs/TREEKEM-DESIGN.md).
  *(Superseded 2026-09-02 — kept for the record. No paid external review is planned; open review
  replaces it, reported privately to `apps@wemiller.com` and credited by name.)*

### Added

- **Storage management** (all clients). A media-cleanup screen lists everything you've downloaded,
  **sortable by size**, with multi-select delete; deleting media **keeps the metadata** and leaves a
  **re-downloadable placeholder**, so a freed photo/video comes back on demand and nothing about the
  post is lost. A per-item **"keep on this device"** pin protects anything you never want auto-swept.
- **Local + relay retention limits, that really delete.** You can cap on-device media by **age and/or
  size**; auto-delete now **actually removes the media bytes** (with a real blob GC — purge-linked
  deletion plus an orphan sweep — on iOS, Android, and desktop), not just hides the post. A relay
  operator can likewise choose **time and/or size** retention (least-space-wins), and expired content
  is genuinely deleted from the log, not merely masked.
- **Video compression** on posting (Android transcode landed; the optimize-vs-lossless toggle carries
  across), so clips cost less storage and bandwidth end-to-end.

### Changed

- **Stories: full cross-platform parity.** Story styling — including **media framing** — now travels
  intact between platforms, and desktop authors styled captions, so a story looks the same to
  everyone regardless of what they're on.
- **Automatic, in-place migration.** Existing accounts, circles, history, and contact with
  un-upgraded (1.0.x) peers are preserved throughout: devices keep reading older account-sealed
  content (dual-open), capability is negotiated peer-to-peer, and every transition is additive and
  gated on a positive signal — there is no flag day, no re-onboarding, and no new identity.

### Fixed

- **Metadata / GPS leak on video closed on the desktop export path** (the last platform where a video
  could carry EXIF/GPS), matching the iOS and Android strips already in place. A fixed
  plaintext-media-cache leak was also closed as part of the blob-GC work.

### Platforms

- **Windows is live on the [Microsoft Store](https://apps.microsoft.com/store/detail/9NKTFH1MF4LM)**
  (x64 & Arm64), no longer distributed via GitHub Releases. Linux GUI + the `haven-relay` daemon
  continue to ship free on GitHub Releases.

## [Unreleased] — 2026-07-14

### Added
- **Live device-to-device delivery** (multi-device D16, Phase 4b). A post authored on your phone now
  lands on your Mac *while you're looking at it*, instead of after its next mailbox poll — up to 120s
  on iOS, 30–180s on Android/desktop. The fan-out lists that reach your contacts deliberately exclude
  you, so your own devices previously had no direct path at all and depended on that poll (or, on iOS
  only, a push wake). Core: `haven_net::livedelivery`; wired on iOS/macOS + Android.
  **Strictly additive:** the mailbox upload is unchanged and unconditional, so live delivery only
  changes how *fast* a sibling learns, never *whether* — a sleeping device, or one you link tomorrow,
  gets exactly what it always did. Attempts are bounded (3s/device, 5s total) so a sleeping sibling
  never holds a post behind iroh's ~30s dial timeout, and never dial our own id (the self-connect
  path-discovery leak) or the account id (a contact handle that resolves to no endpoint under
  per-device transport seeds). Proven both ways in `core/haven-net/tests/live_delivery.rs`: delivery
  with **no relay in the test at all**, and the identical event still arriving when the direct path
  is dead.
- **Blurred media backdrop.** A tall photo or clip no longer sits in a narrow column with the card's
  grey either side — the page now spans the card and a blurred, cropped copy of the media fills the
  letterbox. All four clients. Video uses the poster still, not a second live layer: an `AVPlayer`
  only ever feeds one `AVPlayerLayer` (and `MediaPlayer`/`ExoPlayer` drive one surface), and behind a
  24pt blur a still is indistinguishable from a moving copy at zero extra decode.
- **Carousel for 2–10 items of any aspect**, replacing the two-row masonry for small mixed sets. Pages
  take the tallest item's shape (clamped) so nothing crops; the backdrop masks the difference.
- **Web-routed post links** — `https://wemiller.com/apps/haven/#p/<circle>.<post>`. The payload rides
  the URL **fragment**, so the host never learns which post is being read. Legacy `haven://p/…` still
  parses. Universal Links / App Links now verify against association files at the domain root.
- **Relay nudge**: a dismissable banner (>2 members, no relay of the circle's own) plus a walkthrough
  covering what a relay does and how the encryption works. All clients.
- **Android: inline feed autoplay** with a centered-post coordinator — exactly one player alive at a
  time (measured via `dumpsys media.player`), muted by default, capped at 128 MB per clip.

### Fixed
- **Docs promised an onion/Tor mode we won't build.** The threat model's IP promise ended in
  "optionally fully hidden", carried by a "planned, not yet shipped" opt-in onion mode — repeated
  across five docs, both marketing pages, and the relay README. The research spike (`docs/TOR.md`)
  concluded **don't recommend**: Tor is TCP-only, so iroh's QUIC/UDP data plane and WebRTC calls can
  never traverse it, and the one constructible variant deletes direct P2P and calling. It's now
  recharacterized as evaluated-and-declined, with VPN or a self-hosted relay/discovery node as the
  supported way to hide your IP from a node. Same honest-IP-guarantees discipline as D14 — an honest
  downgrade beats a stale promise.
- **"Never linked to you" was not true, and is gone** (closes audit **F8**). A configured relay
  authenticates each peer by its iroh node id — which *is* that peer's Haven public key
  (`blobstore.rs:537`) — because that check is what enforces circle membership (`:687-709`) and
  self-sync slot ownership (`:742-748`), and what stops a stranger who learns the relay id from
  enumerating a mailbox. So the relay holds `IP ↔ node id` in memory while it moves your bytes.
  `RELAY-AND-DEPLOY.md`'s "ephemeral rendezvous tokens, not Haven public keys" described a design
  that was never built, and contradicted `SECURITY.md`, which was already honest about it. The
  promise across the docs, both web pages and the relay README is now **never logged, never sold,
  never readable** — explicitly *not* "never seen" — and what a relay can't do is tie that key to a
  real-world you, since there's no account, name, email or phone in the system to tie it to.
- **Relay walkthrough claimed adding a member rotates the circle key. It doesn't** — rotation happens
  on removal/block, device-roster changes, and the periodic `rotate_circle`. The old wording implied a
  new member was cryptographically fenced off from earlier posts; they aren't. Traced to
  `GROUP-KEYING.md` saying "every membership change", which is now corrected at the source.
- **Unsent posts no longer clutter the feed** — and the profile/You screen now filters them too, which
  it never did while other people's profiles always had.
- **macOS: real Liquid Glass adopted throughout.** Sheets that rendered grey bands above and below the
  gradient (Connect, Edit profile, circle + circle settings, reaction detail, DM picker, new circle,
  edit post, connection requests, react picker, share screen, add-to-call, video trimmer) now use
  `HavenMacSheet`; ~20 controls that drew a custom circle/pill without a button style — including every
  emoji in the reaction grid — no longer get macOS's rectangular bezel behind them.
- **Reaction menu** no longer hides its quick emoji behind a submenu (a `ControlGroup` collapsed to
  `❤️ 😎 👍 ›` on macOS); the emoji react on tap.
- **macOS audio**: `silent` is device-local again. It was syncing, so a phone's ringer switch dictated
  the Mac's audio and a late-arriving synced value restarted a song you'd muted. macOS now starts
  muted; the async `play()` path got a real generation token; the speaker button was dead while muted;
  a looping video restarted the song on every loop.
- **macOS post camera** now tucks its filter strip behind a toggle, matching the story camera.
- **Desktop**: video backdrops captured a black frame (`loadeddata` fires before a frame is drawable)
  and `requestVideoFrameCallback` never fires for a paused video, so every video backdrop would have
  shipped black; the blur ran on a full-resolution bitmap (1152×2048 → now 36×64).
- **Android demo seed**: friend posts, stories and DM lines never landed — a bare `receive(envelope)`
  can't open an epoch-sealed event without the author's key commit, so the demo feed had 3 posts
  instead of 8 and every seeded reaction was a no-op. Ported Apple's `replayIntoMain`.

### Infrastructure
- **Xcode Cloud** could never build: `apple/*.xcodeproj`, `apple/Generated/` and `*.xcframework` are
  all generated and gitignored, and no `ci_scripts/` existed. Added `ci_post_clone.sh` that restores
  `HavenFFI.xcframework` from a GitHub Release keyed by the `core/` tree hash (build only on a miss),
  then runs XcodeGen — so a full Rust compile doesn't burn the free monthly compute allowance. Set
  `GITHUB_TOKEN` on the workflow to enable the cache.

## [0.1.0-beta.39] — 2026-07-13

### Fixed
- **Android & desktop parity** for the beta.38 relay/media fixes: media now mirrors to (and loads
  from) any reachable relay you share; each device publishes its account-signed roster so a headless
  relay authorizes it; deleted relays stay deleted across your own devices (timestamped last-writer-
  wins on delete-vs-re-add); and large media is sealed file-to-file to keep memory flat. iOS shipped
  these in beta.38 / App Store 1.0.4.

## [0.1.0-beta.38] — 2026-07-13

### Fixed
- **Deleted relays finally stay deleted.** Deleting a relay ("Delete now" or Deactivate) now writes a
  proper, timestamped tombstone that syncs across your devices, and *nothing* auto-resurrects it: a
  passive re-announce from any member (or your own relay reopening) no longer brings it back, a stale
  re-add can't beat a newer delete (last-writer-wins on the actual timestamp), and launch/bootstrap
  adopt skips relays you've deleted. A deleted relay returns ONLY when you explicitly re-add it. (Fixes
  a family of resurrection paths — the "I delete it and it keeps coming back" loop.)
- **Your own relay accepts your own devices.** A headless/NAS relay authorizes members by account id
  from its link, but a device connects as its device id, so it was rejecting your phone's messages
  (`ERR forbidden`). Your device now publishes its account-signed device roster to the relay, which
  verifies the signature and authorizes your device ids — messages and DMs flow through your own relay.
- **Media lands on any reachable relay** (permission-free), so a video reaches a hosted/NAS relay over
  iroh even when a circle's own relays are offline, and replicates from there.

## [0.1.0-beta.37] — 2026-07-13

### Fixed
- **Your own relay rejected your own devices ("ERR forbidden"), and deleted relays kept coming back.**
  Two symptoms, one cause: a device connects to a relay as its DEVICE id, but your devices didn't
  reliably learn each other's device ids, so each rejected the other — and relay-deletion tombstones
  (which ride the same channel) never propagated, so a device kept re-announcing relays you'd deleted.
  Two fixes: (1) each device now publishes its own device roster over self-sync, so your devices
  recognise each other over any relay they share; (2) a **headless/docker relay** — which only knows
  account ids from its invite link and so forbade every device — now accepts an **account-signed device
  roster** written to `haven/devroster/<account>`, verifies its hybrid signature without decrypting
  anything, and authorizes that account's device ids. Requires the relay AND the app on beta.37.
- **Media had nowhere to land is now mirrored to every reachable relay.** Media keys are permission-free
  on a relay (a relay can forbid a device's messages while still storing its media), so media is now
  mirrored to — and fetched from — every known relay, not just a circle's own. A video lands on any
  reachable relay (e.g. a hosted/NAS relay) even when the circle's own relays are offline, and mesh
  sync replicates it onto the circle's relays when they return.

## [0.1.0-beta.36] — 2026-07-12

### Fixed
- **Posting a large video crashed the app instantly.** Sealing a video for backup passed the whole
  sealed blob back across the Rust↔Swift boundary as one contiguous buffer; on a big clip that single
  allocation trapped (`EXC_BREAKPOINT`) and killed the app before anything synced. Large media is now
  sealed **file→file in native memory** (`seal_circle_media_file`, symmetric to the existing decrypt
  path) and streamed to the mailbox in 8 MB windows, so a 600 MB+ video posts without a memory spike.
- **DMs couldn't be stored on a shared relay.** A relay configured with any circle's membership
  rejected every direct-message operation with `ERR forbidden`, because DM conversations are never
  registered on a relay whose host isn't a DM participant — silently breaking offline DM delivery.
  DMs are now accepted from any known member of the relay (strangers still refused; DM bodies stay
  end-to-end sealed, so a relay can carry but never read them).
- **Media had nowhere to land when a circle's relays were unreachable.** Media is now mirrored to —
  and fetched from — any reachable relay you share (bootstrap relays, and any reachable known relay
  when the circle's own relays are down), not only the circle's configured relays. Content-addressed
  media replicates onto the circle's relays via mesh sync once they return.
- **"My posts sync again and again" heat/traffic.** Media that couldn't reach any relay was re-read,
  re-sealed and re-uploaded every 2 minutes forever. It now backs off exponentially (2 min → capped
  1 h) and clears the moment the blob lands anywhere.
- **Post camera: sideways portrait video + rough UX.** Portrait clips recorded sideways because the
  capture rotation was only set when the device rotated; it's now locked from the physical device
  orientation at record-start, so portrait records portrait. The camera is portrait-locked so the
  shutter never moves (always one-hand reachable) while rotating still captures landscape/portrait
  automatically; the filter strip is collapsed by default (a toggle reveals it, clear of the shutter);
  and pinch-to-zoom was copied over from the story camera.
- **One bad relay could stall all the others.** Relay operations now time out (12 s dial / 30 s op)
  so a single hung relay can't freeze the serial fan-out, and a relay is only reported reachable after
  a real operation succeeds — not merely because a client object was constructed.
- **Mac rang nonstop for 20+ minutes.** An incoming-call ring had no upper bound: if the caller's
  fire-and-forget hangup frame never arrived (caller offline, dropped frame, or a stale invite
  copy delivered late through a relay hop), the looping ringtone played forever. Ringing now
  always stops after 60s and records a missed call (a "Missed call" notification is also posted
  when the caller cancels before you answer). Declining can no longer be re-rung by the caller's
  in-flight invite retransmits (ended sessions are tombstoned past the ~30s retransmit burst),
  and group invites now carry a send timestamp — a copy older than 3 minutes never rings.
  The timestamp is a 4th length-prefixed field on frame 21; Android/desktop parsers already
  ignore trailing fields (locked in by new wire tests on both), so cross-platform calls are
  unaffected. Android/desktop should adopt the same bounded ring + timestamp next.
- **Relay-hosting Mac kept the display awake for days.** Hosting the in-app relay held a
  `PreventUserIdleDisplaySleep` power assertion (misleadingly named "Haven media playback") for
  the app's entire multi-day lifetime — observed at 69+ hours. The Mac assertion is now
  `PreventUserIdleSystemSleep` named "Haven relay hosting": the display sleeps normally while
  the machine stays awake to keep serving the mailbox. (iOS keeps the screen-on behavior — the
  app only relays while foregrounded.)

## [0.1.0-beta.35] — 2026-07-12

### Fixed
- **Deleted relays stop returning — now on Android & desktop too.** A relay you deleted came back
  when its owner reopened the app (their device re-announced it, and the old owner-gate reactivated
  it, ignoring your deletion). Relay tombstones are now timestamped last-writer-wins: a deleted relay
  reactivates only on a genuine re-add newer than your deletion, never on a mere reopen; a
  merely-deactivated (not deleted) relay still comes back when its owner re-announces it. The relay
  announce carries an `addedAt` adoption stamp, byte-compatible across iOS/Android/desktop. Legacy
  tombstones are migrated on load. Ships on Apple as 1.0.3; this brings the same fix to Android and
  the desktop app. (Re-delete any already-resurrected relay once on the fixed build; it then stays
  gone.)

## [0.1.0-beta.34] — 2026-07-10

### Fixed
- **Crash + runaway heat: iroh path-management out-of-memory — all platforms.** Upgraded the
  transport stack (iroh 1.0.0 → 1.0.2, QUIC engine noq 1.0.0 → 1.0.1) to fix an unbounded
  path-queue growth that OOM-crashed the app after minutes on a real network and drove the device
  heat. Full detail below (it was diagnosed from an iOS TestFlight crash, but the leaking code is in
  the shared core, so Android, desktop, and the relay all get the fix). See beta.33 notes.

## [0.1.0-beta.33] — 2026-07-09  ·  App Store 1.0.1

### Fixed
- **Crash + runaway heat: iroh path-management out-of-memory (the real dominant cause).** A
  TestFlight crash report showed a Rust `handle_alloc_error`/`rust_oom` abort deep in iroh's QUIC
  path manager — `VecDeque::grow` inside `open_path_on_conn` / `RemoteStateActor::open_path_on_all_conns`
  — i.e. an unbounded queue growing as the connection's network paths flapped open/abandoned, until
  the app ran out of memory (~6.5 min on a real network). This path-flap churn was also burning CPU,
  making it the dominant device-heat source above the UI issues fixed earlier this wave. Upgraded the
  transport stack — **iroh 1.0.0 → 1.0.2** and its QUIC engine **noq 1.0.0 → 1.0.1** — whose changelog
  specifically fixes "unbounded accumulation of pending path responses," `PATH_CIDS_BLOCKED` handling
  for abandoned paths, and an `active_connections` underflow: exactly this failure mode. (The path
  count can't be tuned down as a workaround — iroh ignores `max_concurrent_multipath_paths` below its
  recommended floor of 13 — and disabling multipath would regress cross-NAT media delivery.)
- **Random non-delivery of posts/stories/messages in circles — the big one.** A member could
  silently never receive a post even after everyone handshook and approved. Root cause: the relay
  mailbox marks a content key "seen" (persistently) the moment the bytes are fetched, but the
  buffer that holds an event waiting for its epoch key-commit or the sender's device roster
  (`pending_epoch`) was IN-MEMORY only — killing the app dropped it, and the mailbox never
  re-served the key (deterministic re-seal ⇒ same key ⇒ filtered by the seen-set). Now the buffer
  is **persisted** and re-drained on every key-commit AND roster arrival, and an "unknown sender"
  event (multi-device roster lag) is buffered instead of dropped. The engine state is also saved
  after a poll that only buffered, so nothing is lost on a kill. Regression test added: an event
  received before its key commit survives a restart and is recovered when the commit lands.
- **Media now pulls from the relay's stored copy first.** `requestMissingMedia` fired the direct
  peer-to-peer request alongside the relay restore, so an online author streamed the bytes
  device-to-device even though the relay already held them (heat + bandwidth on both ends). The
  relay/S3/own-store restore is tried first; the direct ask is a fallback only when there's no
  mailbox or the stored copy can't be fetched.
- **Relay copies no longer expire while people still want them.** A post was refreshed against the
  relay's 30-day GC only by its AUTHOR, so an author offline 30 days lost the post for everyone. Any
  active member now TOUCHes the mailbox keys it holds on the daily pass — any online reader keeps a
  post alive.
- **Device overheating — adaptive sync cadence.** The biggest heat source was a 20s timer blasting
  hello+roster to every contact across every circle, re-announcing relays, and mesh-dialing sibling
  relays — every 20s, forever, even with the app open and idle. Both sync timers are now adaptive:
  they keep a cheap heartbeat, but the expensive fan-out/poll only runs when due (20s/30s base,
  stretching to 60s/90s after 3 min idle, 120s/180s after 15 min). Any real activity — foreground, a
  post you send, a message arriving, a peer connecting — snaps the cadence back to tight instantly,
  and pushes still wake the app for immediacy. An open-but-idle phone no longer runs the radio hot.
  Now on **all three platforms**: iOS/macOS, Android (`HavenNet` sync loop), and the desktop Tauri
  engine (`engine.rs` mailbox loop) share the same base intervals, idle multipliers, and reset triggers.
- **No more re-downloading old posts on every launch (device heat).** The mailbox "seen" cursor was
  saved on a 2s debounce and lost if the app was killed during the initial sync burst, so the next
  launch re-fetched + re-verified the whole mailbox. It's now flushed synchronously on
  backgrounding. Idle churn cut too: the 50-event re-seal + media push for nearby catch-up run only
  when a nearby peer is actually connected, and multi-device self-sync is throttled from every 30s
  to ~2 min.
- **Calls: less lag, pixelation, and audio drop-out.** The video encoder now prefers **H264**
  (hardware on Apple) instead of possibly landing on software VP8/VP9 that pegs the CPU and starves
  audio; senders are bitrate-capped and set to **degrade gracefully** (resolution + framerate drop
  together under pressure) so audio wins the CPU fight.
- **A removed relay can be re-added again.** A removed relay could never be re-announced to members
  (the owner-gate can't recognize an external relay's owner). Relay tombstones are now timestamped
  LWW: a re-add newer than a member's "forgot" time reactivates and repopulates across the circle,
  while a stale echo (older adoption stamp) still loses — no zombie relays.
- **The Docker relay keeps its node id across restarts.** Set `HAVEN_RELAY_SEED` (64 hex,
  `openssl rand -hex 32`) to pin the relay's identity independent of the `/data` volume — a
  recreated container no longer mints a new node id the circle has to re-adopt. Documented in the
  compose file + relay README.

- **Choppy scrolling everywhere + device heating within seconds (the real cause).** Every inbound
  network frame — every peer hello, every media chunk — unconditionally set `@Published`
  `internetActive`/`nearbyActive = true` on `FeedStore`, the object the entire UI observes. Because
  `@Published` fires a change notification even when the value is unchanged, this re-rendered the
  WHOLE app on every packet: during a media transfer (~30–80 chunks/sec) or a post-background
  reconnection burst, that's dozens–hundreds of full-UI re-renders per second — the app-wide scroll
  jank and the "warm in seconds" heat, and worse after backgrounding (all contacts reconnect at
  once). Now it publishes only on the real false→true transition. Also: the "last seen" tracker
  serialized its whole dictionary to disk on the main thread on every DM message during a sync
  burst — now debounced to one write per few seconds. (A related earlier fix: the Messages-tab
  unread badge was decoding a full feed per DM conversation on the main thread inside the
  per-refresh hot path — now event-driven only.) Diagnosed from the device's own iroh connection
  trace (which ruled out a networking runaway) plus the frame-dispatch path.
- **Contact avatars re-decoded on every render (main-thread JPEG decode).** `PeerAvatar` looked up a
  contact's avatar in its `body` — which base64-decoded the string and built a brand-new `UIImage`
  (JPEG-decoded on the main thread at draw) on *every* render, for *every* avatar on screen, also
  defeating UIKit's own decoded-bitmap cache. On-device Time Profiler (over USB) showed this as the
  image-decode cost that spiked the main thread during render bursts. Decoded avatars are now cached
  per contact and invalidated when the photo changes — so scrolling and app-switcher snapshots no
  longer re-decode every face. (Profiling also confirmed the post-quantum signing crypto runs 100%
  off the main thread, so it costs battery during sync but never blocks scrolling.)

### Added
- **Storage usage + "keep my own posts".** Settings → Storage shows how much space synced media
  uses on this device. When auto-delete is on, a new "Always keep my own posts" toggle preserves
  your own posts in your feed as a personal archive (a sender-set expiry on your own post still
  applies). The auto-delete footer now states the semantics plainly: it only tidies YOUR view and
  never deletes anything for anyone else.

## [0.1.0-beta.32] — 2026-07-09

### Added
- **DM unread badges (Android + desktop).** Same feature as beta.31's Apple badges, ported:
  Android gets the pill on conversation rows (pinned rows included) plus a Messages tab badge;
  desktop gets it on thread rows, pinned tiles, and the sidebar Messages badge (which previously
  showed the *total* thread count — it now counts conversations with unread). All three
  platforms share the `setting:dmLastRead` self-sync key (JSON map circleId → unix-ms, per-key
  MAX merge), so reading a thread on any device clears its badge on every other, iPhone ↔
  Android ↔ PC alike. Android: `DmRead` (SharedPreferences); desktop: `Prefs.dm_last_read` + a
  `mark_dm_read` Tauri command. No core changes — self-sync keys are opaque pass-through.
  (Landed just after the beta.31 tag was cut, so it ships as its own release.)

## [0.1.0-beta.31] — 2026-07-09

### Fixed
- **Desktop/relay release builds restored.** The beta.30 `release` workflow failed to compile
  (`Engine::moderation_flag` used reqwest's `.json()` but the desktop crate builds reqwest with
  `default-features = false`, no `json` feature) — so the latest GitHub release shipped with no
  Windows/Linux/flatpak/relay assets and the website's download cards sat on "Building…". The
  ledger ping now serializes its body explicitly.

### Changed
- **Website reflects launch.** haven's landing page no longer says "free while in beta":
  iPhone/iPad/Mac are live on the App Store as a one-time $9.99 purchase; the Android and
  desktop betas remain free until they ship. Download section headline updated to match.

### Added
- **DM unread badges (Apple platforms).** Conversations now show an unread-count pill — on the
  row, on the pinned tile's avatar (iMessage-style), and on the Messages tab (which counts
  conversations with unread, not raw messages). Read state is a per-conversation watermark
  (`DMReadStore`): persistent across launches, advanced only by actually opening the thread —
  opening the Messages tab no longer clears anything. Watermarks self-sync across your devices
  with a per-key MAX merge (monotonic, so a fresh device can never "un-read" a sibling), and are
  seeded on first run so pre-existing history doesn't light every conversation up as unread.

## [0.1.0-beta.30] — 2026-07-06

### Added
- **Zero-tolerance terms of use gate (Apple platforms; App Review 1.2).** Agreeing to the terms
  is now the only door into Haven: new users agree as the final onboarding step ("I agree —
  enter Haven"), and anyone already past onboarding — upgraders, restored identities, linked
  devices (whose flows skipped onboarding's last step) — hits a standalone full-screen
  `TermsGateView` on next launch. The in-app summary spells out zero tolerance for
  objectionable content or abusive users, what's never allowed, circle enforcement
  (report/remove/block), and the content-free moderation ledger; the canonical text lives in
  `docs/TERMS.md` (linked in-app). Acceptance is versioned (`haven.terms.acceptedVersion`) so
  materially revised terms re-prompt everyone.
- **Decentralized content reporting (Apple platforms; App Review 1.2).** Haven circles have no
  owner and the developer holds no keys, so moderation belongs to the members: a new sealed
  `Report` event (`core`: `EventKind::Report`, `report()`/`reports()` FFI) broadcasts a report
  to the WHOLE circle — reporter, reported author (full node hex, resolvable even on devices
  that never received the post), offense category, and an optional note that never leaves the
  circle. Reporting hides the post for the reporter instantly and can block the author in the
  same motion; every other member sees a "Reported by …" banner on the post with their own
  actions (hide for me / remove from circle / block). Older clients drop the unknown event kind
  safely. Reports and blocks also append a **content-free entry to a permanent moderation
  ledger** on the push Worker (`/flag`): actor node id × subject node id × action × category —
  identity-vs-identity only, no content, no PII, so abuse patterns (many reporters × one
  identity) stay visible in a system where the developer can see nothing else.
- **Content reporting on Android and desktop (parity).** The same decentralized moderation UI on
  the other two platforms: Android gets a report sheet (`ui/ReportUI.kt` — the five Apple-identical
  categories, optional circle-only note, "also block" toggle, instant local hide via
  `HiddenStore`), the "Reported by …" banner with per-viewer actions (hide for me / remove from
  circle / block), and ledger pings (`core/Moderation.kt`); the Tauri desktop gets
  `report`/`reports` commands, the same report dialog + reported banner in the web UI, and a
  backend-side ledger ping (`Engine::moderation_flag`) that also covers every block. Category
  wording is identical across platforms so ledger entries aggregate cleanly.

### Fixed
- **macOS UI polish sweep: glass, pills, and single surfaces everywhere.** The Mac app's chrome
  had accumulated doubled control surfaces and stock-AppKit artifacts. New design vocabulary in
  `Theme.swift` — `havenGlass` (real Liquid Glass on macOS/iOS 26+, material fallback below),
  circular/pill glass button styles, a one-surface pill text-field style, and a `HavenMacSheet`
  scaffold that runs the brand gradient to a sheet's extreme edges with glass chrome. Applied
  across the app: the report sheet is a hand-rolled column (macOS Form's label column shifted
  everything right), every custom-shaped text field drops the system bezel that doubled inside it
  (onboarding name, edit profile, edit post, connect, restore, location label), the video mute
  chip no longer draws a rectangular bezel behind its circle, sheet toolbar text buttons are
  glass pills, the in-app browser header uses glass chips, and onboarding/terms/edit-profile/
  connect/device-link center a readable column instead of smearing across wide Mac windows.
  iOS keeps its shipped look (all chrome changes are macOS-conditional or visually identical).
- **Call audio has priority: no post music or video sound while a call is ringing, connecting,
  or live (all platforms).** Feed songs, story soundtracks, the DM song pill, and video audio
  could keep playing (or be started by scrolling) over an active call. Now a starting call
  silences whatever is playing immediately — the outgoing dial and the incoming ring both hook
  the same silencer — and every raise-audio path is gated for the whole call lifecycle, at the
  playback chokepoints so no entry point can sneak sound back in: Apple `MusicPlayback`
  play/resume/unduck + `AudioCoordinator` (feed videos stay playing, muted; stories mute their
  clip mid-call via the call state), Android `MusicPlayer.toggle` + `VideoTile` volume (feed +
  stories; recomposes on call state), desktop `syncFeedVideoSound()` (every `<video data-video>`
  forced muted from first ring to teardown). Normal sound rules resume when the call ends —
  nothing auto-blasts; playback comes back through the usual feed interactions.

## [0.1.0-beta.29] — 2026-07-06

### Fixed
- **Media backup no longer re-reads + re-seals whole video files just to discover nobody
  needs them.** `backup(ref:)` (iOS/macOS), `uploadMedia` (Android) and `upload_media`
  (desktop) loaded the ENTIRE media file into RAM — and on Apple re-sealed it (~2× the file
  size transient) — whenever ANY destination relay wasn't yet confirmed in the backup ledger,
  even if that relay was unreachable or in backoff. On macOS this meant a 522MB and a 673MB
  video were re-sealed on EVERY backfill pass (multi-GB RSS spikes every ~2 minutes, forever,
  for relays that were never coming back). The media key is content-addressed (independent of
  the sealed bytes), so all three platforms now run an existence-probe phase FIRST: confirmed
  blobs go straight into the ledger, and the file is only read + sealed when at least one
  destination is actually reachable AND missing it — a relay that's unreachable or inside its
  RelayHealth backoff window is skipped without touching the file. Desktop additionally gains
  the persisted `media-backed-up.txt` ledger it never had (iOS `MediaBackupLedger` / Android
  `backedUp` parity — it used to re-upload every blob to every relay every 2 minutes).
- **The build-174 runaway leak / watchdog kernel panic: dials are now single-flight per peer.**
  The Mac app hit 100% CPU on one background thread with footprint growing ~41MB/s
  (7.0→10.4GB in 88s, jetsam lifetimeMax ~170GB overnight, then a watchdog panic). Symbolicated
  hot stack: `iroh RemoteStateActor::open_path_on_all_conns` — per-peer path-actor churn.
  The iroh trace showed the driver: bursts of 4–10 **concurrent** `endpoint.connect` calls to
  the SAME offline device id, microseconds apart (~9 dials/sec sustained; 6,688 connecting
  events vs 387 connected in one 24-min session). The per-peer dial gate couldn't stop it:
  it's checked *before* `connect` but only updated when a dial *finishes* (~30s for a dead id),
  so every send queued inside that window opened its own doomed `Connecting`, each one churning
  iroh's path machinery. A busy sync cycle fans out dozens of sends per peer (account→device-id
  expansion, restored to FULL device lists by the beta.28 roster healing — why 174 tipped over).
  `conn_for` now holds a per-peer async lock across the dial: concurrent senders queue, then
  either reuse the winner's connection or bail on the gate the winner's failure just set. A
  burst to one dead id collapses to ONE dial (regression-tested: `dial_single_flight.rs`).
  Verified live on the Mac: connect volume dropped ~40× and RSS holds a flat ~1.4GB baseline
  where build 174 grew without bound.

## [0.1.0-beta.28] — 2026-07-05

### Fixed
- **iOS→iOS calls now ring with Haven backgrounded or killed.** The PushKit→CallKit pipeline
  existed end-to-end but four defects kept it from ever ringing in the background:
  1. **The PKPushRegistry was only created in SwiftUI `.onAppear`** — a VoIP push that
     launches a killed app in the BACKGROUND never renders a view, so no registry existed,
     the queued call push had nowhere to land, and the phone stayed silent until Haven was
     next foregrounded. PushKit requires the registry by the end of `didFinishLaunching`;
     it's created there now (synchronously).
  2. **One VoIP token slot per account on the push worker** — every launch of ANY linked iOS
     device overwrote `voip:<nodeId>`, so only whichever device registered last could ring.
     Now a token LIST (like `/register`), `/call` pushes every device, dead tokens pruned.
  3. **A push-rung call could never become a working call.** The VoIP push rings with a
     placeholder session (`push:<caller>`); when the real frame-21 invite caught up it was
     DROPPED (session-id mismatch), and every SDP frame then failed `validSession` — answering
     from the CallKit screen produced a dead call. The placeholder now ADOPTS the real session
     (from the invite, or from the first offer in the answer-before-invite ordering), and
     re-accepts under the real id if the user already picked up.
  4. **`/call` did NOTHING when no VoIP token was registered.** It now falls back to a loud
     time-sensitive alert push through the regular token path ("📞 Incoming call" via the NSE;
     macOS gets its silent-decrypt banner), and both paths carry `apns-expiration` (~45s) so a
     late-delivered doorbell can't ring a call that's already over.
  Requires `cd push && wrangler deploy` + shipping the app to BOTH parties.
- **The same notifications fired again and again (all platforms).** Three compounding causes:
  the local-notification dedupe set was in-memory only (every relaunch forgot what was already
  notified — and at its 3000-entry cap it wiped ENTIRELY, re-arming every past banner);
  "notify newest" fired on ANY change in a circle (history backfill, key commits, epoch-
  rotation re-seals of old events) and then described the newest EXISTING message rather than
  what actually arrived; and Android/desktop had no dedupe at all (desktop notified per
  changed envelope, including key commits). Now: the dedupe store is PERSISTED on every
  platform (iOS/macOS `haven-notified.txt`, Android prefs, desktop `notified.txt`), caps trim
  instead of wiping, and a banner only fires when the circle's newest inbound item is
  genuinely fresh (< 10 min) — an old message resurfacing is never worth a banner. (The
  roster-revocation fix above removes the biggest churn *generator*; this makes banners
  immune to any future re-delivery/churn source too.)

### Added
- **Relay mailbox garbage collection (all platforms + CLI relay).** Deterministic sealing
  stopped NEW duplicates, but the thousands of legacy ones (a random-sealed copy of every
  event per backfill run, plus a full stale copy per epoch rotation) sat on every relay
  forever: each 30s poll re-LISTed ~6,700 keys (~700 KB per list from a remote relay) for an
  88-event circle, and mesh sync re-circulated the dead entries between siblings for good.
  Entries are opaque to the relay and live keys are never re-PUT (`has()` hits skip the
  write), so a bare mtime TTL would have eaten live history, and a deletion on one relay
  would be resurrected by the next anti-entropy pass. Shipped as three cooperating parts
  (`core/haven-net/blobstore.rs`, identical over iroh `haven/blob/1` and the HTTP relay):
  1. **`TOUCH` (iroh `T` / `POST /t/<prefix>`)** — daily, each member sends the refs of every
     envelope it can deterministically re-seal (own events + current key commit + roster) in
     ONE batched request per relay; the relay bumps those entries' liveness (mtime) and
     replies with the keys it lacks, which the client re-PUTs — the refresh doubles as repair
     and self-heals a relay that GC'd a long-offline member's history. `HAS`/`HEAD` hits
     refresh too; the host's own in-process relay is touched locally (no iroh self-dial).
     Client wiring: iOS/macOS `SharedStore.refreshMailbox` off the daily backfill gate (now
     also re-checked on the 30s poll timer so an always-open Mac refreshes without a
     relaunch), Android `refreshMailboxKeys` off the persisted daily gate, desktop
     `Engine::refresh_mailbox` off a new daily gate in the 15s loop.
  2. **TTL sweep** — every relay host (CLI daemon, in-app RelayHost on iOS/Android/desktop,
     `BlobServer`) hourly deletes `haven/mailbox/**` entries idle > 30 days plus abandoned
     `.part` files; media and self-sync slots are never swept. A `.haven-gc-enabled` marker
     delays the first deletion by 48h so members get a refresh cycle in before anything goes
     (pre-GC stores have ancient mtimes on LIVE entries too).
  3. **Age-preserving mesh sync (`AGES` verb)** — anti-entropy now exchanges `(key, idle-age)`
     pairs, skips mailbox entries already past the TTL (never resurrect what's dying
     elsewhere), and back-dates pulled files by the peer's age, so dead entries age
     monotonically across the whole mesh instead of ping-ponging back with fresh mtimes.
     Falls back to plain `LIST` (everything fresh) against a pre-GC sibling.
  Net: legacy duplicates, stale-epoch copies, and retention-expired events all age out of
  every relay within one TTL; the 30s poll LIST shrinks to the live set. Authorization
  unchanged in spirit: TOUCH follows PUT's membership rules, broad prefixes are refused to
  non-relays, and a member can only keep entries alive — deletion is purely the relay's local
  TTL policy. Accepted tradeoff (documented): an author inactive on ALL devices for > 30 days
  drops off relays until their next refresh re-PUTs everything; devices stay the source of
  truth. Also pinned `RUSTC` in `android/build-rust.sh` (parity with the Apple script) so a
  Homebrew rust can't shadow rustup's Android-capable toolchain.

### Fixed
- **Own-device revocation flip-flop — posts not syncing between your own devices (all
  platforms).** The account's device roster had the Mac's own device id stuck in `revoked`
  (observed live: roster v54 with the Mac's transport id revoked), so siblings never dialed it
  directly and every roster exchange re-signed + rotated every circle's epoch (`my_epoch: 76`
  on an 88-event circle). Two compounding bugs: (1) `DeviceList` union-merge treated `revoked`
  as grow-only, so the explicit re-authorization `register_device` performs at launch was
  re-tombstoned by ANY older roster copy — un-revocation could never propagate. Where two
  account-signed copies now disagree about a revocation, the strictly-newer version's verdict
  wins (replays have lower versions; ties keep the revocation). (2) iOS and Android
  self-registered BEFORE importing persisted state, so the imported (higher-version) roster
  clobbered the registration every launch — registration now runs after import (desktop already
  did). Ship to ALL your devices: an un-updated device keeps re-adding the tombstone.
- **Deleted/deactivated relays stop resurrecting (all platforms).** Every member re-announces
  every relay it holds proof-of-life for, and ANY announce reactivated a deactivated/forgotten
  entry — so a relay you deleted but which is still running somewhere (an old docker container)
  bounced back within one sync tick, forever. Reactivating an existing tombstoned entry now
  requires the announce to come from the relay's OWNER (the announced id is one of the sender's
  authorized device ids, or their account id for legacy account-id relays), authenticated via
  the sealed announce's verified sender (new FFI `open_circle_media_sender`). Third-party
  echoes of a tombstoned relay are dropped; brand-new relays still auto-pool.
- **Posts now carry their key commit to the mailbox.** With the full-history backfill throttled
  to daily, a relay-only peer could receive an event sealed under a fresh epoch long before the
  commit that opens it (it sat undecryptable in the pending-epoch buffer). Every authored event
  now uploads the epoch head (roster + current key commit, new FFI `export_epoch_head`)
  alongside it — near-free, since the commit is cached until the epoch/recipient set changes
  and the persisted seen-set dedupes.
- **30-second cold start on the circle feed, root-caused and fixed (all platforms).** Two
  compounding bugs:
  1. **The mailbox seen-set wasn't persisted.** Every cold start treated the ENTIRE relay
     mailbox as new and re-downloaded + re-verified every envelope — a real circle had
     accumulated ~6,700 mailbox entries for 88 events, so launch burned 30+ seconds on hybrid
     signature verification of duplicates the engine then discarded. The ingestion cursor now
     persists across launches (iOS/macOS `haven-mailbox-seen.txt`, Android
     `haven_mailbox_seen.txt`, desktop `mailbox-seen.txt`), and a key is only marked seen once
     its bytes are actually in hand (a failed download is retried instead of skipped forever).
     Identity reset/adoption wipes the cursor. (First launch after this update re-scans once to
     seed the cursor; every launch after that is fast.)
  2. **The mailbox grew without bound.** Backfill re-sealed the whole history on every launch
     (iOS) / every 2 minutes (Android), and every re-seal produced fresh random bytes — so the
     content-addressed mailbox key was NEW each time and relays accumulated a copy of every
     event per run. Event envelopes now seal **deterministically** (salt is a PRF over the
     plaintext keyed by the epoch key; nonce derived from the per-plaintext event key; the
     hybrid signature was already deterministic), so a re-seal reproduces byte-identical
     envelopes, the relay's `has()` dedupe finally works, and the mailbox stays at one entry
     per event per epoch. An edit derives a fresh salt → fresh key + nonce, so AES-GCM never
     reuses a (key, nonce) pair across distinct plaintexts; no wire change — old receivers just
     read the carried salt/nonce. Key commits (necessarily KEM-random) are cached — and
     persisted with the engine state — per recipient-set, so backfills reuse the same commit
     bytes until the epoch/membership/device set actually changes.
- **Full-history event backfill throttled to daily.** New-relay adoption and share-history
  still backfill immediately; the launch-time (iOS/macOS) and 2-minute-tick (Android) sweeps
  now run at most once a day — the re-seal is a hybrid signature per event, and the daily run
  is a cheap no-op thanks to the persisted seen-set + deterministic envelopes. The iOS re-seal
  also moved off the main actor.
- **`iroh-trace.log` capped.** The connection-diagnostic log grew unbounded (370MB observed on
  a daily-driver Mac) and re-opened the file for every line; it now starts fresh past 16MB and
  reuses one handle.

## [0.1.0-beta.27] — 2026-07-05

### Fixed
- **The frozen feed, root-caused and fixed (iOS/macOS).** "Swiping on a tall video post doesn't
  scroll" turned out to be TWO bugs, both reproduced and verified fixed live in the simulator:
  1. **A main-thread DEADLOCK froze the entire app** — not just scrolling. The sync-status badge
     re-evaluates on a schedule and synchronously read `MCSession.connectedPeers`, which
     dispatches into MultipeerConnectivity's internal queue; while the nearby mesh was busy
     (media chunks streaming — e.g. right after a video post, or whenever your Mac's Haven is in
     Bluetooth range) that read deadlocked against MC's receive thread. The app kept rendering
     its last frame but every touch was dead. Peer state is now cached from the session delegate
     (the sanctioned path); nothing touches MCSession synchronously anymore.
  2. **The video scrub gesture blocked the feed's scroll pan** — on iOS 26 a SwiftUI DragGesture
     on the video surface eats vertical swipes even when attached as `simultaneousGesture`
     (bisect-verified). The scrub is now a UIKit pan recognizer on the player surface that
     REFUSES to begin unless the movement is horizontal — vertical swipes never engage it, so
     the feed scrolls natively; horizontal drags scrub exactly as before (verified: scrub bar
     live in the same session where vertical swipes scroll).

## [0.1.0-beta.26] — 2026-07-04

### Fixed
- **Vertical swipes on tall videos scroll the feed — for real this time (iOS/macOS).** beta.25
  fixed the scrub gesture but missed the second eater: hold-to-pause was a HIGH-PRIORITY
  long-press whose sequenced drag claimed the whole swipe whenever your finger rested for 0.2s
  before moving — exactly how deliberate scrolls start. It's now simultaneous (video posts have
  no context menu to out-prioritize); a slow scroll may briefly pause the video and it resumes
  on lift.
- **Dead relays stop resurrecting and posing as "Reachable" (all platforms).** beta.22 made every
  member re-announce every relay id they'd ever learned — an echo chamber: dead relays came back
  on every device (receivers deliberately reactivate announced relays), media uploads kept
  burning timeouts against ghosts ("keeps reporting it is sending"), and the storage UI showed
  green for anything that simply hadn't been dialed lately. Announces are now LIVENESS-GATED:
  a device only re-announces relays IT completed a successful operation against within the last
  5 minutes (plus the relay it hosts) — a live relay is re-proven constantly by the mailbox
  poll, a dead one goes silent everywhere and ages out. The relay list now shows "Reachable"
  only with a proven success in the last 15 minutes ("Not verified recently" / "Unreachable —
  retrying" otherwise), so the status finally reflects reality. Forgotten relays stay forgotten.

## [0.1.0-beta.25] — 2026-07-04

### Fixed
- **Tall videos no longer block feed scrolling (iOS/macOS).** The video scrub drag was attached
  at high priority, so it won the gesture race for ANY movement — including vertical — and its
  internal "is this horizontal?" bail-out couldn't give the gesture back: a tall video was a
  wall you couldn't scroll past. Now: vertical swipes always scroll the feed (single-video
  scrub is simultaneous + axis-checked; the carousel scrub strip is capped at 96 pt instead of
  a third of the video), horizontal swipes page a carousel or scrub, and the full-screen viewer
  pages off video items (its full-area scrub used to eat every horizontal drag) while
  swipe-down-to-dismiss now works on video pages.

## [0.1.0-beta.24] — 2026-07-04

### Fixed
- **Runaway memory growth that killed call audio (iOS build 167 jetsam at 2.3 GB).** Crash logs
  off the phone showed a single core thread at ~79% CPU growing the app 202 MB → 3 GB in under
  two minutes: iroh's per-peer path actor spinning close → re-open-path → close against a
  FLAPPING peer (a relay whose key was bound by two endpoints — the daemon bug fixed in
  beta.23), allocating fresh QUIC state each lap until the system started killing audio daemons
  mid-call. Defense on the app side: the per-peer dial backoff is now flap-aware — a connection
  that dies within 30 s counts as a dial FAILURE (30 s → 10 min cooldown) instead of resetting
  the backoff, so a flapping peer costs one short-lived connection per cooldown instead of a
  continuous churn loop. (Connections that live ≥ 30 s clear the backoff as before.)
- **Call audio now recovers instead of going permanently silent (iOS).** The app had no
  handlers for audio interruptions, route changes, or the system's "media services were reset"
  (mediaserverd dying — e.g. under the memory pressure above). Once that happened, WebRTC's
  mic/playout units stayed dead for the rest of the call and the speaker toggle did nothing.
  CallManager now reconfigures + reactivates the session, reapplies the speaker route, and
  bounces WebRTC's audio unit on media-services-reset and interruption-end; the speaker button
  also tracks the actual output route instead of showing a stale toggle.

## [0.1.0-beta.23] — 2026-07-04

### Fixed
- **Standalone relay daemon (NAS/Docker) no longer flaps "Unreachable — retrying".** The daemon
  ran its media store as a SECOND iroh endpoint under the SAME key as the connection relay
  (`BlobServer::spawn` beside `RelayNode::spawn`) — the same-key second-endpoint bug that caused
  the beta.13 internet outage in the apps: the two endpoints fight over the node id's DERP
  home-relay registration, so inbound dials flap between reachable and dead. The daemon now
  serves the blob mailbox on the relay's OWN endpoint (one node, two ALPNs — the same
  `enable_relay` path the in-app relays have used since beta.13). The opt-in S3 tunnel gets its
  own seed-derived identity for the same reason (its printed `volunteer_node_id` changes once).
  Relay identity, saved link, mailbox contents, and the HTTP media interface are all unchanged —
  update the container and the same relay id just becomes reliably dialable.

## [0.1.0-beta.22] — 2026-07-04

### Fixed
- **Adopted external relays (NAS / Docker daemon) now actually reach circle members (iOS/macOS +
  desktop).** Adding a relay announced it to the circle exactly ONCE, at adopt time; the periodic
  re-announce only ever covered the relay the device itself hosts. A member who was unreachable at
  that one moment never learned the external relay — "I shared my NAS relay with the circle but my
  friend doesn't see it." The periodic re-announce now covers EVERY active relay known for each
  circle (adopted external + all-circles default + self-hosted), over nearby, direct, and mesh
  paths — parity with Android, which already re-announced all circle relays per hello. Receivers
  were already idempotent (only a genuinely new relay triggers the backfill).

## [0.1.0-beta.21] — 2026-07-04

Stability wave: the add-friend handshake and re-adding a previously-removed friend now work
reliably over the internet, on every platform. **Update all of your own linked devices** — the
removal-record fix converges fleet-wide once each device runs this build.

### Fixed
- **Re-adding a removed friend finally sticks (all platforms).** Removal records synced between
  your own devices were grow-only and permanent: every self-sync pass re-applied the severance,
  so a friend you had once removed — then deliberately re-added via a new invite or approval —
  was silently removed again seconds later, their handshakes dropped and their posts hidden.
  This compounded with each release that made "removal sticks" stricter (iOS beta.10, Android
  beta.20) until whole friendships went mute. Removal records are now last-writer-wins per
  entry (`1` = removed, `0` = deliberately re-added): every deliberate re-add path — approving
  a request, scanning an invite, adding back to a circle — clears the tombstone locally AND
  publishes the clear so sibling devices stop re-severing. Desktop also gained the
  removed-member handshake guard (parity with iOS/Android).
- **Reply-path bootstrap now works on relay-hosting devices (core).** The beta.17 fix (learn a
  dialable device id from any direct hello) never worked on a device that hosts an in-process
  relay: the relay's inbound path zeroed the authenticated sender id before delivering bare
  payloads to the app. Since most devices host a relay, a fresh internet invite often left the
  initiator un-dialable by the invitee — "connected but mute". The sender id now survives the
  relay-hosting path; core tests assert it.
- **iOS/macOS: a freshly-approved friend is dialable immediately.** The 10s dial-target cache
  (beta.18) wasn't invalidated when you approved a connection request or when a handshake added
  a member — the very next sync tick could skip the brand-new friend. The cache now clears on
  every contact/membership change.
- **Android call screen: the share-screen and hang-up buttons are back.** All seven in-call
  controls sat in a single row wider than the screen, silently pushing the last buttons off the
  right edge once the speakerphone toggle landed (beta.20). The controls now match iOS: two
  rows — media toggles (mic / speaker / camera / flip-when-camera-on) above, call actions
  (share screen / add people / hang up) below.

## [0.1.0-beta.20] — 2026-07-04

### Fixed
- **Removing someone from a circle sticks (Android).** A removed member kept reappearing: they
  don't know they're gone and keep broadcasting Hellos, and `handleHello`'s "already a contact"
  branch silently re-added their bundle to the very circle you removed them from. It now honors
  the removal tombstone (parity with iOS); a deliberate re-add still un-bans them.

### Added
- **Android call screen: speakerphone toggle** (loudspeaker ⇄ earpiece via AudioManager, default
  on for video calls; a Bluetooth/wired headset still overrides) and the **add-people button is
  always visible** (dimmed when there's no one left to add) so the control row is stable.
- **Docker Compose for the relay** (`relay/docker/`) — run `haven-relay` on a NAS or home server
  in a container: pulls the static musl binary (amd64/arm64/armv7), persists identity + the sealed
  mailbox to a volume, exposes the `:8674` media interface.

## [0.1.0-beta.19] — 2026-07-04

Launch-polish wave alongside the 1.0.0 App Review submissions (iOS build 166, macOS build 167).

### Added
- **Deep-linked invites on Android + desktop.** Android registered `haven://` but dropped the
  link (ACTION_VIEW unhandled) — it now routes to the Connect screen and connects immediately,
  and a new intent filter offers "Open with Haven" for the invite web link. Windows/Linux
  desktop registers `haven://` at install time (Tauri deep-link) → connect-by-link + focus.

### Fixed
- **Story captions render identically on iOS, Android, and desktop.** Android photos baked the
  caption into pixels with an empty body (the author's position/typography never traveled) and
  used mismatched color/font index tables; desktop neither encoded nor decoded (raw control-char
  text). All platforms now speak the same normalized wire format and match fonts, colors,
  positions, and effect shadows.
- **macOS UI polish**: circular glass icon buttons replace the barely-visible rounded-rect
  chrome; sheets extend the brand gradient edge-to-edge instead of showing gray bands.

### Changed
- **macOS `.dmg` retired** — the Mac app ships on the App Store; all past release dmg assets
  removed and the CI leg deleted.

## [0.1.0-beta.18] — 2026-07-03

### Fixed
- **UI smoothness: the engine no longer runs on the main thread (iOS/macOS).** A main-thread audit
  found the heaviest engine work executing on the main actor: `exportState()` + the atomic state
  write after every post/ingest burst (100-500ms freezes), per-envelope `receive()` crypto during
  mailbox drains and event bursts, the full-feed `feed()` decode + O(posts) filter on every 20s
  tick, N×`deviceNodeIdsFor` FFI calls per sync fan-out, and an O(items×media) disk scan per
  sweep. All now run off-main via Swift structured concurrency: state persistence is serialized
  through an actor (ordered, coalesced), envelope batches ingest on a background task with one
  main-actor apply, the feed rebuild is detached with a stale-result generation guard, dial
  targets are cached 10s (invalidated by fresh rosters/hints), and the media scan is capped to
  once per 2s. Android already ingested off-main (Dispatchers.IO); desktop is Tokio-async.

## [0.1.0-beta.17] — 2026-07-03

### Fixed
- **New internet friends can now talk back ("we're connected but his DMs and profile never
  arrive").** Invite-link dial hints only bootstrap the direction that scanned the link: the
  invitee holds NO dialable id for the initiator, so their hello-back (which carries their
  name/profile), DMs, and posts depended on roster propagation that itself needs a working route —
  a timing lottery. The transport has always AUTHENTICATED each connection's remote endpoint id;
  it's now surfaced through the inbound callback (`InboundListener.on_inbound(from_hex, payload)`),
  and a hello received over a direct connection records the sender's device id as a dial hint for
  their account on all platforms. One successful delivery in either direction now bootstraps the
  reply path instantly; the signed device roster still supersedes hints.

## [0.1.0-beta.16] — 2026-07-03

### Fixed
- **DMs finally land in the relay mailbox ("the push showed her message but the app never
  did").** The relay store's path sanitizer rejected any key component containing `:` — and every
  DM circle id is `dm:<a>-<b>`, so no relay could EVER store a DM envelope: an offline recipient
  got the push banner (which travels via the blind worker) but the message itself had no
  store-and-forward path at all. Disk names are now escaped (`:`→`%3A`, Windows-safe) while keys
  keep their colons on the wire; existing stores are unaffected. Verified live: the first-ever DM
  mailboxes appeared on the relay within minutes of deploying, with history backfilled. Also fixed
  a trailing-slash LIST prefix failing the same sanitizer.

## [0.1.0-beta.15] — 2026-07-03

### Fixed
- **Haven no longer hijacks your music.** Post songs play through the SYSTEM-side application
  music player, which (a) keeps playing even when Haven isn't on screen and (b) steals playback
  focus from the user's own Apple Music session the moment it starts. A background LAUNCH (bg
  fetch / silent push after the app was terminated) builds the feed with no scenePhase change ever
  firing, so the existing "don't auto-play while backgrounded" flag stayed false — the top post's
  song could start playing on the nightstand at 3am, and background refreshes could repeatedly
  yank playback focus from CarPlay (music "self-pausing" mid-drive). Every playback-issuing path
  in `MusicPlayback` (play/resume/unduck, iOS + macOS) is now hard-gated on the app actually being
  frontmost, and the backgrounded flag initializes from the real application state.

## [0.1.0-beta.14] — 2026-07-03

### Fixed
- **Call accept works cross-NAT ("it rang her but she couldn't accept").** Call signaling
  (invite/accept/hangup/SDP/ICE) was DIRECT-only: the push notification rings the callee, but her
  ACCEPT needed a working direct dial back to the caller, with no fallback. Call frames now also
  hop LIVE through up to 3 adopted circle relays as a frame-9 forward (the relay host unwraps the
  inner frame and sends it onward over its own connections). Android and desktop additionally
  learned to process + forward frame 9 (previously iOS/macOS-only, so a phone- or desktop-hosted
  relay couldn't forward at all). Duplicate-tolerant handlers + msgId dedup guard loops.

## [0.1.0-beta.13] — 2026-07-03

THE internet-reliability fix. Every relay-hosting device was unreachable over pure-relay
(cross-NAT) paths — proven by dialing the Mac relay: a direct-addressed dial completed in ~5ms
while the identical relay-path dial timed out at 30s, every time.

### Fixed
- **Relay mesh sync no longer knocks its own node offline.** `sync_pull_from` /
  `relay_sync_from` (the ~20s mesh anti-entropy tick) built its client with
  `BlobClient::connect(self.secret, …)` — binding a FRESH iroh endpoint under the node's OWN id.
  Each tick that ephemeral clone (a) **stole the node's DERP relay registration** (the home-relay
  flapped true→false every cycle, ~2,000 times in one session log), (b) **refused every inbound
  handshake** while it lived (its ALPN list is empty), and (c) died ungracefully after dialing —
  usually a stale, undialable relay entry, burning a 30s timeout. Net effect: inbound relay-path
  connections to any relay-hosting device were a lottery that almost always lost — friends across
  the internet could not fetch posts, media, or call invites from a hosted relay. Mesh sync now
  reuses the node's long-lived endpoint (`BlobClient::over_endpoint`); `BlobClient::close()`
  learned endpoint ownership so a borrowed shared endpoint is never shut down. Verified: relay-path
  blob LIST against the Mac app went from 100% 30s-timeout to ~190ms, zero registration flaps.
- **Per-peer dial backoff at the transport chokepoint.** The 20s sync loop re-dialed every
  unreachable id (friends' pre-multidevice account ids — undialable by design — plus offline
  devices) forever, keeping ~10 doomed handshakes permanently in flight and spamming
  `MultipathNotNegotiated` path-close warnings (~3,300 log lines / 30s). Failed dials now back off
  30s → doubling → 10min cap, reset on success.
- **Standalone `haven-relay` daemon negotiates QUIC multipath** (parity with the in-app node) — a
  multipath-enabled client dialing a non-multipath relay died with `MultipathNotNegotiated` on
  cross-network paths.

### Added
- `haven-net examples/diag.rs` — transport diagnostic (home relay, n0 DNS publish check, timed
  blob dial by node id, `DIAG_DIRECT=ip:port` direct-address bisection) — the tool that isolated
  the ephemeral-endpoint bug.

## [0.1.0-beta.12] — 2026-07-03

Device-id reachability wave: every send site now dials friends by their DEVICE node ids, closing
the gaps that made calls, media, and internet delivery unreliable after the device-seed transport
flip (an account id no longer resolves to any node, so an unexpanded send silently reached nobody).

### Fixed
- **Android call signaling reaches the caller again.** `sendFrame` (which `sendCallFrame` and the
  media request/chunk paths ride) sent directly to the given hex with no account→device-id
  expansion — so a call ACCEPT/ICE/hangup addressed to the caller's *account* id was dropped at the
  iroh layer, even on the same LAN (iPhone rang Android, but Android's accept never came back).
  `sendFrame` now expands to the contact's authorized device ids at the transport edge, exactly
  like iOS `sendIroh` (identity for already-expanded/device-id inputs, so `dialTargets` callers
  stay correct).
- **Desktop dials device ids everywhere.** `send_frame` (posts, DMs, hellos, relay announces, call
  frames, media) gained the same transport-edge expansion; `authorize_membership` now authorizes
  circle members by their device ids too (a friend's device-seed phone was "forbidden" at a
  desktop-hosted relay).

### Changed
- **Desktop moved to the device-seed transport.** The Tauri app bound its iroh node to the ACCOUNT
  master seed (identity == transport address, the pre-flip design). It now mints/binds a per-device
  seed (`use_device_identity` + `register_device`, parity with iOS/Android), announces its signed
  device roster (frame 27) to contacts + circle relays every greet cycle, ingests contacts' rosters
  (re-authorizing its hosted relay), and dials relays over the **warm** long-lived endpoint instead
  of a cold per-fetch endpoint (the cross-NAT 30s-timeout class). The cold fallback and self-dial
  guards now use device ids (never the account id).

### Added
- **Invite links carry device-id dial hints (`?d=`).** The roster-bootstrap deadlock: a friend can
  only reach you after holding your signed device roster, but the roster itself travels over a path
  that needs a dialable id. Invite QR/links now embed the inviter's device node id(s) as a query
  placed *before* the `#` fragment (old parsers read only the fragment, so links stay compatible).
  The scanner stores the hints and dials them at every transport edge until the real signed roster
  arrives and supersedes them. Implemented on iOS/macOS (`InviteHints.swift`), Android
  (`InviteHints.kt`), and desktop.

## [0.1.0-beta.11] — 2026-07-02

Media-transport + LAN wave: direct local connections restored, large videos play on low-heap
Android, media stops re-uploading, and the relay gains a plain-HTTP interface.

### Added
- **Direct LAN connections restored.** The iroh transport had been forced *relay-only*
  (`clear_ip_transports` + a relay-pinning path selector) to dodge a cross-NAT datagram-drop — but
  that routed *every* connection through the n0 DERP cloud, so two devices on the same wifi never
  talked directly and Android↔iOS had no local path at all (Apple's Multipeer LAN mesh doesn't
  bridge to Android's Nearby Connections). Reverted to stock iroh (IP transport on, lowest-RTT path
  selection): same-subnet peers, including Android↔iOS, now connect **directly over the LAN**
  (verified: a direct `Ip(...)` path forms). Media rides the relay-HTTP/S3 transports now, so
  cross-NAT reliability no longer needs direct paths suppressed. (Note: a peer behind macOS firewall
  *stealth mode* stays on the relay path until it's allowed / stealth is off.)

### Fixed
- **Large videos play on low-heap Android.** A 250–650 MB video sealed to the circle couldn't be
  decrypted on a phone whose managed (ART) heap is capped ~512 MB — the whole plaintext came back as
  a `ByteArray` and OOM'd. Decryption now runs in **native (off-heap) memory** via a file-based FFI
  (`open_circle_media_file`) and writes the plaintext to a file the player streams from; bounded by
  physical RAM, not the heap cap. Verified playing at 1080p.
- **Squished video playback.** The player's `TextureView` stretched clips to its bounds; it now
  applies an aspect-fit transform so a 16:9 video is letterboxed instead of distorted.

### Added (relay HTTP)
- **Relay HTTP media interface — the default cross-NAT media transport.** The in-app relay host
  (and the standalone `haven-relay` daemon) now serves its blob store over ordinary HTTP/1.1
  (`core/haven-net/src/httprelay.rs`), alongside the iroh blob ALPN. Because plain HTTP traverses
  any NAT the moment the host is reachable, this is what makes cross-NAT media (videos, large
  photos) actually land — the iroh blob ALPN drops its datagrams over a pure-relay cross-NAT path
  (noq/iroh fork bug). Blobs are E2E-sealed before they hit the wire, so the interface carries only
  ciphertext; it's **bearer-token gated** (one token per relay, generated once and persisted), and
  the token is distributed to circle members ONLY inside the *sealed* frame-19 relay announce.
  `self/…` self-sync slots are never served over HTTP (they stay on the identity-verified iroh
  path). The host advertises its reachable URLs (LAN IPv4s + an optional operator-set public URL
  for port-forward / reverse-proxy / tunnel setups) in the announce; members fetch + upload media
  over HTTP first and fall back to the iroh blob dial only when no HTTP URL is reachable.
  `haven-relay` flags: `--http <bind>` (default `0.0.0.0:8674`), `--http-url <url>`, `--no-http`.
- **S3/HTTP bucket is now an opt-in BYO option, not the default.** A user-configured S3 bucket is
  still supported and still tried before the iroh blob dial, but the relay's own HTTP interface is
  the zero-config default so most users never touch S3.

### Fixed
- **Stop re-uploading media a relay already has.** The periodic (~2 min) media backfill re-enqueued
  every blob a device holds and, on Apple, only deduped via a live `has()`/`head()` network round-trip
  — which fails over a flaky transport and triggered a full re-upload every cycle; Android had no
  dedup at all and re-`put` every blob unconditionally. Now a **persistent per-(relay, ref) ledger**
  (`MediaBackupLedger` on Apple, a prefs-backed set on Android) records confirmed uploads. Since media
  keys are content-addressed (`haven/media/<ref>`) a blob never changes, so a confirmed upload is
  permanent — `backup()`/`uploadMedia()` now skip a blob for a relay it's already on, *before* reading
  and re-sealing the file. Cleared for a relay only when it's erased (so a wiped+re-added relay
  re-mirrors). This is "why does my phone constantly send media the relay already has."
- **Nearby mesh now actually starts + is visible (Android).** Nearby is default-on but its runtime
  permissions were only requested when the user toggled the (already-on) switch, so they were never
  granted and the mesh never ran. Request them once on launch; the connection chip now shows `· Nearby`
  when peers connect, a live "Syncing N" indicator during transfers, and a tappable detail with the
  active transports + honest nearby state. (Nearby bridges Android↔Android only — iPhone/Mac use
  Apple's incompatible nearby system, so cross-platform sync rides the relay.)
- **Android launch crash (OOM) on a large synced video.** Once cross-NAT sync started delivering
  big videos, the feed's `MediaImage` thumbnail read the *entire* decrypted file into a `ByteArray`
  for **every** media ref — including videos — so a ~423 MB video blew the Nokia's ~512 MB heap the
  instant the feed rendered, crashing the app on launch. Fixed: `MediaImage` now decodes IMAGES
  downsampled and renders a VIDEO poster frame via `MediaMetadataRetriever` (never decoding a video
  as a bitmap), and `LocalMedia` skips any media too large to decrypt in RAM on this device
  (`maxInMemoryBytes` guard) rather than OOM-crashing — it still lives sealed on disk + on the relay
  and plays on a higher-memory device.
- **Cross-NAT media sync (videos) now lands.** The iroh **blob** ALPN (`haven/blob/1`) drops its
  outbound datagrams over a pure-relay cross-NAT path (noq/iroh 1.0 fork bug, proven by two-sided
  connection traces) — so posts synced but videos/large photos timed out forever. Media upload +
  fetch now try the relay's **HTTP interface first**, then a configured S3 bucket, and the iroh blob
  dial last (as an opportunistic fast-path / the only path when nothing else is configured), on all
  platforms. Apple also stops gating the bucket leg on "no relays configured", and Apple + desktop
  skip un-dialable `s3:` pseudo relay entries in the dial loops. A reachable HTTP relay that answers
  404 for a key is treated as a real MISS (the iroh path serves the same store), so we don't waste a
  ~30 s doomed dial on it. See `docs/BYO-STORAGE.md` → "Media transport order".

## [2026-06-30]

Multi-device and Messages wave (iOS/iPadOS, macOS, Android, and desktop, all sharing the Rust core).

### Fixed
- **Own-device sync now converges.** The epoch group-keying overhaul left each device minting a
  *random* epoch key per circle, so a user's own devices (iPhone/iPad/Mac) could never open each
  other's events — posts and DMs never synced across devices. Fixed with **own-device epoch-key
  convergence**: when a device receives a key commit it authored itself, both devices deterministically
  adopt the numerically-larger epoch key + circle secret, so buffered events drain and future re-seals
  use the agreed key (`core/haven-ffi/src/lib.rs` `receive_key_commit`). Consistent across iOS/macOS,
  Android (shared `.so`), and desktop (links the crate directly).
- **DM-delete no longer restores old messages.** Deleting a conversation records a local "cleared
  before" **watermark** so re-starting the DM doesn't surface previously-deleted messages that a peer
  (or your other device) still holds. True network deletion is impossible in P2P — the watermark is a
  local clear, documented as such.
- **Missing media settles.** A **media-request throttle** stops absent media from being re-requested
  forever; the per-contact history re-send (the actual flood) is throttled to an occasional cadence.

### Added
- **Per-device transport identity.** Each client instance takes its own per-device transport/relay id
  (so any number of a user's devices can run under one account without colliding on iroh discovery),
  while the account seed stays the identity — the trust anchor and roster signer — never a transport
  address.
- **Messages: recency sorting + conversation pinning.** Conversations sort by most-recent activity;
  pin up to 6 (iMessage-style), with drag-to-rearrange on iOS/macOS. Pins **self-sync across your
  devices** via the account-state CRDT.
- **Group DMs: per-message metadata.** Each incoming message shows the sender's display name, a
  timestamp, and a delivery checkmark.

### Changed
- **Scroll / perf pass.** Image and video-poster decoding moved off the main thread and hot-path
  logging removed from scroll, for smoother feed and message-list scrolling.
- **Android + desktop parity.** The DM delete-watermark, group-DM sender/timestamp/checkmark rows,
  and pinned + recency-sorted messages were ported to the native Android client and the Tauri desktop
  client, alongside the shared own-device sync fix.

### Docs
- Swept README, `docs/ARCHITECTURE.md`, `docs/MULTI-DEVICE.md`, `docs/GROUP-KEYING.md`,
  `docs/ROADMAP.md`, `docs/ANDROID-PARITY.md`, `docs/MEDIA-AND-MUSIC.md`, and `docs/DECISIONS.md` to
  match current reality: macOS ships from the **native `HavenMac`** target (Mac Catalyst dropped
  2026-06-23), group keying (epoch sender-keys) + self-sync are shipped, own-device sync converges,
  and Android now has media chunks, WebRTC calls, notifications, nearby, and the DM parity wave.
