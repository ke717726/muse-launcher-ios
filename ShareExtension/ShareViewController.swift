import UIKit
import UniformTypeIdentifiers

// B6 share extension (OPTIONAL overlay build only).
//
// This target exists only in project-share.yml. The default
// project.yml does not reference ShareExtension/ at all, so
// the shipped unsigned IPA build has zero compile/signing
// risk from this file. Enabling it additionally requires an
// App Group capability (group.com.misskey24.muselauncher) on
// both the app and the extension, i.e. a signing identity
// that can provision app groups -- which is exactly why it is
// not in the default unsigned build.
//
// Behaviour: take the shared URL/text, write one pending
// share into the app-group defaults (PendingShareInbox in the
// app reads the same key), confirm, and close. Nothing is
// sent anywhere; the app fills the selected account's
// composer on next foreground and never auto-sends.
final class ShareViewController: UIViewController {
    private static let appGroupID =
        "group.com.misskey24.muselauncher"
    private static let queueKey = "ml.pendingShareQueue.v1"
    private static let maxCharacters = 20_000

    private let statusLabel = UILabel()
    private var didSave = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.text = "正在保存到 Muse Launcher…\n"
            + "Saving to Muse Launcher…"
        statusLabel.translatesAutoresizingMaskIntoConstraints =
            false
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerYAnchor.constraint(
                equalTo: view.centerYAnchor
            ),
            statusLabel.leadingAnchor.constraint(
                equalTo: view.leadingAnchor, constant: 24
            ),
            statusLabel.trailingAnchor.constraint(
                equalTo: view.trailingAnchor, constant: -24
            ),
        ])
        extractSharedContent()
    }

    private func extractSharedContent() {
        let providers = (extensionContext?.inputItems ?? [])
            .compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }
        let group = DispatchGroup()
        // Written from provider completion queues; guarded by
        // the lock, read after group.notify on the main queue.
        let lock = NSLock()
        var sharedText = ""
        var sharedURL: String?

        // Input bounds (56 P2-22): cap provider count and
        // truncate at capture, not only at save.
        for provider in providers.prefix(10) {
            if provider.hasItemConformingToTypeIdentifier(
                UTType.url.identifier
            ) {
                group.enter()
                provider.loadItem(
                    forTypeIdentifier: UTType.url.identifier,
                    options: nil
                ) { item, _ in
                    if let url = item as? URL,
                       let scheme = url.scheme?.lowercased(),
                       scheme == "https" || scheme == "http" {
                        lock.lock()
                        if sharedURL == nil,
                           url.absoluteString.count <= 2048 {
                            sharedURL = url.absoluteString
                        }
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            if provider.hasItemConformingToTypeIdentifier(
                UTType.plainText.identifier
            ) {
                group.enter()
                provider.loadItem(
                    forTypeIdentifier: UTType.plainText.identifier,
                    options: nil
                ) { item, _ in
                    if let text = item as? String,
                       !text.isEmpty {
                        lock.lock()
                        if sharedText.isEmpty {
                            sharedText = String(
                                text.prefix(Self.maxCharacters)
                            )
                        }
                        lock.unlock()
                    }
                    group.leave()
                }
            }
        }

        // Timeout: a provider that never calls back (wedged
        // host app) must not leave the extension hanging on
        // "Saving…" forever; after 8s save whatever arrived.
        // didSave makes the late group completion a no-op.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            [weak self] in
            self?.saveSharedContent(
                text: { lock.lock(); defer { lock.unlock() }
                        return sharedText }(),
                url: { lock.lock(); defer { lock.unlock() }
                       return sharedURL }()
            )
        }
        group.notify(queue: .main) { [weak self] in
            lock.lock()
            let textSnapshot = sharedText
            let urlSnapshot = sharedURL
            lock.unlock()
            self?.saveSharedContent(
                text: textSnapshot, url: urlSnapshot
            )
        }
    }

    private func saveSharedContent(
        text sharedText: String, url sharedURL: String?
    ) {
        guard !didSave else { return }
        didSave = true
        let text = String(sharedText.prefix(Self.maxCharacters))
        guard !text.isEmpty || sharedURL != nil,
              let suite = UserDefaults(suiteName: Self.appGroupID)
        else {
            finish(
                message: "没有可保存的内容。\n"
                    + "Nothing to save."
            )
            return
        }
        var payload: [String: Any] = [
            "text": text,
            "at": Date().timeIntervalSince1970,
        ]
        if let sharedURL, sharedURL.count <= 2048 {
            payload["url"] = sharedURL
        }
        // Append to the queue (cap 20, drop >7d) instead of
        // overwriting an unconsumed share.
        var queue = suite.array(forKey: Self.queueKey)?
            .compactMap { $0 as? [String: Any] } ?? []
        let cutoff = Date().timeIntervalSince1970 - 7 * 24 * 3600
        queue.removeAll {
            (($0["at"] as? NSNumber)?.doubleValue ?? 0) < cutoff
        }
        queue.append(payload)
        if queue.count > 20 {
            queue.removeFirst(queue.count - 20)
        }
        suite.set(queue, forKey: Self.queueKey)
        finish(
            message: "已保存，打开 Muse Launcher 后会填入"
                + "当前账号输入框（不会自动发送）。\n"
                + "Saved. It will fill the current "
                + "account's composer when you open "
                + "Muse Launcher (never auto-sent)."
        )
    }

    private func finish(message: String) {
        statusLabel.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            [weak self] in
            self?.extensionContext?.completeRequest(
                returningItems: nil, completionHandler: nil
            )
        }
    }
}
