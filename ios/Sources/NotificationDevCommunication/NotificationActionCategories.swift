import CryptoKit
import Foundation
import UserNotifications

/// Registers notification categories for notification.dev buttons.
///
/// Shared by the main SDK and the Notification Service Extension, which links only this
/// lightweight module (never the Kotlin core). Category ids are `ndev.<32 hex chars>`: the
/// first 128 bits of a SHA-256 over the buttons' ids, titles and flags, so the same buttons
/// always map to the same category across launches and processes. The `ndev.` prefix is
/// reserved; app categories with other ids are never changed.
public enum NotificationActionCategories {
    /// A button as it affects the category. `deepLink` is resolved at tap time, so it is not included.
    public struct Button: Equatable, Sendable {
        public let id: String
        public let title: String
        public let opensApp: Bool
        public let destructive: Bool
        public let requiresUnlock: Bool

        public init(id: String, title: String, opensApp: Bool = true, destructive: Bool = false, requiresUnlock: Bool = false) {
            self.id = id
            self.title = title
            self.opensApp = opensApp
            self.destructive = destructive
            self.requiresUnlock = requiresUnlock
        }
    }

    public static let prefix = "ndev."
    /// Unreferenced `ndev.*` categories kept so that recently registered buttons survive
    /// concurrent registrations. Categories used by delivered notifications are always kept.
    public static let retainedLimit = 20
    public static let maximumButtons = 4

