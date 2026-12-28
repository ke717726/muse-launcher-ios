import SwiftUI

@main
struct MuseLauncherApp: App {
    @StateObject private var accountStore: AccountStore
    @StateObject private var webViewStore: WebViewStore
    private let initialSkeletonAccountID: UUID?

    init() {
        // SwiftUI creates the App on the main thread. Both stores are
        // @MainActor-isolated; constructing them inside assumeIsolated
        // makes the executor requirement explicit instead of relying on
        // an implicit nonisolated call into isolated initializers.
        let stores = MainActor.assumeIsolated {
            // Preconnect BEFORE the deferred account load
            // (56 P2-17): DNS/TLS warm-up then overlaps store
            // load + first-frame work instead of queueing
            // behind it. muse.ai only (api host dropped).
            ColdStartPreconnect.runOnce()
            let accountStore = AccountStore()
            // AccountStore loads deferred (1.5.8 (69)): the
            // skeleton account comes from the bounded
            // cold-start snapshot, not the placeholder store.
            return (
                accountStore, WebViewStore(),
                ColdStartCache.load()?.selectedAccountID
            )
        }
        _accountStore = StateObject(wrappedValue: stores.0)
        _webViewStore = StateObject(wrappedValue: stores.1)
        initialSkeletonAccountID = stores.2
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                accountStore: accountStore,
                webViewStore: webViewStore,
                initialSkeletonAccountID: initialSkeletonAccountID
            )
        }
    }
}
