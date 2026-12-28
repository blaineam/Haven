import Intents
import UserNotifications

/// The Notification Service Extension. When the blind push relay wakes this device, the
/// real content is NOT in the visible payload — the relay only ever forwards the field `e`,
/// a base64 blob that was sealed (hybrid post-quantum) to *us* by the sender. iOS hands the
/// push to this extension first; we read our master seed from the shared Keychain, decrypt
/// `e` with `openSealedWithSeed`, and rewrite the alert so the banner shows the real sender
/// and message. The relay never sees plaintext, and decryption happens on-device even on the
/// lock screen.
///
/// The sealed plaintext is a small JSON object the SENDER built (see `PushBanner`):
/// `{ "t", "b", "bp", "c", "k", "e"? }`. `b` is the full preview; `bp` is a privacy-safe
/// kind-only line. This extension picks which to show from:
///   1. the user's iOS **Show Previews** setting, and
///   2. Haven's own notification-detail preference (App Group).
/// The sender always ships both — privacy is a *recipient* choice.
///
/// Everything is best-effort: if the seed is unavailable, the blob is missing/malformed, or
/// it wasn't sealed to us, we fall back to the generic banner the relay supplied. We never
/// fail the push.
final class NotificationService: UNNotificationServiceExtension {
    typealias Decoded = NotificationPayload

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?

    /// SIGPIPE ignored like the app (see HavenApp.init): the extension fetches over the same
    /// sockets, and an extension killed by SIGPIPE just shows nothing.
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        _ = Self.ignoreSIGPIPE
        self.contentHandler = contentHandler
        let best = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()
        self.bestAttempt = best

        guard let e = request.content.userInfo["e"] as? String,
              let sealed = Data(base64Encoded: e),
              let seed = SharedSeed.read(),
              // Authenticated open: rejects an alert that isn't validly SIGNED by its sender (audit
              // H2) — a forger who only knows our public key can no longer spoof a banner.
              let opened = openSignedNotificationWithSeed(seed: seed, blob: sealed),
              let parsed = NotificationPayloadCodec.decode(opened.data, lockedCircles: SharedLockedCircles.readState()) else {
            // Couldn't decrypt — keep the relay's generic banner (don't leak/guess content).
            if best.body.isEmpty { best.body = "New activity" }
            contentHandler(best)
            return
        }

        // The signature proves WHO sealed this, not that we know them: the signer must be a
        // non-blocked contact (and match any peer the payload claims), and the banner names them as
        // WE know them. Anyone else gets the generic banner, no tap route, no prefetch.
        let signer = SharedPushSenders.trustedSender(signerHex: opened.senderHex,
                                                     claimedPeerHex: parsed.claimedPeerHex,
                                                     directory: SharedPushSenders.read())
        // ...and, for a circle-bound push, a member of THAT circle (a contact can sign a banner that
        // names a circle they are not in). No membership mirror yet reads as "not a member".
        var sender = NotificationPayloadCodec.memberSender(parsed, sender: signer,
                                                           members: SharedCircleMembers.readState())
        // The core's replay guard: a byte-identical blob this device already showed is a replay (a relay
        // can re-deliver an old push) and a signed `ts` that is too old is stale. Either gets the quiet generic banner, no route, no prefetch, no queued envelope.
        if sender != nil, !PushGuardCore.judge(senderHex: opened.senderHex, blob: sealed, data: opened.data).mayShow {
            sender = nil
            best.sound = nil
            best.interruptionLevel = .passive
        }
        let decoded = NotificationPayloadCodec.authenticated(parsed, sender: sender)
        // Up to 2.4.4 (741) taking something back was announced. That can't be dropped here, but it need not sound.
        if decoded.kind == "unsend" {
            best.sound = nil
            best.interruptionLevel = .passive
        }