    /// Valid ids match `^[a-z0-9_-]{1,64}$`.
    public static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy { byte in
            (0x61...0x7a).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x5f || byte == 0x2d
        }
    }

    /// Keeps the first 4 valid buttons with unique ids and nonblank titles, in display order.
    public static func sanitized(_ buttons: [Button]) -> [Button] {
        var seen = Set<String>()
        return Array(buttons.filter { button in
            isValidId(button.id) && !button.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && seen.insert(button.id).inserted
        }.prefix(maximumButtons))
    }

    /// Reads the buttons from a notification's `notification_dev` envelope; malformed entries are dropped.
    public static func buttons(from userInfo: [AnyHashable: Any]) -> [Button] {
        guard let envelope = userInfo["notification_dev"] as? [String: Any],
            let raw = envelope["actions"] as? [Any] else { return [] }
        return sanitized(raw.compactMap { item in
            guard let values = item as? [String: Any],
                let id = values["id"] as? String, let title = values["title"] as? String else { return nil }
            func flag(_ key: String, _ fallback: Bool) -> Bool? {
                guard let value = values[key], !(value is NSNull) else { return fallback }
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return number.boolValue
            }
            guard let opensApp = flag("opensApp", true), let destructive = flag("destructive", false),
                let requiresUnlock = flag("requiresUnlock", false) else { return nil }
            return Button(id: id, title: title, opensApp: opensApp, destructive: destructive, requiresUnlock: requiresUnlock)
        })
    }

    /// The deterministic category id for these buttons, or nil when there are none.
    public static func identifier(for buttons: [Button]) -> String? {
        guard !buttons.isEmpty else { return nil }
        var canonical = Data()
        for button in buttons {
            for field in [button.id, button.title] {
                canonical.append(contentsOf: Array("\(field.utf8.count):".utf8))
                canonical.append(contentsOf: Array(field.utf8))
            }
            canonical.append(contentsOf: [button.opensApp, button.destructive, button.requiresUnlock].map { $0 ? 0x31 : 0x30 })
            canonical.append(0x3b)
        }
        return prefix + SHA256.hash(data: canonical).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// opensApp → `.foreground`, destructive → `.destructive`, requiresUnlock → `.authenticationRequired`.
    public static func options(for button: Button) -> UNNotificationActionOptions {
        var options: UNNotificationActionOptions = []
        if button.opensApp { options.insert(.foreground) }
        if button.destructive { options.insert(.destructive) }
        if button.requiresUnlock { options.insert(.authenticationRequired) }
        return options
    }

    public static func category(for buttons: [Button]) -> UNNotificationCategory? {
        guard let identifier = identifier(for: buttons) else { return nil }
        return UNNotificationCategory(
            identifier: identifier,
            actions: buttons.map { UNNotificationAction(identifier: $0.id, title: $0.title, options: options(for: $0)) },
            intentIdentifiers: [], options: [])
    }

    /// Adds `category`, keeps every non-`ndev.` category and every `ndev.` category used by a
    /// delivered notification, and keeps at most `limit` other `ndev.` categories.
    public static func merge(
        existing: Set<UNNotificationCategory>, adding category: UNNotificationCategory,
        inUse: Set<String>, limit: Int = retainedLimit
    ) -> Set<UNNotificationCategory> {
        var result = Set(existing.filter { !$0.identifier.hasPrefix(prefix) })
        let owned = existing.filter { $0.identifier.hasPrefix(prefix) && $0.identifier != category.identifier }
        let referenced = owned.filter { inUse.contains($0.identifier) }
        let unreferenced = owned.filter { !inUse.contains($0.identifier) }.sorted { $0.identifier < $1.identifier }
        result.formUnion(referenced)
        result.formUnion(unreferenced.prefix(max(0, limit - referenced.count - 1)))
        result.insert(category)
        return result
    }

    /// Registers the category for `buttons`, then reads the categories back once so the change is
    /// applied before `completion` runs. Registrations in one process run one at a time. Completes
    /// with the category id (nil when there are no buttons), after `timeout` at the latest.
    public static func register(
        _ buttons: [Button], store: NotificationCategoryStore, timeout: TimeInterval = 3,
        completion: @escaping @Sendable (String?) -> Void
    ) {
        guard let category = category(for: buttons) else { completion(nil); return }
        let once = CompletionOnce { completion(category.identifier) }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { once.run() }
        serializer(for: store).enqueue { done in
            store.deliveredCategoryIdentifiers { delivered in
                // A notification registered moments ago may not be listed as delivered yet, so the
                // categories this process registered most recently are kept as if in use.
                let inUse = delivered.union(recentRegistrations.recordAndList(category.identifier))
                store.categories { existing in
                    let merged = merge(existing: existing, adding: category, inUse: inUse)
                    let current = Dictionary(existing.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
                    let unchanged = merged.count == existing.count
                        && merged.allSatisfy { current[$0.identifier]?.isEqual($0) == true }
                    if !unchanged { store.setCategories(merged) }
                    store.categories { _ in
                        once.run()
                        done()
                    }
                }
            }
        }
    }

    /// Async form of `register(_:store:timeout:completion:)`.
    @discardableResult
    public static func register(_ buttons: [Button], store: NotificationCategoryStore, timeout: TimeInterval = 3) async -> String? {
        await withCheckedContinuation { continuation in
            register(buttons, store: store, timeout: timeout) { continuation.resume(returning: $0) }
        }
    }

    /// The last few categories registered in this process, newest last.
    private static let recentRegistrations = RecentRegistrations(limit: 5)

    /// Every system store shares one queue because they all change the same notification center.
    private static let systemSerializer = RegistrationSerializer()
    private static let serializersLock = NSLock()
    private static var serializers: [ObjectIdentifier: RegistrationSerializer] = [:]

    private static func serializer(for store: NotificationCategoryStore) -> RegistrationSerializer {
        if store is SystemNotificationCategoryStore { return systemSerializer }
        serializersLock.lock(); defer { serializersLock.unlock() }
        if let existing = serializers[ObjectIdentifier(store)] { return existing }
        let created = RegistrationSerializer()
        serializers[ObjectIdentifier(store)] = created
        return created
    }
}

/// The notification-center operations category registration needs; injectable for tests.
public protocol NotificationCategoryStore: AnyObject {
    func categories(_ completion: @escaping @Sendable (Set<UNNotificationCategory>) -> Void)
    func setCategories(_ categories: Set<UNNotificationCategory>)
    func deliveredCategoryIdentifiers(_ completion: @escaping @Sendable (Set<String>) -> Void)
}

/// The current app's `UNUserNotificationCenter`, resolved on first use.
public final class SystemNotificationCategoryStore: NotificationCategoryStore, @unchecked Sendable {
    public init() {}
    private var center: UNUserNotificationCenter { .current() }
    public func categories(_ completion: @escaping @Sendable (Set<UNNotificationCategory>) -> Void) {
        center.getNotificationCategories(completionHandler: completion)
    }
    public func setCategories(_ categories: Set<UNNotificationCategory>) { center.setNotificationCategories(categories) }
    public func deliveredCategoryIdentifiers(_ completion: @escaping @Sendable (Set<String>) -> Void) {
        center.getDeliveredNotifications { completion(Set($0.map(\.request.content.categoryIdentifier))) }
    }
}

/// Remembers the most recently registered category ids so eviction never drops them.
private final class RecentRegistrations: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var identifiers: [String] = []

    init(limit: Int) { self.limit = limit }

    /// Records `identifier` as the newest registration and returns the retained set.
    func recordAndList(_ identifier: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        identifiers.removeAll { $0 == identifier }
        identifiers.append(identifier)
        if identifiers.count > limit { identifiers.removeFirst(identifiers.count - limit) }
        return Set(identifiers)
    }
}

private final class CompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() {
        lock.lock(); let action = self.action; self.action = nil; lock.unlock()
        action?()
    }
}

/// Runs read-merge-write registrations one at a time so concurrent ones cannot drop each other.
/// A registration that never completes releases the queue after 10 seconds.
private final class RegistrationSerializer: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var pending: [(@escaping @Sendable () -> Void) -> Void] = []

    func enqueue(_ job: @escaping (@escaping @Sendable () -> Void) -> Void) {
        lock.lock()
        pending.append(job)
        let start = !running
        running = true
        lock.unlock()
        if start { next() }
    }

    private func next() {
        lock.lock()
        guard !pending.isEmpty else { running = false; lock.unlock(); return }
        let job = pending.removeFirst()
        lock.unlock()
        let done = CompletionOnce { [self] in next() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { done.run() }
        job { done.run() }
    }
}
