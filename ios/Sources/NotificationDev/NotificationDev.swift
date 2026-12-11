import Foundation
import NotificationDevCommunication
import NotificationCore
import UIKit
import UserNotifications

/// All public entry points and streams are main-actor isolated; network I/O remains asynchronous.
@MainActor
public final class NotificationDev {
    public private(set) static var shared: NotificationDev?
    public lazy var liveActivityBridge = DefaultLiveActivityBridge(
        manager: liveActivities, scope: "\(config.projectId)|\(config.baseURL.absoluteString)",
        currentState: { [weak self] in self?.state }, report: { [weak self] in self?.report($0) })
    public lazy var liveActivities: LiveActivities = LiveActivities(
        perform: { [weak self] method, args in
            guard let self else { throw CancellationError() }
            try await self.perform(method, args)
        },
        states: { [weak self] in self?.states ?? AsyncStream { $0.finish() } },
        report: { [weak self] error in self?.report(error) }
    )
    /// Runs after SDK eligibility checks. Return [] to suppress an owned foreground notification.
    public var foregroundPresentation: ((NotificationPayload) -> UNNotificationPresentationOptions)?
    private var foregroundSuppression: [String: JSONValue]?
    private var apnsEnvironment: ApnsEnvironment?
    public private(set) var config: SdkConfig
    private var bridge: IosBridge!
    private var initialization: Task<Void, Error>?
    private var communicationIdentityTransition = false
    private var communicationScopeTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var diagnosticObservers: [UUID: AsyncStream<SdkError>.Continuation] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var identityTokenProvider: IdentityTokenProvider?
    private var active = true
    private var syncRequested = false

    /// Discards persisted SDK credentials and pending work before initialization.
    /// The next initialization creates a fresh installation; server records are unchanged.
    public static func resetLocalState() throws {
        guard shared == nil else {
            throw SdkError(code: "ALREADY_INITIALIZED", message: "Restart the app before resetting an active SDK client")
        }
        CommunicationAssociationScope.publish(nil)
        try SecureStorage.reset()
        clearDeliveredNotifications()
    }