        // Push-inline sync: if the push carried the sealed event itself (`ev`), stash it for the
        // app to ingest on next launch — no mailbox round-trip. We can't open a circle event here
        // (needs the engine), so we queue the raw envelope — but only when it rode a push whose
        // signed banner came from a known contact, so a stranger cannot fill (and flush) the queue.
        // Anything dropped here still arrives through the mailbox.
        if sender != nil, let ev = request.content.userInfo["ev"] as? String,
           let env = Data(base64Encoded: ev), NotificationPayloadCodec.inlineEventAcceptable(env) {
            SharedInbox.append(env: env)
        }

        // Foreground fast-path hand-off: record the push's coordinates in the App Group so the
        // app's next foreground/push drain targets exactly this envelope + media even if our own
        // prefetch below is killed mid-flight. Reader (`SharedPushHints`) clears; we only append.
        if let cid = decoded.circleId, !cid.isEmpty, !decoded.redactedForLock {
            SharedPushHintWriter.append(c: cid, mk: decoded.mailboxKey,
                                        mr: decoded.mediaRefs, p: decoded.postId)
        }

        // Resolve how much detail THIS device is allowed to show. Async because iOS notification
        // settings are. Cap wait so we never miss the NSE deadline if the system stalls.
        Self.resolveDetail { detail in
            let shown = NotificationPayloadCodec.applyPrivacy(decoded, detail: detail)
            best.title = shown.title
            // Stock lines ("Sent a photo") arrive in the sender's language; say them in ours.
            best.body = detail == .full ? NotificationPayloadCodec.localizedPlaceholder(shown.body) : shown.body
            // Group notifications by conversation so a burst of DMs or reactions stacks sensibly
            // instead of flooding the lock screen as unrelated cards.
            if let thread = decoded.threadId, !thread.isEmpty {
                best.threadIdentifier = thread
            }
            // Tap → open the conversation / post (app routes via NotificationTapRouter).
            if let link = decoded.deepLink, !link.isEmpty {
                var info = best.userInfo
                info["havenDeepLink"] = link
                best.userInfo = info
            }
            // iOS 15+ ignores summaryArgument / summaryArgumentCount — threadIdentifier above
            // is what groups the stack. Kind labels stay available via SharedNotificationPrivacy.
            _ = decoded.kind
            // Push-before-content: the banner already names the sender — now fetch what it
            // announced (the sealed envelope by its exact mailbox key, plus thumb/poster media)
            // while we still hold the NSE's execution window, THEN deliver. The banner text is
            // final either way; `serviceExtensionTimeWillExpire` still delivers it on overrun.
            let hasInlineEvent = request.content.userInfo["ev"] != nil
            Self.prefetchThenDeliver(decoded, hasInlineEvent: hasInlineEvent) {
                // Communication notification: lets Siri announce the message and reply by voice
                // (AirPods, CarPlay). Only for plain DMs at full detail - see `communicationPlan`.
                var outgoing: UNNotificationContent = best
                if let plan = NotificationPayloadCodec.communicationPlan(decoded, detail: detail,
                                                                         groupName: Self.groupName(for: decoded)) {
                    outgoing = Self.communicationContent(best, plan: plan)
                }
                contentHandler(outgoing)
            }
        }
    }

    /// The thread's name when it is a group DM (more than one other member), from the destination mirror.
    private static func groupName(for p: NotificationPayload) -> String? {
        guard let cid = p.circleId, cid.hasPrefix("dm:"),
              let item = SharedDestinations.read().first(where: { $0.id == cid }),
              (item.memberCount ?? 1) > 1 else { return nil }
        return item.name
    }

    /// Donate the incoming message as an `INSendMessageIntent` interaction and fold the intent into the
    /// content (`updating(from:)`), which is what turns a banner into a communication notification:
    /// sender avatar, "reply" by voice, and Siri announcement. `conversationIdentifier` is the DM
    /// circle id - the same key `HavenIntents` and the CarPlay list use. Any failure returns the
    /// ordinary banner untouched.
    private static func communicationContent(_ content: UNNotificationContent,
                                             plan: NotificationPayloadCodec.CommunicationPlan) -> UNNotificationContent {
        let avatar: INImage? = SharedDestinations.read().first { $0.id == plan.conversationId }
            .flatMap { SharedDestinations.avatarURL($0.avatarFile) }
            .flatMap { try? Data(contentsOf: $0) }
            .map { INImage(imageData: $0) }
        let sender = INPerson(personHandle: INPersonHandle(value: plan.conversationId, type: .unknown),
                              nameComponents: nil, displayName: plan.senderName, image: avatar,
                              contactIdentifier: nil, customIdentifier: plan.conversationId)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText,
                                         content: plan.text,
                                         speakableGroupName: plan.groupName.map { INSpeakableString(spokenPhrase: $0) },
                                         conversationIdentifier: plan.conversationId, serviceName: "Haven",
                                         sender: sender, attachments: nil)
        if let avatar { intent.setImage(avatar, forParameterNamed: \.sender) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.groupIdentifier = plan.conversationId
        interaction.donate(completion: nil)
        return (try? content.updating(from: intent)) ?? content
    }

    /// Fetch what the push names, then show the banner. Bounded inside the ~30 s the extension gets
    /// (`PushFetchPlan`); always calls `deliver`, so content that never comes delays an alert but never
    /// loses it.
    private static func prefetchThenDeliver(_ decoded: Decoded, hasInlineEvent: Bool,
                                            deliver: @escaping () -> Void) {
        guard let plan = NotificationPayloadCodec.prefetchPlan(decoded, hasInlineEvent: hasInlineEvent) else {
            deliver()
            return
        }
        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await SharedPushPrefetch.run(circleId: plan.circleId, mailboxKey: plan.mailboxKey,
                                                 mediaRefs: plan.mediaRefs, skipEnvelope: plan.skipEnvelope)
                }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(PushFetchPlan.totalSeconds * 1_000_000_000)) }
                await group.next()      // whichever finishes first — fetch done, or budget spent
                group.cancelAll()
            }
            deliver()
        }
    }

    /// Combine Haven preference with iOS Show Previews. Conservative when uncertain.
    private static func resolveDetail(completion: @escaping (SharedNotificationPrivacy.Detail) -> Void) {
        let haven = SharedNotificationPrivacy.detail
        // Haven already wants minimal/private — no need to ask the system.
        if haven != .full {
            completion(haven)
            return
        }
        let center = UNUserNotificationCenter.current()
        // Semaphore with a short timeout: getNotificationSettings is async and the NSE budget
        // is tight. If the system doesn't answer in time, fall back to Haven's preference.
        let box = DetailBox()
        center.getNotificationSettings { settings in
            // Haven preference can only tighten, never loosen, past what the system allows (see
            // `NotificationPayloadCodec.detail` for the mapping). An NSE cannot reliably know lock
            // state, so "when unlocked" maps to the private body: name + kind, no message text.
            box.set(NotificationPayloadCodec.detail(haven: haven, systemPreviews: settings.showPreviewsSetting))
        }
        // Wait up to 1.5s for settings; otherwise use Haven preference alone.
        let detail = box.wait(timeout: 1.5) ?? haven
        completion(detail)
    }

    private final class DetailBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: SharedNotificationPrivacy.Detail?
        private let sem = DispatchSemaphore(value: 0)
        func set(_ d: SharedNotificationPrivacy.Detail) {
            lock.lock(); value = d; lock.unlock()
            sem.signal()
        }
        func wait(timeout: TimeInterval) -> SharedNotificationPrivacy.Detail? {
            _ = sem.wait(timeout: .now() + timeout)
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }



    override func serviceExtensionTimeWillExpire() {
        // Called just before the OS kills the extension — deliver our best effort.
        if let handler = contentHandler, let best = bestAttempt {
            handler(best)
        }
    }





}
