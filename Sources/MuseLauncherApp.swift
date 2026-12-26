import SwiftUI

@main
struct MuseLauncherApp: App {
    @StateObject private var accountStore: AccountStore
    @StateObject private var webViewStore: WebViewStore

    init() {
        // SwiftUI creates the App on the main thread. Both stores are
        // @MainActor-isolated; constructing them inside assumeIsolated
        // makes the executor requirement explicit instead of relying on
        // an implicit nonisolated call into isolated initializers.
        let stores = MainActor.assumeIsolated {
            (AccountStore(), WebViewStore())
        }
        _accountStore = StateObject(wrappedValue: stores.0)
        _webViewStore = StateObject(wrappedValue: stores.1)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(accountStore: accountStore, webViewStore: webViewStore)
        }
    }
}
