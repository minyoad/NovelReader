#if canImport(UIKit)
import UIKit
import os

/// Keeps the whole-book cache running for a while after the screen locks.
///
/// The cache runs on plain network requests inside the app process, so the
/// moment iOS suspends the app every download freezes mid-flight. A background
/// task assertion buys a few minutes past lock (the system decides the exact
/// budget; it is not a promise), which is usually enough for another batch of
/// chapters. When the budget runs out the assertion expires, the loop notices
/// and stops cleanly — nothing is lost, because `cacheChapter` skips chapters
/// that are already on disk, so the next app open resumes where this left off.
///
/// A full book cannot finish inside any single background window; that is a
/// platform rule, not an implementation choice. The point of this is that
/// "lock the phone, pocket it, walk home" keeps caching instead of stalling
/// the instant the screen went dark.
@MainActor
final class CacheBackgroundKeeper {
    static let shared = CacheBackgroundKeeper()
    private static let log = Logger(subsystem: "com.yang.NovelReader", category: "cache")

    private var token: UIBackgroundTaskIdentifier = .invalid

    /// Whether an assertion is currently held.
    var isHolding: Bool { token != .invalid }

    func begin(reason: String) {
        guard token == .invalid else { return }
        token = UIApplication.shared.beginBackgroundTask(withName: reason) { [weak self] in
            Task { @MainActor in
                CacheBackgroundKeeper.log.info("后台缓存保活到期，系统要求结束（缓存暂停，下次打开续传）")
                self?.end()
            }
        }
        Self.log.info("后台缓存保活开始: \(reason, privacy: .public)")
    }

    func end() {
        guard token != .invalid else { return }
        let token = self.token
        self.token = .invalid
        UIApplication.shared.endBackgroundTask(token)
        Self.log.info("后台缓存保活结束")
    }
}
#endif