    public static func initialize(_ config: SdkConfig) async throws -> NotificationDev {
        if let existing = shared {
            var comparable = config
            comparable.apnsEnvironment = existing.config.apnsEnvironment
            guard existing.config == comparable else {
                throw SdkError(
                    code: "CONFIGURATION_CHANGED",
                    message: "SDK already initialized with another configuration")
            }
            try await existing.initialization?.value
            if existing.config.apnsEnvironment != config.apnsEnvironment {
                let environment = config.apnsEnvironment ?? NativeRouting.environment(in: Bundle.main)
                try await existing.perform("metadata", existing.metadataArguments(environment: environment))
                existing.apnsEnvironment = environment
                existing.config.apnsEnvironment = config.apnsEnvironment
                UIApplication.shared.registerForRemoteNotifications()
                existing.wake()
            }

            return existing
        }
        guard !config.projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SdkError(code: "INVALID_CONFIGURATION", message: "Project ID is required")
        }
        CommunicationAssociationScope.publish(nil)
        let client = try NotificationDev(config: config)
        shared = client
        let task = Task { try await client.perform("start") }
        client.initialization = task
        do {
            try await task.value
            client.observeCommunicationScope()
            client.installLifecycle()
            await client.foreground()

            return client
        } catch {
            client.bridge.close()
            shared = nil
            throw error
        }
    }

    private init(config: SdkConfig) throws {
        self.config = config
        apnsEnvironment = config.apnsEnvironment ?? NativeRouting.environment(in: Bundle.main)
        let storage = try SecureStorage()
        bridge = try IosBridge(
            projectId: config.projectId, baseUrl: config.baseURL.absoluteString,
            allowHttp: config.allowHTTP, loggingEnabled: config.loggingEnabled,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? "",
            osVersion: UIDevice.current.systemVersion, locale: Locale.current.identifier,
            timezone: TimeZone.current.identifier,
            appIdentifier: Bundle.main.bundleIdentifier,
            apnsEnvironment: apnsEnvironment?.rawValue,
            load: {
                do {
                    let value = try storage.load().map(JSONValue.string) ?? .null
                    return try Self.encode(["value": value])
                } catch {
                    return "{\"error\":\"Storage unavailable\"}"
                }
            },
            save: { value in
                do {
                    try storage.save(value)
                    return nil
                } catch { return "Could not persist SDK state" }
            },
            wake: { [weak self] in self?.wake() },
            schedule: { [weak self] delay in self?.schedule(delay: delay.int64Value) },
            diagnostic: { [weak self] json in
                if let error = try? Self.decode(SdkError.self, json) { self?.emit(error) }
            },
            clearNotifications: { Self.clearDeliveredNotifications() },
            log: { _, message in
                if config.loggingEnabled { NSLog("NotificationDev: %@", message) }
            },
            identityToken: { [weak self] externalId, complete in
                Task { @MainActor in
                    guard let provider = self?.identityTokenProvider else {
                        _ = complete(nil, nil)
                        return
                    }
                    do {
                        _ = complete(try await provider(externalId), nil)
                    } catch {
                        _ = complete(nil, String(describing: error))
                    }
                }
            }
        )
    }

    public var state: SdkState {
        // The bridge and Swift models are built and tested as one versioned artifact.
        try! Self.decode(SdkState.self, bridge.state())
    }

    public var states: AsyncStream<SdkState> { stream("state", SdkState.self) }

    private func observeCommunicationScope() {
        communicationScopeTask?.cancel()
        publishCommunicationScope()
        let updates = states
        communicationScopeTask = Task { [weak self] in
            for await _ in updates {
                guard let self else { break }
                self.publishCommunicationScope()
            }
        }
    }

    private func publishCommunicationScope() {
        let current = state
        CommunicationAssociationScope.publish(communicationIdentityTransition || current.identityChangePending ? nil : current.associationId)
    }

    public var pendingOpens: AsyncStream<[NotificationOpen]> {
        stream("opens", [NotificationOpen].self)
    }

    public var notifications: AsyncStream<NotificationEvent> {
        stream("notifications", NotificationEvent.self)
    }

    public var diagnostics: AsyncStream<SdkError> {
        AsyncStream { continuation in
            let id = UUID()
            diagnosticObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.diagnosticObservers.removeValue(forKey: id) }
            }
        }
    }

    public func getTags() -> [String: JSONValue] { state.user.tags }

    public func getEmail() -> EmailSubscription? { state.user.email }
    /// Supply identity tokens for login verification. Set it once after `initialize`; the SDK
    /// then calls it on every `login`, and verifies devices that logged in earlier without a
    /// token. Return the signed-in user's ID token from your sign-in provider (or a token from
    /// your server), or nil when no user is signed in. Pass nil to remove the provider.
    ///
    /// ```swift
    /// sdk.setIdentityTokenProvider { _ in try await Auth.auth().currentUser?.getIDToken() }
    /// ```
    public func setIdentityTokenProvider(_ provider: IdentityTokenProvider?) {
        identityTokenProvider = provider
        let arguments = provider == nil ? "{\"enabled\":false}" : "{\"enabled\":true}"
        // Applied before this returns, so a following login already uses the provider.
        _ = bridge.call(method: "identityTokenProvider", arguments: arguments) { [weak self] _, code, message in
            if let code { Task { @MainActor in self?.report(SdkError(code: code, message: message ?? code)) } }
        }
    }

    /// Log in as `externalId`. With an identity token provider the SDK supplies the token
    /// itself; `identityToken` overrides it for this login.
    public func login(_ externalId: String, identityToken: String? = nil) async throws {
        communicationIdentityTransition = true
        defer { communicationIdentityTransition = false; publishCommunicationScope() }
        CommunicationAssociationScope.publish(nil)
        if let association = state.associationId { CommunicationEnrichment.clear(associationId: association) }
        foregroundSuppression = nil
        var arguments: [String: JSONValue] = ["externalId": .string(externalId)]
        if let identityToken { arguments["identityToken"] = .string(identityToken) }
        try await perform("login", arguments)
    }

    public func logout() async throws {
        communicationIdentityTransition = true
        defer { communicationIdentityTransition = false; publishCommunicationScope() }
        CommunicationAssociationScope.publish(nil)
        if let association = state.associationId { CommunicationEnrichment.clear(associationId: association) }
        foregroundSuppression = nil
        try await perform("logout")
    }

    public func suppressForegroundNotifications(matchingData: [String: JSONValue]?) throws {
        guard matchingData?.isEmpty != true else {
            throw SdkError(code: "INVALID_ARGUMENT", message: "Provide a nonempty data filter or nil")
        }
        foregroundSuppression = matchingData
    }
    public func setPushOptedIn(_ enabled: Bool) async throws {
        try await perform("pushOptIn", ["enabled": .bool(enabled)])
    }

    public func setEmail(_ address: String, optedIn: Bool) async throws {
        try await perform("email", ["address": .string(address), "optedIn": .bool(optedIn)])
    }

    public func removeEmail() async throws { try await perform("removeEmail") }

    public func setEmailOptedIn(_ enabled: Bool) async throws {
        try await perform("emailOptIn", ["enabled": .bool(enabled)])
    }

    public func setTags(_ values: [String: TagValue]) async throws {
        try await perform("tags", ["values": .object(values.mapValues(\.json))])
    }

    public func removeTags(_ keys: Set<String>) async throws {
        try await perform(
            "tags", ["values": .object(Dictionary(uniqueKeysWithValues: keys.map { ($0, .null) }))])
    }

    @discardableResult
    public func track(_ name: String, properties: [String: JSONValue] = [:], eventId: String? = nil)
        async throws -> String
    {
        try await call(
            "track",
            [
                "name": .string(name), "properties": .object(properties),
                "eventId": eventId.map(JSONValue.string) ?? .null,
            ], as: String.self)
    }

    public func refresh() async throws -> SdkState { try await call("refresh", as: SdkState.self) }

    public func acknowledgeOpen(_ interactionId: String) async throws {
        try await perform("acknowledge", ["id": .string(interactionId)])
    }

    /// Forward UIApplicationDelegate's successful registration callback, including repeated tokens.
    public func didRegisterForRemoteNotifications(deviceToken: Data) async throws {
        guard !deviceToken.isEmpty else {
            throw SdkError(code: "INVALID_TOKEN", message: "APNs returned an empty token")
        }
        try await perform("device", ["token": .string(Self.hexToken(deviceToken))])
    }

    /// Raw OS errors are deliberately excluded from persistence and diagnostics.
    public func didFailToRegisterForRemoteNotifications() async throws {
        try await perform("registrationFailed")
    }

    /// nil means this notification belongs to another provider. [] means owned but suppressed.
    public func presentationOptions(for notification: UNNotification) async
        -> UNNotificationPresentationOptions?
    {
        guard let payload = Self.payload(notification.request.content.userInfo) else { return nil }
        do {
            let accepted = try await call("receive", ["payload": payload], as: Bool.self)

            guard accepted && config.displayInForeground else { return [] }
            var options: UNNotificationPresentationOptions = [.banner, .list, .sound, .badge]
            if let raw = try? JSONEncoder().encode(payload),
                let decoded = try? JSONDecoder().decode(NotificationPayload.self, from: raw) {
                if let filter = foregroundSuppression,
                    filter.allSatisfy({ decoded.data[$0.key] == $0.value }) { return [] }
                if let foregroundPresentation { options = foregroundPresentation(decoded) }
            }
            // Foreground delivery without the Service Extension: register the buttons' category so a
            // presentation with the category id (NotificationDelegateForwarder re-posts one) shows them.
            let buttons = NotificationActionCategories.buttons(from: notification.request.content.userInfo)
            if !options.isEmpty && !buttons.isEmpty {
                await NotificationActionCategories.register(buttons, store: Self.categoryStore, timeout: 2)
            }
            return options
        } catch {
            report(error)
            return []
        }
    }

    /// Returns ownership, even when a stale or malformed SDK notification is rejected.
    ///
    /// A tap on the notification is an open. A tap on a button is recorded as an action; buttons
    /// that open the app also add a pending open (with `actionId`), and buttons that don't run
    /// `onBackgroundAction` before this returns, within `backgroundActionTimeLimit` of the tap.
    /// Call Apple's completion handler only after this returns.
    public func handleResponse(_ response: UNNotificationResponse) async -> Bool {
        await handleResponse(
            actionIdentifier: response.actionIdentifier,
            userInfo: response.notification.request.content.userInfo, receivedAt: Date())
    }

    func handleResponse(actionIdentifier: String, userInfo: [AnyHashable: Any], receivedAt: Date) async -> Bool {
        guard let payload = Self.payload(userInfo) else { return false }
        let route = NotificationResponseRoute.route(actionIdentifier: actionIdentifier, payload: payload)
        let backgroundTime = BackgroundTime()
        if case .action(let button) = route, !button.opensApp { backgroundTime.begin("NotificationDev action") }
        defer { backgroundTime.end() }
        await NotificationResponses.respond(
            route, deadline: receivedAt.addingTimeInterval(Self.backgroundActionTimeLimit),
            open: { let _: Bool = try await self.call("open", ["payload": payload], as: Bool.self) },
            action: { id in
                try await self.call(
                    "action", ["payload": payload, "actionId": .string(id)], as: NotificationActionEvent?.self)
            },
            report: { self.report($0) })
        return true
    }

    /// Where foreground presentations register button categories; replaced in tests.
    static var categoryStore: NotificationCategoryStore = SystemNotificationCategoryStore()

    private func stream<T: Decodable>(_ kind: String, _ type: T.Type) -> AsyncStream<T> {
        AsyncStream(bufferingPolicy: .bufferingNewest(kind == "notifications" ? 32 : 1)) {
            continuation in
            let handle = bridge.observe(kind: kind) { [weak self] json in
                do { continuation.yield(try Self.decode(type, json)) } catch {
                    self?.report(error)
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in Task { @MainActor in handle.cancel() } }
        }
    }

    private func call<T: Decodable>(
        _ method: String, _ args: [String: JSONValue] = [:], as type: T.Type
    ) async throws -> T {
        let arguments = try Self.encode(args)
        let cancellation = CallCancellation()
        let result: String = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let handle = bridge.call(method: method, arguments: arguments) { value, code, message in
                    if code == "CANCELLED" {
                        continuation.resume(throwing: CancellationError())
                    } else if let code {
                        continuation.resume(throwing: SdkError(code: code, message: message ?? code))
                    } else {
                        continuation.resume(returning: value ?? "null")
                    }
                }
                cancellation.install(handle)
            }
        } onCancel: {
            cancellation.cancel()
        }

        return try Self.decode(type, result)
    }

    func perform(_ method: String, _ args: [String: JSONValue] = [:]) async throws {
        let _: JSONValue = try await call(method, args, as: JSONValue.self)
    }

    private func installLifecycle() {
        active = UIApplication.shared.applicationState != .background
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.foreground() }
            })
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.background() }
            })
    }

    private func metadataArguments(environment: ApnsEnvironment?) -> [String: JSONValue] {
        [
            "appVersion": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
            "osVersion": .string(UIDevice.current.systemVersion),
            "locale": .string(Locale.current.identifier),
            "timezone": .string(TimeZone.current.identifier),
            "appIdentifier": Bundle.main.bundleIdentifier.map(JSONValue.string) ?? .null,
            "apnsEnvironment": environment.map { .string($0.rawValue) } ?? .null,
        ]
    }

    private func foreground() async {
        active = UIApplication.shared.applicationState != .background
        do {
            try await perform(
                "foreground",
                ["active": .bool(UIApplication.shared.applicationState == .active)])
            try await perform("metadata", metadataArguments(environment: apnsEnvironment))
            _ = try await getPushPermissionStatus()
            try await perform("requestRefresh")
        } catch { report(error) }
        UIApplication.shared.registerForRemoteNotifications()
        wake()
    }

    private func background() {
        active = false
        Task { @MainActor in
            do {
                try await perform(
                    "foreground",
                    ["active": .bool(UIApplication.shared.applicationState == .active)])
            } catch { report(error) }
        }

        timer?.cancel()
        timer = nil
        if syncTask != nil { beginBackgroundTime() }
    }

    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "NotificationDev sync") {
            [weak self] in
            Task { @MainActor in
                self?.syncRequested = false
                self?.syncTask?.cancel()
                self?.endBackgroundTime()
            }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func wake() {
        guard syncTask == nil else {
            syncRequested = true
            return
        }
        syncRequested = false
        if !active { beginBackgroundTime() }
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                syncTask = nil
                endBackgroundTime()
                if syncRequested { wake() }
            }
            do { try await perform("sync") } catch is CancellationError {} catch { report(error) }
        }
    }

    private func schedule(delay: Int64) {
        timer?.cancel()
        guard active else { return }
        timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(min(max(1, delay), 6 * 60 * 60 * 1000)) * 1_000_000)
                self?.wake()
            } catch {}
        }
    }

    private func emit(_ error: SdkError) {
        for observer in diagnosticObservers.values { observer.yield(error) }
    }

    private func report(_ error: Error) {
        emit(error as? SdkError ?? SdkError(code: "SDK_ERROR", message: "Native SDK operation failed"))
    }

    static func hexToken(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func payload(_ userInfo: [AnyHashable: Any]) -> JSONValue? {
        guard let raw = userInfo["notification_dev"] else { return nil }
        guard JSONSerialization.isValidJSONObject(raw),
            let data = try? JSONSerialization.data(withJSONObject: raw),
            let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }

        return value
    }

    nonisolated static func ownedNotificationIdentifiers(_ requests: [UNNotificationRequest]) -> [String] {
        requests.filter { $0.content.userInfo["notification_dev"] != nil }.map(\.identifier)
    }

    private static func clearDeliveredNotifications() {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let ids = ownedNotificationIdentifiers(notifications.map(\.request))
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}

/// Cancellation may originate off the main actor before the bridge returns its handle.
private final class CallCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: IosCancellation?
    private var cancelled = false

    func install(_ handle: IosCancellation) {
        lock.lock()
        self.handle = handle
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { Task { @MainActor in handle.cancel() } }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let handle = handle
        lock.unlock()
        if let handle { Task { @MainActor in handle.cancel() } }
    }
}

/// One bounded UIKit background task; iOS ends it on expiry if the work outlives the allowed time.
@MainActor
private final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin(_ name: String) {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
