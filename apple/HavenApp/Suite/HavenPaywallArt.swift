//
//  HavenPaywallArt.swift
//  Haven
//
//  The pictures on Haven's paywall cards. A card's picture can be any width (about 150 points in a pair on a small iPhone, over
//  900 on an iPad or a Mac), so each one is laid out at its real size. One flat drawing stretched to fill would lose its edges.
//  Emoji are text, so every device shows its own set. The paywall hides all of this from VoiceOver.
//

import SwiftUI
import MillerSuite

private func tone(_ hex: UInt32, _ opacity: Double = 1) -> Color { HavenPalette.color(hex).opacity(opacity) }

private func wash(_ colors: [UInt32]) -> LinearGradient {
    LinearGradient(colors: colors.map { tone($0) }, startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: Share the whole weekend

/// An album with the same margin on all four sides at any width.
struct HavenWeekendArt: View {
    var body: some View {
        GeometryReader { geo in
            grid(width: max(0, geo.size.width - 32), height: max(0, geo.size.height - 32), columns: geo.size.width < 520 ? 2 : 3)
                .padding(16)
        }
        .background(wash([0xF0E4FF, 0xFFDFEE]))
    }

    private func grid(width: CGFloat, height: CGFloat, columns: Int) -> some View {
        let gap: CGFloat = 8
        let lead: CGFloat = width * (columns == 2 ? 0.42 : 0.34)
        let cell: CGFloat = max(0, (width - lead - CGFloat(columns) * gap) / CGFloat(columns))
        let row: CGFloat = max(0, (height - gap) / 2)
        let top: [String] = columns == 2 ? ["cat", "bench"] : ["bench", "cat", "tree"]
        let bottom: [String] = columns == 2 ? ["tree", "span"] : ["stack", "dog", "span"]
        return HStack(spacing: gap) {
            tile("kayak", lead, height, focus: .bottom)
            VStack(spacing: gap) {
                HStack(spacing: gap) { ForEach(top, id: \.self) { tile($0, cell, row) } }
                HStack(spacing: gap) {
                    ForEach(bottom, id: \.self) { name in
                        tile(name, cell, row).overlay { if name == bottom.last { more } }
                    }
                }
            }
        }
    }

    private var more: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tone(0x1C0B33, 0.6))
            Text(verbatim: "+19").font(.system(size: 24, weight: .bold)).foregroundStyle(.white)
        }
    }

    private func tile(_ name: String, _ width: CGFloat, _ height: CGFloat, focus: Alignment = .center) -> some View {
        SuiteFill(Image("Paywall-photo-\(name)"), focus: focus)
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 6, y: 3)
    }
}

// MARK: Let it run

/// A long video, with its bar and both times in full.
struct HavenLongVideoArt: View {
    var body: some View {
        ZStack {
            SuiteFill(Image("Paywall-photo-stack"))
            LinearGradient(stops: [.init(color: tone(0x1B0A2E, 0), location: 0.35), .init(color: tone(0x1B0A2E, 0.82), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                Image(systemName: "play.fill").font(.system(size: 21)).foregroundStyle(tone(0xB21E8A)).offset(x: 2)
                    .frame(width: 48, height: 48).background(Circle().fill(.white.opacity(0.95)))
                    .shadow(color: .black.opacity(0.3), radius: 7, y: 3)
                Spacer(minLength: 0)
                bar.frame(height: 13)
                HStack {
                    Text(verbatim: "5:12")
                    Spacer(minLength: 8)
                    Text(verbatim: "8:42")
                }
                .font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(.white).lineLimit(1)
            }
            .padding(18)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private var bar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.35)).frame(height: 5)
                Capsule().fill(.white).frame(width: geo.size.width * 0.62, height: 5)
                Circle().fill(.white).frame(width: 13, height: 13).offset(x: geo.size.width * 0.62 - 6.5)
            }
            .frame(height: geo.size.height)
        }
    }
}

// MARK: Bring everyone

/// Five people with room around each of them.
struct HavenEveryoneArt: View {
    private static let names = ["maya", "theo", "me", "nina", "sam"]

