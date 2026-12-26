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

    /// Most-used first, topped up with sensible defaults so it's never empty. A custom emoji is in it only for a
    /// circle it can be used in, and only once its picture is on this device; draw the result with `ReactionLabel`.
    func frequent(_ n: Int = 6, circleId: String?) -> [String] {
        FrequentEmoji.rank(counts, limit: n, canDraw: EmojiCatalog.canShow) { CustomEmojiStore.shared.hasPicture(name: $0, ref8: $1, circleId: circleId) }
    }

    /// The same list for a menu, whose rows are words: Unicode emoji only.
    func frequentForMenu(_ n: Int) -> [String] { FrequentEmoji.rank(counts, limit: n, canDraw: EmojiCatalog.canShow) { _, _ in false } }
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

    /// Every glyph in a group outside the free set (composer-side gate input only).
    static let lockedGlyphs: Set<String> = Set(groups.filter { !PlusTier.freeEmojiGroups.contains($0.name) }.flatMap { $0.items.map(\.glyph) })

    /// Whether this device can draw an emoji it was given (a friend's reaction, one you used on another system). Only
    /// code points from the blocks still being filled are asked about, one by one: everything older every supported
    /// system draws, and a sequence of known ones never shows the box (at worst it is drawn as its parts).
    static func canShow(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { u in
            let recent = (0x1FA70...0x1FAFF).contains(u.value) || (0x1F6D5...0x1F6DF).contains(u.value) || (0x1F900...0x1F9FF).contains(u.value)
            return !recent || EmojiDrawProbe.canDraw(String(u))
        }
    }

    /// `s` for a line of text: an emoji this device cannot draw is its name.
    static func words(_ s: String) -> String { canShow(s) ? s : (name(of: s) ?? "◌") }

    /// The name of an emoji, also of one this device cannot draw yet.
    static func name(of s: String) -> String? {
        for g in EmojiData.groups { for e in g.entries where e.count >= 3 && (e[0] == s || e.dropFirst(3).contains(s)) { return e[1] } }
        return nil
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
/// ZWJ sequence falls apart into several). An unsupported scalar still gets one glyph, the boxed
/// question mark, drawn by a fallback font or by the emoji font itself: both count as "cannot".
enum EmojiDrawProbe {
    private static let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: Bool] = [:]

    /// What draws a code point nothing is assigned to (one that never will be, one still free in the emoji block): the box.
    private static let missing = ["\u{1FFFE}", "\u{1FAFF}"].compactMap(glyph)

    static func canDraw(_ s: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let k = known[s] { return k }
        let g = glyph(s)
        let ok = g.map { g in g.font.contains("AppleColorEmoji") && !missing.contains { $0.font == g.font && $0.id == g.id } } ?? false
        known[s] = ok
        return ok
    }

    /// The font and glyph `s` is drawn with, when it is a single glyph.
    static func glyph(_ s: String) -> (font: String, id: CGGlyph)? {
        let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attr)
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        guard runs.count == 1, let run = runs.first, CTRunGetGlyphCount(run) == 1 else { return nil }
        var g: CGGlyph = 0
        CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &g)
        guard g != 0 else { return nil }
        let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String]
        return (used.map { CTFontCopyPostScriptName($0 as! CTFont) as String } ?? "", g)
    }
}

/// One cell of the picker's grid. Always the same size, whatever it holds: a custom emoji is its picture.
struct EmojiCell: View {
    static let side: CGFloat = 40
    let glyph: String
    var circleId: String?
    var body: some View {
        ReactionLabel(emoji: glyph, circleId: circleId, font: .system(size: 30), height: 32)
            .lineLimit(1).minimumScaleFactor(0.3)
            .frame(width: Self.side, height: Self.side)
    }
}

/// Reaction picker with three tabs: **Emoji** (every Unicode emoji, search, long-press variants),
/// **Custom** (this circle's emoji + relay packs, add your own) and **GIF** (My GIFs, ≤ 2 MB each).
struct ReactionPicker: View {
    /// The circle being reacted in — whose custom emoji the Custom tab lists. Defaults to the active circle.
    var circleId: String? = nil
    var onPick: (String) -> Void
    /// A chosen GIF's bytes. Nil hides the GIF tab (callers that can't send a GIF reaction).
    var onPickGif: ((Data) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = EmojiStore.shared
    @ObservedObject private var custom = CustomEmojiStore.shared
    @ObservedObject private var packs = RelayEmojiPacks.shared
    @ObservedObject private var plus = PlusStore.shared
    @State private var query = ""
    @State private var tab: Tab = .emoji
    @State private var showAdd = false

    enum Tab: String, CaseIterable { case emoji = "Emoji", custom = "Custom", gif = "GIF" }

    private let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 8)
    private var cid: String { circleId ?? FeedStore.shared.activeCircleId }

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

