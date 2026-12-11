import UserNotifications
import NotificationDevCommunication

internal protocol NotificationCenterDelegating: AnyObject {
    var delegate: UNUserNotificationCenterDelegate? { get set }
}

extension UNUserNotificationCenter: NotificationCenterDelegating {}

/// Owns notification.dev callbacks and forwards unrelated notifications to the previous delegate.
/// Retain this object for the lifetime of the application.
@MainActor
public final class NotificationDelegateForwarder: NSObject, UNUserNotificationCenterDelegate {
    private let localPresentations = ForegroundCommunicationPresentations()
    private var communications: [String: CommunicationEnrichment] = [:]
    public weak var forwardingDelegate: UNUserNotificationCenterDelegate?
    private var installed = false
    private let client: @MainActor () async throws -> NotificationDev
    private let diagnostic: (Error) -> Void

    public init(
        client: @escaping @MainActor () async throws -> NotificationDev,
        diagnostic: @escaping (Error) -> Void = { _ in }
    ) {
        self.client = client
        self.diagnostic = diagnostic
    }

    public func install(on center: UNUserNotificationCenter = .current()) {
        installDelegate(on: center)
    }

    internal func installDelegate(on center: NotificationCenterDelegating) {
        if center.delegate === self { return }
        if installed {
            diagnostic(SdkError(code: "NOTIFICATION_DELEGATE_REPLACED",
                message: "The notification delegate changed after SDK setup; forward notification.dev responses to handleResponse."))
            return
        }
        installed = true
        forwardingDelegate = center.delegate
        center.delegate = self
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let complete = PresentationCompletion(completionHandler)
        Task { @MainActor in
            if notification.request.content.userInfo["notification_dev"] == nil {
                if let delegate = forwardingDelegate,
                    delegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                    delegate.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: { complete.call($0) })
                } else { complete.call([.banner, .list, .sound, .badge]) }
                return
            }
            if localPresentations.contains(notification.request.identifier) {
                let current = try? await client()
                complete.call(localPresentations.take(notification.request.identifier, association: current?.state.identityChangePending == false ? current?.state.associationId : nil) ?? [])
                return
            }
            do {
                let sdk = try await client()
                let options = await sdk.presentationOptions(for: notification) ?? []
                let original = notification.request.content
                // Without the Service Extension the remote content has no category id, so iOS would
                // show no buttons; present a local copy carrying the registered category instead.
                let category = NotificationActionCategories.identifier(for: NotificationActionCategories.buttons(from: original.userInfo))
                let needsCategory = category != nil && original.categoryIdentifier != category
                let communicates = original.userInfo[CommunicationEnrichment.marker] == nil
                    && CommunicationMessage.read(original) != nil
                guard !options.isEmpty, communicates || needsCategory else { complete.call(options); return }
                let association = sdk.state.associationId
                let identifier = UUID().uuidString
                let localIdentifier = notification.request.identifier + (communicates ? ".communication." : ".actions.") + identifier
                let presentations = localPresentations
                let present: @MainActor (UNNotificationContent) async -> Void = { content in
                    guard sdk.state.associationId == association, !sdk.state.identityChangePending else {
                        if let association { CommunicationEnrichment.clear(associationId: association) }
                        complete.call([]); return
                    }
                    guard content.userInfo[CommunicationEnrichment.marker] != nil || needsCategory else { complete.call(options); return }
                    guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { complete.call(options); return }
                    if let category { copy.categoryIdentifier = category }
                    do {
                        guard let association, presentations.store(localIdentifier, association: association, options: options) == true else { complete.call(options); return }
                        try await center.add(UNNotificationRequest(identifier: localIdentifier, content: copy, trigger: nil))
                        complete.call([])
                    } catch { presentations.remove(localIdentifier); complete.call(options) }
                }
                guard communicates else { await present(original); return }
                let operation = CommunicationEnrichment(content: original) { [weak self] content in
                    Task { @MainActor in
                        self?.communications.removeValue(forKey: identifier)
                        await present(content)
                    }
                }
                communications[identifier] = operation
                operation.start()
            }
            catch { diagnostic(error); complete.call([]) }
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let complete = ResponseCompletion(completionHandler)
        Task { @MainActor in
            if response.notification.request.content.userInfo["notification_dev"] == nil {
                if let delegate = forwardingDelegate,
                    delegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                    delegate.userNotificationCenter?(center, didReceive: response, withCompletionHandler: { complete.call() })
                } else { complete.call() }
                return
            }
            let receivedAt = Date()
            let userInfo = response.notification.request.content.userInfo
            do {
                // iOS ends a background launch about 30 seconds after the tap; bound the wait for startup.
                let sdk: NotificationDev?
                if NotificationDev.isBackgroundAction(actionIdentifier: response.actionIdentifier, userInfo: userInfo) {
                    sdk = try await Self.value(until: receivedAt.addingTimeInterval(NotificationDev.backgroundActionTimeLimit), client)
                    if sdk == nil {
                        diagnostic(SdkError(code: "BACKGROUND_ACTION_TIMEOUT", message: "The SDK did not initialize in time for a background action"))
                    }
                } else { sdk = try await client() }
                _ = await sdk?.handleResponse(actionIdentifier: response.actionIdentifier, userInfo: userInfo, receivedAt: receivedAt)
            }
            catch { diagnostic(error) }
            complete.call()
        }
    }
}

