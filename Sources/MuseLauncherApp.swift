import Foundation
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
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            CredentialImportInbox.shared.receive(
                                url.standardizedFileURL
                            )
                        }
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
    /// Delay before constructing the heavy stores, so the
    /// placeholder commits a frame first (see startIfNeeded).
    /// One of the launch chain's tuned deferrals; the
    /// ContentView-side ones live with that view.
    private static let launchStoreDeferral: TimeInterval = 0.05

    @Published private(set) var accountStore: AccountStore?
    @Published private(set) var webViewStore: WebViewStore?
    private var started = false

    func startIfNeeded() {
        guard !started else { return }
        started = true
        // Cold-launch chain stays off Swift Concurrency:
        // main-queue GCD timers + assumeIsolated (build 22
        // crash FD74313F was a task-allocator fatal in an
        // async launch frame on iOS 17.1.2). Let the
        // placeholder commit a frame before any store
        // construction touches disk/Keychain/observers, and
        // give the placeholder another runloop turn between
        // the two constructions.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.launchStoreDeferral
        ) { [self] in
            MainActor.assumeIsolated {
                let accountStore = AccountStore()
                DispatchQueue.main.async { [self] in
                    MainActor.assumeIsolated {
                        let webViewStore = WebViewStore()
                        // Publish together: ContentView is
                        // only ever built with both stores
                        // present, never half-bootstrapped.
                        self.accountStore = accountStore
                        self.webViewStore = webViewStore
                    }
                }
            }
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
        .onAppear {
            bootstrap.startIfNeeded()
        }
    }
}
