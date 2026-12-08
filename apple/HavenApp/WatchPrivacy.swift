import Foundation

#if os(iOS) || HAVEN_LOGIC_TESTS   // the Watch wire types (WatchShared/) are not in the Mac app
/// What the Apple Watch mirror (and the in-app local banner it echoes) may show. The Watch is a
/// glanceable surface like CarPlay and Siri, so it follows the same rules (`MessagingPrivacy`):
///   * a biometric-locked circle shows only "Locked": no preview, no messages, no media, and the
///     Watch cannot read, reply in, or react in it;
///   * the notification-privacy setting caps the content: `.full` shows text, `.privateDetail`
///     shows who and what kind ("Sent you a message"), `.minimal` shows "New activity" only.
/// Foundation-only so the rules are unit tested (HavenLogicTests).
enum WatchPrivacy {
    /// One row of the Watch's thread list.
    static func threadRow(id: String, title: String, isDM: Bool, latest: MessagingMessage?,
                          locked: Bool, unread: Bool, detail: SharedNotificationPrivacy.Detail) -> WatchThread {
        // A locked circle's NAME and last-activity time are part of what the lock hides.
        WatchThread(id: id, title: locked ? MessagingText.locked : title,
                    subtitle: MessagingPrivacy.preview(of: latest, locked: locked, unread: unread, detail: detail),
                    timestamp: locked ? 0 : (latest?.createdAt ?? 0), isDM: isDM, unread: 0)
    }

    /// Whether the Watch may open, reply in, or react in this thread.
    static func threadAccessible(locked: Bool) -> Bool { !locked }

    /// One message of an opened thread, cut down to what the privacy level allows.
    /// `message.body` is the display text (custom emoji already flattened); `message.author` the
    /// resolved display name.
    static func message(_ message: MessagingMessage, reactions: String, media: [WatchMedia], hasMedia: Bool,
                        isStory: Bool, detail: SharedNotificationPrivacy.Detail) -> WatchMessage {
        let author = message.isMe ? MessagingText.you : message.author
        switch detail {
        case .full:
            return WatchMessage(id: message.id, author: author, isMe: message.isMe,
                                body: message.unsent ? MessagingText.unsent : message.body,
                                timestamp: message.createdAt, hasMedia: hasMedia, reactions: reactions,
                                media: media, isStory: isStory)
        case .privateDetail:
            let body = message.unsent ? MessagingText.unsent
                : (message.isMe ? MessagingText.youSentAMessage : MessagingText.sentAMessage)
            return WatchMessage(id: message.id, author: author, isMe: message.isMe, body: body,
                                timestamp: message.createdAt, hasMedia: false, reactions: "",
                                media: [], isStory: isStory)
        case .minimal:
            return WatchMessage(id: message.id, author: "", isMe: message.isMe, body: MessagingText.newActivity,
                                timestamp: message.createdAt, hasMedia: false, reactions: "",
                                media: [], isStory: isStory)
        }
    }
}
#endif

/// The in-app local banner for a new item (also mirrored to the Watch on iOS).
enum LocalBannerPrivacy {
    /// Title + body for an in-app local banner about a new item (mirrored to the Watch).
    static func banner(name: String, isDM: Bool, isStory: Bool, body: String, locked: Bool,
                       detail: SharedNotificationPrivacy.Detail) -> (title: String, body: String) {
        if locked || detail == .minimal { return ("Haven", MessagingText.newActivity) }
        let title = isDM ? name : "\(name) in your circle"
        if isStory { return (title, "shared a story") }
        if body.isEmpty { return (title, "sent you media") }
        return (title, detail == .full ? body : MessagingText.sentAMessage)
    }
}
