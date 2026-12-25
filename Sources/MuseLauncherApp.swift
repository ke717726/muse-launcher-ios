import SwiftUI

@main
struct MuseLauncherApp: App {
    /// Lightweight bootstrap only: constructing AccountStore
    /// (synchronous accounts.json load) and WebViewStore in
    /// `App.init` put all of that work before the first frame,
    /// so a slow/hung load looked like a launch crash and the
    /// system launch screen was the only thing on screen.
    /// The stores are now built after the placeholder below
    /// has had a frame to commit (see LaunchBootstrapView).
    @StateObject private var bootstrap: LaunchBootstrap

    init() {
        // LaunchBootstrap is @MainActor-isolated and SwiftUI
        // creates the App on the main thread; assumeIsolated
        // makes that explicit (same pattern the store
        // construction used before it moved behind the
        // placeholder). The bootstrap itself is lightweight:
        // two nil optionals and a flag.
        _bootstrap = StateObject(
            wrappedValue: MainActor.assumeIsolated {
                LaunchBootstrap()
            }
        )
    }

    var body: some Scene {
        WindowGroup {
            LaunchBootstrapView(bootstrap: bootstrap)
                .onOpenURL { url in
                    guard url.isFileURL,
                          url.pathExtension.lowercased() == "musecred"
                    else { return }
                    // .musecred opened from Files: hand it to the
                    // shared inbox (extension-validated there);
                    // ContentView presents the import flow when
                    // no other modal is up. Other URLs are
                    // dropped by the inbox. The inbox holds the
                    // file across the bootstrap placeholder, so
                    // a cold launch from Files still imports
                    // once ContentView appears.
                    Task { @MainActor in
                        CredentialImportInbox.shared.receive(url.standardizedFileURL)
                    }
                }
        }
    }
}

/// Owns the two heavy stores, built on demand after the
/// first frame instead of in `App.init`. Plain optionals:
/// nothing heavy exists until `startIfNeeded()` runs.
@MainActor
private final class LaunchBootstrap: ObservableObject {
    @Published private(set) var accountStore: AccountStore?
    @Published private(set) var webViewStore: WebViewStore?
    private var started = false

    func startIfNeeded() {
        guard !started else { return }
        started = true
        Task { @MainActor in
            // Let the placeholder commit a frame before any
            // store construction touches disk/Keychain/observers.
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let accountStore = AccountStore()
            // Yield between the two constructions so the
            // placeholder stays responsive even if the account
            // load above took a while.
            await Task.yield()
            let webViewStore = WebViewStore()
            // Publish together: ContentView is only ever built
            // with both stores present, never half-bootstrapped.
            self.accountStore = accountStore
            self.webViewStore = webViewStore
        }
    }
}

/// First-frame placeholder, then the real root view. Uses
/// only system colours and a spinner -- no glass, no store
/// reads, no file/Keychain access -- so this frame cannot
/// be the one that hangs or crashes at launch.
private struct LaunchBootstrapView: View {
    @ObservedObject var bootstrap: LaunchBootstrap

    var body: some View {
        Group {
            if let accountStore = bootstrap.accountStore,
               let webViewStore = bootstrap.webViewStore {
                ContentView(
                    accountStore: accountStore,
                    webViewStore: webViewStore
                )
            } else {
                ZStack {
                    Color(.systemBackground)
                        .ignoresSafeArea()
                    ProgressView()
                }
                .accessibilityLabel("Muse")
            }
        }
        .task {
            bootstrap.startIfNeeded()
        }
    }
}
