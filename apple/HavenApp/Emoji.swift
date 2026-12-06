import SwiftUI
import CoreText

/// Remembers which emoji you react with most, so your favorites are offered first.
@MainActor
final class EmojiStore: ObservableObject {
    static let shared = EmojiStore()
    @Published private(set) var counts: [String: Int]
    private let key = "haven.emojiCounts"

    private init() {
        counts = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
    }

    /// Factory-reset this store — clear recent-emoji counts (in-memory + persisted).
    func wipe() { counts = [:]; UserDefaults.standard.removeObject(forKey: key) }

    func record(_ e: String) {
        counts[e, default: 0] += 1
        UserDefaults.standard.set(counts, forKey: key)
    }

    /// Most-used first, topped up with sensible defaults so it's never empty.
    func frequent(_ n: Int = 6) -> [String] {
        var result = counts.sorted { $0.value > $1.value }.map(\.key)
        for d in ["❤️", "😂", "🎉", "👍", "🔥", "🥹", "😮", "😢", "🙏", "💯"] where !result.contains(d) {
            result.append(d)
        }
        return Array(result.prefix(n))
    }
}

/// Every emoji Unicode defines, from the generated `EmojiData`, minus any this OS cannot draw yet.
enum EmojiCatalog {
    /// One pickable emoji: its base glyph, search name, and skin-tone / gender variants.
    struct Item: Identifiable {
        let glyph: String
        let name: String
        let variants: [String]
        var id: String { glyph }
    }

    /// Emoji versions up to this are drawn by every OS Haven supports (iOS 17.4 / macOS 14.4 =
    /// Emoji 15.1). Newer ones are probed against the font so a fresh Unicode release never shows
    /// as an empty box on an older device.
    private static let alwaysDrawable = 15.1

    static let groups: [(name: String, items: [Item])] = EmojiData.groups.compactMap { g in
        let items: [Item] = g.entries.compactMap { f in
            guard f.count >= 3, canDraw(f[0], version: Double(f[2]) ?? 0) else { return nil }
            return Item(glyph: f[0], name: f[1], variants: f.dropFirst(3).filter { canDraw($0, version: Double(f[2]) ?? 0) })
        }
        return items.isEmpty ? nil : (g.name, items)
    }

    static func search(_ q: String) -> [Item] {
        let needle = q.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return [] }
        return groups.flatMap(\.items).filter { $0.name.contains(needle) || $0.glyph == needle }
    }

    private static func canDraw(_ s: String, version: Double) -> Bool {
        version <= alwaysDrawable || EmojiDrawProbe.canDraw(s)
    }
}

/// Asks CoreText whether Apple Color Emoji has ONE glyph for the whole sequence (an unsupported
/// ZWJ sequence falls apart into several, an unsupported scalar has no glyph at all).
enum EmojiDrawProbe {
    private static let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)

    static func canDraw(_ s: String) -> Bool {
        let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attr)
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        guard runs.count == 1, let run = runs.first, CTRunGetGlyphCount(run) == 1 else { return false }
        var g: CGGlyph = 0
        CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &g)
        return g != 0
    }
}

/// Reaction picker: your most-used first, search by name, then the full Unicode set. Long-press
/// (right-click on Mac) an emoji that has skin-tone or gender variants to pick one.
struct ReactionPicker: View {
    var onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = EmojiStore.shared
    @State private var query = ""

    private let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 8)

    var body: some View {
        #if os(macOS)
        // The Mac sheet scaffold instead of a NavigationStack toolbar — its Done button landed on a
        // gray system band above the grid. The scaffold's glass close circle (and Esc) dismisses.
        HavenMacSheet("React") { content }
        .havenPausesPostAudio()
        #else
        NavigationStack {
            ScrollView { content.padding() }
            .navigationTitle("React")
            .havenInlineNavTitle()
            .toolbar { ToolbarItem(placement: .havenConfirmTrailing) { Button("Done") { dismiss() }.havenToolbarPill() } }
        }
        .presentationDetents([.medium, .large])
        .havenPausesPostAudio()
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Search emoji", text: $query)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityIdentifier("reaction.search")
            grid
        }
    }

    private var grid: some View {
        LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                section("Frequently used", store.frequent(16).map { EmojiCatalog.Item(glyph: $0, name: "", variants: []) })
                ForEach(EmojiCatalog.groups, id: \.name) { g in
                    section(g.name, g.items)
                }
            } else {
                let hits = EmojiCatalog.search(query)
                if hits.isEmpty {
                    Text("No emoji match “\(query)”").font(.callout).foregroundStyle(.secondary)
                } else {
                    section("Results", hits)
                }
            }
        }
    }

    private func pick(_ e: String) {
        store.record(e)
        onPick(e)
        dismiss()
    }

    private func section(_ title: String, _ items: [EmojiCatalog.Item]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(items) { item in
                    Button { pick(item.glyph) } label: { Text(item.glyph).font(.system(size: 30)) }
                        .accessibilityIdentifier("reaction.\(item.glyph)")
                        .accessibilityLabel(item.name.isEmpty ? item.glyph : item.name)
                        // The glyph IS the button — without a style macOS bezels every emoji.
                        .buttonStyle(PressableStyle())
                        .contextMenu {
                            ForEach(item.variants, id: \.self) { v in
                                Button(v) { pick(v) }
                            }
                        }
                }
            }
        }
    }
}
