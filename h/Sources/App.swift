import SwiftUI

@main struct HarnessApp: App { var body: some Scene { WindowGroup { Root() } } }

struct Root: View {
    @State private var token = ""
    @State private var note = ""
    @State private var picker = false
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Text(verbatim: "effective \(MotionStore.shared.effective)").font(.caption).accessibilityIdentifier("policy")
                Text(note).font(.caption2).accessibilityIdentifier("note")
                if !token.isEmpty {
                    Text("jumbo"); EmojiAwareText(text: token, circleId: "c", font: .body, emojiSize: 20)
                        .padding(8).background(Color.gray.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
                    Text("inline"); EmojiAwareText(text: "hello \(token) there", circleId: "c", font: .body, emojiSize: 20)
                        .padding(8).background(Color.gray.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
                    Text("chip"); ReactionLabel(emoji: token, circleId: "c", font: .title3, height: 26)
                    Text("late"); Late(token: token)
                }
            }.padding()
        }
        .task {
            let raw = makeGIF(frames: 10, size: 300)
            guard case .success(let p) = EmojiImagePrep.prepare(raw) else { note = "prepare failed"; return }
            let ref = MediaStore.shared.add(p.data)
            let r8 = EmojiToken.ref8(of: ref)!
            CustomEmojiStore.shared.setCircle("c", [EmojiSetEntry(name: "party", ref: ref, animated: p.animated, width: p.width, height: p.height, bytes: p.data.count, author: "a", token: ":party#\(r8):")])
            token = ":party#\(r8):"
            for i in 0..<40 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let c = AnimationCoordinator.shared.qaCounts
                note = "t\(i) playing \(c.playing) resting \(c.resting) animated \(p.animated)"
                print("QA", note)
            }
        }
    }
}
struct Late: View { // the bytes arrive after the row is on screen
    let token: String
    @State private var on = false
    var body: some View { Group { if on { ReactionLabel(emoji: token, circleId: "c", font: .title3, height: 40) } else { Text("…") } }
        .task { try? await Task.sleep(nanoseconds: 4_000_000_000); on = true } }
}
