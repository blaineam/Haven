import SwiftUI
import MillerSuite

/// Shows Haven Plus on its own, rarely, to someone who posts often and has bought nothing. The rule is the one the owner's other apps
/// use (SuiteOffer.swift, a copy): five published posts on three different days, three offers in all, weeks apart, a quiet week around
/// a review request, and never when the App Store cannot say whether this person paid. It is decided on this device only.
/// The one moment it may appear is a change of tab with nothing else on screen, never during a call or while typing.
@MainActor
enum PlansOffer {
    static let center = makeCenter()

    private static func makeCenter() -> SuiteOfferCenter {
        let center = SuiteOfferCenter(
            policy: SuiteOfferPolicy(appID: "com.blaineam.kith", rules: .utility),
            productIDs: PlusProduct.allCases.map(\.rawValue),
            isBusy: { CallManager.shared.inCall },
            ownership: {
                await PlusStore.shared.refresh()
                return await .check(alreadyPaid: PlusStore.shared.entitled)
            })
        center.isEnabled = !DemoEnv.isDemo && !UITestMode.isOn
        return center
    }
}

/// On the root screen: counts published posts and offers Plus when the person moves to another tab.
struct PlansOfferHost: ViewModifier {
    let tab: String

    func body(content: Content) -> some View {
        content
            .onReceive(FeedStore.shared.$publishedPostCount.dropFirst()) { _ in PlansOffer.center.finishedSomething() }
            .onChange(of: tab) { _, _ in PlansOffer.center.calmMoment() }
            .suiteOffer(PlansOffer.center) { PlusSheet(reason: .general).macSheetFrame() }
    }
}