    var body: some View {
        GeometryReader { geo in
            let size = Self.faceSize(geo.size), centers = Self.centers(geo.size)
            ForEach(0..<Self.names.count, id: \.self) { i in
                face(Self.names[i], size).position(centers[i])
            }
        }
        .background(wash([0x5B21B6, 0xC0268F, 0xF4617F]))
    }

    private static func inARow(_ s: CGSize) -> Bool { s.width > s.height * 1.7 }

    private static func faceSize(_ s: CGSize) -> CGFloat {
        inARow(s) ? min((s.width - 40 - 4 * 18) / 5, s.height * 0.46) : min(s.width, s.height) * 0.27
    }

    private static func centers(_ s: CGSize) -> [CGPoint] {
        let d = faceSize(s), x = s.width / 2, y = s.height / 2
        if inARow(s) {
            let step = d + min(30, (s.width - 40 - 5 * d) / 4)
            return (0..<5).map { CGPoint(x: x + CGFloat($0 - 2) * step, y: y) }
        }
        let dx = min(x - 20 - d / 2, s.height * 0.42), dy = y - 20 - d / 2
        return [CGPoint(x: x - dx, y: y - dy), CGPoint(x: x + dx, y: y - dy), CGPoint(x: x, y: y), CGPoint(x: x - dx, y: y + dy), CGPoint(x: x + dx, y: y + dy)]
    }

    private func face(_ name: String, _ size: CGFloat) -> some View {
        Image("Paywall-face-\(name)").resizable().scaledToFill()
            .frame(width: max(0, size - 4), height: max(0, size - 4)).clipShape(Circle())
            .padding(2).background(Circle().fill(.white))
            .shadow(color: tone(0x2A0845, 0.35), radius: 6, y: 3)
    }
}

// MARK: React like yourself

/// A GIF that moves, beside the device's own emoji.
struct HavenReactArt: View {
    private static let emoji = ["😍", "🤩", "🥹", "🫶", "🙌", "🍕", "🎧", "🚲", "🌿", "✨", "🎂", "🦉"]
    private static let margin: CGFloat = 20, gap: CGFloat = 18

    var body: some View {
        GeometryReader { geo in layout(geo.size) }
            .background(wash([0xFFE4F1, 0xE9DDFF]))
    }

    private func layout(_ s: CGSize) -> some View {
        let columns = s.width >= 620 ? 6 : 4, rows = Self.emoji.count / columns
        // The photo hangs at an angle, so it takes a little more room than its own side.
        let room: CGFloat = max(0, min(s.height - 2 * Self.margin, (s.width - 2 * Self.margin - Self.gap) * 0.48))
        let cell: CGFloat = max(1, min(columns == 6 ? 64 : 56, (s.width - 2 * Self.margin - Self.gap - room) / CGFloat(columns)))
        let line: CGFloat = max(1, min((s.height - 2 * Self.margin) / CGFloat(rows), cell * 1.18))
        let left: CGFloat = (s.width - room - Self.gap - cell * CGFloat(columns)) / 2
        let firstX: CGFloat = left + room + Self.gap + cell / 2
        let firstY: CGFloat = s.height / 2 - line * CGFloat(rows - 1) / 2
        return ZStack {
            photo(side: room / 1.07).position(x: left + room / 2, y: s.height / 2)
            ForEach(0..<Self.emoji.count, id: \.self) { i in
                Text(verbatim: Self.emoji[i]).font(.system(size: min(44, cell * 0.8) * 0.86)).fixedSize()
                    .position(x: firstX + CGFloat(i % columns) * cell, y: firstY + CGFloat(i / columns) * line)
            }
        }
    }

    private func photo(side: CGFloat) -> some View {
        HavenMovingPhoto(side: max(0, side - 10))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text(verbatim: "GIF").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 40, height: 21).background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.black.opacity(0.6)))
                    .padding(8)
            }
            .padding(5)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white))
            .shadow(color: .black.opacity(0.28), radius: 12, y: 6)
            .rotationEffect(.degrees(-4))
    }
}

/// The puppy: 36 frames on one sheet, 12 a second, going round without a seam. It moves only while it can be seen and shows its first
/// frame with Reduce Motion. No sound, no video player, so a call or music is never touched.
struct HavenMovingPhoto: View {
    private static let columns = 6, count = 36, fps = 12.0

