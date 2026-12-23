import Foundation
import BitChordShared

@MainActor
enum PageSession {
    private static var cached: PageContext?
    static func reset() { cached = nil }
    static func capture() -> PageContext {
        let generation = generation()
        let locale = Innertube.shared.currentLanguage
        let region = Innertube.shared.currentRegion
        // The cached context is only valid while the generation AND the
        // locale match — a language change must not serve the old language's
        // cached pages.
        if let cached, cached.generation == generation,
           cached.locale == locale, cached.region == region { return cached }
        let selection = AccountStore.shared.activeSelection()
        let currentCookie = Innertube.shared.cookie
        let identity: String
        if let selection, selection.account.cookie == currentCookie {
            identity = selection.account.accountId + ":" + selection.profile.profileId
        } else if let cookie = currentCookie {
            // A sign-in candidate cannot write into the previous account's request.
            identity = "legacy:" + PageRequestCoordinator.digest(cookie)
        } else {
            identity = AuthStore.isLocked ? "locked" : "guest"
        }
        // The locale and region partition the request cache: a feed fetched
        // for one language must never be served for another. Read from the
        // shared module, which Swift keeps in sync with the app language.
        let context = PageContext(identity: identity, generation: generation, locale: locale, region: region)
        cached = context
        return context
    }
    nonisolated static func generation() -> Int64 { AuthBridge.shared.sessionGeneration() }
    static func invalidate() {
        let partition = capture().partition
        Task { await PageRequestCoordinator.shared.invalidate(partition: partition) }
    }
}