    private var tabs: [Tab] { onPickGif == nil ? [.emoji, .custom] : Tab.allCases }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $tab) {
                ForEach(tabs, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("reaction.tabs")
            switch tab {
            case .emoji:
                TextField("Search emoji", text: $query)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("reaction.search")
                    .havenPillField()
                grid
            case .custom: customTab
            case .gif: gifTab
            }
        }
        .plusPaywall()
        .task { RelayEmojiPacks.shared.refreshIfStale() }
        .sheet(isPresented: $showAdd) { AddEmojiSheet(circleId: cid).macSheetFrame() }
    }

    // MARK: Emoji

    private var grid: some View {
        LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                section("Frequently used", store.frequent(16, circleId: cid).map { EmojiCatalog.Item(glyph: $0, name: "", variants: []) })
                ForEach(EmojiCatalog.groups, id: \.name) { g in
                    if PlusTier.emojiGroupLocked(g.name, entitled: plus.entitled) { lockedSection(g.name, g.items.prefix(8)) }
                    else { section(g.name, g.items) }
                }
            } else {
                let all = EmojiCatalog.search(query)
                let lockedGlyphs = plus.entitled ? Set<String>() : EmojiCatalog.lockedGlyphs
                let hits = all.filter { !lockedGlyphs.contains($0.glyph) }
                let lockedCount = all.count - hits.count
                if hits.isEmpty {
                    Text("No emoji match “\(query)”").font(.callout).foregroundStyle(.secondary)
                } else {
                    section("Results", hits)
                }
                if lockedCount > 0 {
                    Button { plus.present(.emoji) } label: {
                        Label("\(lockedCount) more in Haven Plus", systemImage: "lock.fill").font(.callout)
                    }
                    .accessibilityIdentifier("reaction.searchLocked")
                }
            }
        }
    }

    private func pick(_ e: String) {
        store.record(e)
        onPick(e)
        dismiss()
    }

    /// A group outside the free set: a taste of it, dimmed, and one tap to the paywall. Never a dead end.
    private func lockedSection(_ title: String, _ items: ArraySlice<EmojiCatalog.Item>) -> some View {
        Button { plus.present(.emoji) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Label(LocalizedStringKey(title), systemImage: "lock.fill").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(items) { Text($0.glyph).font(.system(size: 30)).opacity(0.35) }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reaction.locked.\(title)")
    }

    private func section(_ title: String, _ items: [EmojiCatalog.Item]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringKey(title)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(items) { item in
                    Button { pick(item.glyph) } label: { EmojiCell(glyph: item.glyph, circleId: cid) }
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

    // MARK: Custom

    private var customTab: some View {
        let own = custom.circleSet(cid)
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("This circle").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    Button { if PlusStore.shared.allowCustomEmoji() { showAdd = true } } label: {
                        Image(systemName: "plus").font(.title2).frame(width: 40, height: 40)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(PressableStyle())
                    .accessibilityIdentifier("reaction.addEmoji")
                    .accessibilityLabel("Add emoji")
                    ForEach(own, id: \.name) { e in customCell(e) }
                }
                if own.isEmpty {
                    Text("Add an emoji and everyone in this circle can use it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(packs.packs.filter { $0.trusted && $0.verified && !$0.entries.isEmpty }) { p in
                VStack(alignment: .leading, spacing: 8) {
                    Text(p.relayName.isEmpty ? p.name : "\(p.name) · \(p.relayName)")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(p.entries, id: \.name) { e in customCell(e) }
                    }
                }
            }
            ForEach(packs.packs.filter { !$0.trusted && $0.verified }) { p in
                HStack {
                    Text("New pack “\(p.name)” from \(p.relayName)").font(.caption)
                    Spacer()
                    Button("Trust") { packs.trust(p.packId) }.buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
    }

    private func customCell(_ e: EmojiSetEntry) -> some View {
        let mine = e.packId == nil && e.author == FeedStore.shared.myAccountHex
        return Button { if PlusStore.shared.allowCustomEmoji() { pick(e.token) } } label: {
            CustomEmojiImage(source: custom.source(for: e, circleId: cid), height: 36)
                .frame(width: 40, height: 40)
        }
        .buttonStyle(PressableStyle())
        .accessibilityIdentifier("reaction.custom.\(e.name)")
        .accessibilityLabel(":\(e.name):")
        .contextMenu {
            Text(":\(e.name):")
            if mine { Button("Remove", role: .destructive) { FeedStore.shared.removeCustomEmoji(circleId: cid, name: e.name) } }
        }
    }

    // MARK: GIF

    @ViewBuilder private var gifTab: some View {
        MyGifsPicker(limit: EmojiLimits.reactionBytes) { _, data in
            guard PlusStore.shared.allowGif() else { return }
            onPickGif?(data)
            dismiss()
        }
        .frame(minHeight: 280)
    }
}