    let side: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.suiteShowcaseStill) private var still
    @Environment(\.scenePhase) private var phase
    @State private var seen = true

    var body: some View {
        let resting = reduceMotion || still
        TimelineView(.animation(minimumInterval: 1 / Self.fps, paused: resting || !seen || phase == .background)) { t in
            frame(resting ? 0 : Int(t.date.timeIntervalSinceReferenceDate * Self.fps) % Self.count)
        }
        .background {
            GeometryReader { geo in
                Color.clear.onChange(of: Self.onScreen(geo), initial: true) { _, now in seen = now }
            }
        }
    }

    private static func onScreen(_ geo: GeometryProxy) -> Bool {
        guard let page = geo.bounds(of: .scrollView) else { return true }
        return page.intersects(CGRect(origin: .zero, size: geo.size))
    }

    private func frame(_ i: Int) -> some View {
        let sheet: CGFloat = side * CGFloat(Self.columns)
        return Image("Paywall-puppy").resizable().interpolation(.high)
            .frame(width: sheet, height: sheet)
            .offset(x: -side * CGFloat(i % Self.columns), y: -side * CGFloat(i / Self.columns))
            .frame(width: side, height: side, alignment: .topLeading)
            .scaleEffect(1.02)   // keeps the neighboring frames' edges out
            .clipped()
    }
}

// MARK: Paint it your color

/// Real chats in real color themes, each with its app icon.
struct HavenColorsArt: View {
    private static let themes = ["ocean", "grape", "rose"]
    private static let top: CGFloat = 24
    /// Clear space around the phones in their pictures, for the shadow.
    private static let pad: CGFloat = 44

    var body: some View {
        GeometryReader { geo in
            if geo.size.width < 520 { oneChat(geo.size) } else { threeChats(geo.size) }
        }
        .background(wash([0xECE6FF, 0xF9E3F4]))
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Phones: one chat in three colors, with the icons beside it and the same space left, between and right.
    private func oneChat(_ s: CGSize) -> some View {
        let phone: CGFloat = 211.2, icon: CGFloat = 62
        let gap: CGFloat = (s.width - phone - icon) / 3
        let step: CGFloat = (s.height - Self.top - 22 - icon - 20) / 2
        return ZStack(alignment: .topLeading) {
            Color.clear
            Image("Paywall-phone-mixed").resizable().frame(width: phone + 2 * Self.pad, height: Self.pad + 294)
                .offset(x: gap - Self.pad, y: Self.top - Self.pad)
            ForEach(0..<Self.themes.count, id: \.self) { i in
                VStack(spacing: 5) {
                    appIcon(Self.themes[i], icon)
                    Text(LocalizedStringKey(HavenPalette.resolve(Self.themes[i]).name))
                        .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tone(0x4A2A6B)).lineLimit(1).fixedSize()
                }
                .frame(width: icon).offset(x: 2 * gap + phone, y: Self.top + CGFloat(i) * step)
            }
        }
        .frame(width: s.width, height: s.height, alignment: .topLeading)
    }

    /// iPad and Mac: a chat in each color.
    private func threeChats(_ s: CGSize) -> some View {
        let scale: CGFloat = min(1, (s.width - 120) / 3 / 168)
        let phone: CGFloat = 168 * scale
        let gap: CGFloat = (s.width - 3 * phone) / 4
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(0..<Self.themes.count, id: \.self) { i in
                let x: CGFloat = gap + CGFloat(i) * (phone + gap)
                Image("Paywall-phone-\(Self.themes[i])").resizable()
                    .frame(width: (168 + 2 * Self.pad) * scale, height: (Self.pad + 360) * scale)
                    .offset(x: x - Self.pad * scale, y: Self.top + (i == 1 ? 0 : 12) - Self.pad * scale)
                appIcon(Self.themes[i], 52).offset(x: x + phone - 38, y: s.height - Self.top - 52)
            }
        }
        .frame(width: s.width, height: s.height, alignment: .topLeading)
    }

    private func appIcon(_ theme: String, _ size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
        return Image("Paywall-icon-\(theme)").resizable().frame(width: size, height: size).clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.35), lineWidth: 0.8))
            .shadow(color: tone(0x3B1466, 0.3), radius: 10, y: 6)
    }
}
