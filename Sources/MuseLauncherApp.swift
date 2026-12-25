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
                .onOpenURL { url in
                    guard url.isFileURL,
                          url.pathExtension.lowercased() == "musecred"
                    else { return }
                    // .musecred opened from Files: hand it to the
                    // shared inbox (extension-validated there);
                    // ContentView presents the import flow when
                    // no other modal is up. Other URLs are
                    // dropped by the inbox.
                    Task { @MainActor in
                        CredentialImportInbox.shared.receive(url.standardizedFileURL)
                    }
                }
        }
    }
}
