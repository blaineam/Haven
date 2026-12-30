import SwiftUI
import MillerSuite

/// Haven's plans screen by itself, with a store that sells nothing, to look at the pictures on it. Temporary, never merged.
@MainActor @Observable final class DemoStore: SuiteShowcaseStore {
    var offers: [SuiteShowcaseOffer] = []
    var busy = false
    var message: String?
    func load() async {
        offers = [.init(id: "haven.plus.yearly", name: "Yearly", displayPrice: "$5.99", price: 5.99, term: .yearly(trialDays: nil)),
                  .init(id: "haven.plus.lifetime", name: "Lifetime", displayPrice: "$14.99", price: 14.99, term: .once)]
    }
    func buy(_ id: String) async -> SuiteShowcaseOutcome { .cancelled }
    func restore() async {}
}
@main struct DemoApp: App {
    private let args = ProcessInfo.processInfo.arguments
    @State private var store = DemoStore()
    var body: some Scene {
        WindowGroup {
            SuiteShowcaseView(store: store, content: .haven(), style: .haven, focus: nil, onBought: { _ in })
                .environment(\.suiteShowcaseStill, args.contains("-still"))
                .preferredColorScheme(args.contains("-dark") ? .dark : args.contains("-light") ? .light : nil)
        }
    }
}
