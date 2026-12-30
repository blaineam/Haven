//
//  PaywallContent.swift
//  Haven
//
//  What Haven's paywall shows. Buying stays in the app's own store.
//

import SwiftUI
import MillerSuite

extension SuiteShowcaseStyle {
    static let haven = SuiteShowcaseStyle(
        light: SuiteTheme(background: ["#FFFFFF", "#FBF3FF"], surface: "#F8F0FD", surfaceStroke: "#E2D3EB", accent: ["#7C3AED", "#D0217F"],
                                  textPrimary: "#1F0C0D", textSecondary: "#6B5876", titleDesign: .standard),
        dark: SuiteTheme(background: ["#0B0412", "#1B0A2E"], surface: "#23113A", surfaceStroke: "#46285F", accent: ["#7C3AED", "#D0217F"],
                                  textPrimary: "#FFFFFF", textSecondary: "#D5C3E6", titleDesign: .standard))
}

extension SuiteShowcaseContent {
    /// - Parameters:
    ///   - reason: what the person tried to use; anything but `.general` is said under the headline.
    ///   - thanks: takes the place of the "free for everyone" line, for example for someone who bought the app before it went free.
    ///   - freePick: only for an app that gives one pack away, and only until it is used.
    @MainActor static func haven(reason: PlusReason = .general, thanks: String? = nil, freePick: FreePick? = nil) -> SuiteShowcaseContent {
        func picture(_ name: String, from: CGFloat = 520) -> AnyViewBox { AnyViewBox(PaywallPicture(narrow: "Paywall-\(name)", wide: "Paywall-\(name)-wide", from: from)) }
        return SuiteShowcaseContent(
            appName: "Haven",
            headline: String(localized: "Say it your way,\nall of it"),
            subheadline: reason.paywallLine ?? String(localized: "Whole albums, long videos, bigger calls and every color."),
            hero: picture("hero"),
            sections: [
                .card(.init(title: String(localized: "Share the whole weekend"),
                            detail: String(localized: "More than 10 photos and videos in one post, in higher quality."),
                            artHeight: 220, art: picture("share-the-whole-weekend"))),
                .pair(.init(title: String(localized: "Let it run"), detail: String(localized: "Videos and voice notes longer than 3 minutes."), artHeight: 168, art: picture("let-it-run", from: 300)),
                      .init(title: String(localized: "Bring everyone"), detail: String(localized: "Calls with more than 3 people."), artHeight: 168, art: picture("bring-everyone", from: 300))),
                .card(.init(title: String(localized: "React like yourself"),
                            detail: String(localized: "GIFs, your own custom emoji and every emoji group."),
                            artHeight: 196, art: picture("react-like-yourself"))),
                .card(.init(title: String(localized: "Paint it your color"),
                            detail: String(localized: "More color themes, with an app icon to match."),
                            artHeight: 226, art: picture("paint-it-your-color"))),
            ],
            featured: ["haven.plus.yearly", "haven.plus.lifetime"],
            preselected: "haven.plus.yearly",
            bundlesTitle: String(localized: "Or unlock every app I make"),
            bundles: [
                .init(tier: .suite, title: String(localized: "Miller Suite"), detail: String(localized: "Haven and every utility."),
                      art: AnyViewBox(PaywallBundles.wall(.suite, own: "com.blaineam.kith", colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.059, green: 0.639, blue: 0.780)]))),
                .init(tier: .ultimate, title: String(localized: "Ultimate"), detail: String(localized: "Every app and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.ultimate, own: "com.blaineam.kith", colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.627, green: 0.169, blue: 0.878)]))),
            ],
            freeNote: thanks ?? String(localized: "Receiving is always free: every GIF, long video and color your friends send."),
            freePick: freePick,
            supportNote: String(localized: "Haven Plus is completely optional. Haven is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find Haven useful, it is appreciated, and the app keeps working either way."),
            termsURL: TermsPolicy.eulaURL,
            privacyURL: TermsPolicy.privacyPolicyURL)
    }
}

private extension PlusReason {
    /// Names the locked thing that opened the screen.
    var paywallLine: String? {
        switch self {
        case .general: return nil
        case .emoji: return String(localized: "Every emoji group is part of Haven Plus")
        case .mediaLength: return String(localized: "Videos and voice notes over 3 minutes are part of Haven Plus")
        case .theme: return String(localized: "More colors are part of Haven Plus")
        case .customEmoji: return String(localized: "Sending custom emoji is part of Haven Plus")
        case .gif: return String(localized: "Sending GIFs is part of Haven Plus")
        case .mediaCount: return String(localized: "Posts with more than 10 photos and videos are part of Haven Plus")
        case .quality: return String(localized: "Higher quality photos and videos are part of Haven Plus")
        case .callSize: return String(localized: "Calls with more than 3 people are part of Haven Plus")
        }
    }
}