extension NotificationDelegateForwarder {
    /// The client, or nil if it is not ready by `deadline`. Startup keeps running either way.
    static func value(
        until deadline: Date, _ client: @escaping @MainActor () async throws -> NotificationDev
    ) async throws -> NotificationDev? {
        let startup = Task { @MainActor in try await client() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NotificationDev?, Error>) in
            let once = ClientOnce(continuation)
            Task { @MainActor in
                do { once.resume(.success(try await startup.value)) } catch { once.resume(.failure(error)) }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000))
                once.resume(.success(nil))
            }
        }
    }
}

private final class ClientOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NotificationDev?, Error>?
    init(_ continuation: CheckedContinuation<NotificationDev?, Error>) { self.continuation = continuation }
    func resume(_ result: Result<NotificationDev?, Error>) {
        lock.lock(); let continuation = self.continuation; self.continuation = nil; lock.unlock()
        continuation?.resume(with: result)
    }
}

private final class PresentationCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: ((UNNotificationPresentationOptions) -> Void)?
    init(_ callback: @escaping (UNNotificationPresentationOptions) -> Void) { self.callback = callback }
    func call(_ value: UNNotificationPresentationOptions) {
        lock.lock()
        let callback = callback
        self.callback = nil
        lock.unlock()
        callback?(value)
    }
}

private final class ResponseCompletion: @unchecked Sendable {
    private let completion: PresentationCompletion
    init(_ callback: @escaping () -> Void) { completion = PresentationCompletion { _ in callback() } }
    func call() { completion.call([]) }
}

/// Only locally registered identifiers can skip the SDK receive path. Payload markers cannot.
@MainActor
internal final class ForegroundCommunicationPresentations {
    private struct Entry { let association: String; let options: UNNotificationPresentationOptions; let expires: Date }
    private var entries: [String: Entry] = [:]
    private let lifetime: TimeInterval
    init(lifetime: TimeInterval = 30) { self.lifetime = lifetime }
    func contains(_ id: String) -> Bool { entries[id] != nil }
    func store(_ id: String, association: String, options: UNNotificationPresentationOptions) -> Bool {
        entries = entries.filter { $0.value.expires > Date() }
        guard entries.count < 128 else { return false }
        entries[id] = Entry(association: association, options: options, expires: Date().addingTimeInterval(lifetime))
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, lifetime) * 1_000_000_000))
            self?.entries.removeValue(forKey: id)
        }
        return true
    }
    func take(_ id: String, association: String?) -> UNNotificationPresentationOptions? {
        guard let entry = entries.removeValue(forKey: id), entry.expires > Date(), entry.association == association else { return nil }
        return entry.options
    }
    func remove(_ id: String) { entries.removeValue(forKey: id) }
}
