import Foundation
import NotificationDevCommunication
import UserNotifications

/// Runs app code for a tapped button whose `opensApp` is false. Throwing reports a
/// `BACKGROUND_ACTION_FAILED` diagnostic; the tap is already recorded either way.
public typealias BackgroundActionHandler = @Sendable (NotificationActionEvent) async throws -> Void

extension NotificationDev {
    /// Handles taps on buttons that don't open the app (`opensApp: false`).
    ///
    /// Set it in `application(_:didFinishLaunchingWithOptions:)`, before or while `initialize`
    /// runs: iOS launches the app in the background for these taps. The SDK records the tap first,
    /// then calls the handler and waits for it, within `backgroundActionTimeLimit` seconds of the tap
    /// (including SDK startup). If the handler is not set yet when a tap arrives, the SDK waits for
    /// it until that limit. When the limit passes, the handler's task is cancelled and a
    /// `BACKGROUND_ACTION_TIMEOUT` diagnostic is reported. Errors are reported, never thrown.
    ///
    /// The handler runs off the main actor. Setting it is main-actor isolated, like the rest of the SDK.
    public static var onBackgroundAction: BackgroundActionHandler? {
        get { BackgroundActions.handler }
        set { BackgroundActions.setHandler(newValue) }
    }

    /// iOS allows about 30 seconds for a background notification response; the SDK keeps a margin.
    public nonisolated static let backgroundActionTimeLimit: TimeInterval = 25

    /// Whether this response is a tap on one of the notification's buttons that doesn't open the app.
    public nonisolated static func isBackgroundAction(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        guard actionIdentifier != UNNotificationDefaultActionIdentifier,
            actionIdentifier != UNNotificationDismissActionIdentifier else { return false }
        return NotificationActionCategories.buttons(from: userInfo).first { $0.id == actionIdentifier }?.opensApp == false
    }
}

enum NotificationResponseRoute: Equatable {
    case dismiss
    case open
    case action(NotificationAction)

    /// Dismiss is ignored, the default action opens, and a button id from the payload is an action.
    /// Other custom identifiers keep counting as opens.
    static func route(actionIdentifier: String, payload: JSONValue) -> NotificationResponseRoute {
        if actionIdentifier == UNNotificationDismissActionIdentifier { return .dismiss }
        if actionIdentifier == UNNotificationDefaultActionIdentifier { return .open }
        guard let raw = try? JSONEncoder().encode(payload),
            let decoded = try? JSONDecoder().decode(NotificationPayload.self, from: raw),
            let action = decoded.action(actionIdentifier) else { return .open }
        return .action(action)
    }
}

@MainActor
enum NotificationResponses {
    /// Never throws: failures are reported. `open` and `action` call the core bridge.
    static func respond(
        _ route: NotificationResponseRoute, deadline: Date,
        open: () async throws -> Void,
        action: (String) async throws -> NotificationActionEvent?,
        runBackground: (NotificationActionEvent, Date) async -> BackgroundActions.Outcome = { await BackgroundActions.run($0, until: $1) },
        report: (Error) -> Void
    ) async {
        switch route {
        case .dismiss: return
        case .open:
            do { try await open() } catch { report(error) }
        case .action(let button):
            let event: NotificationActionEvent?
            do { event = try await action(button.id) } catch { report(error); return }
            // nil: ineligible, unknown or a repeated tap; the core already reported why.
            guard let event, !button.opensApp else { return }
            switch await runBackground(event, deadline) {
            case .completed: break
            case .failed:
                report(SdkError(code: "BACKGROUND_ACTION_FAILED", message: "onBackgroundAction threw for action \(event.actionId)"))
            case .timedOut:
                report(SdkError(code: "BACKGROUND_ACTION_TIMEOUT", message: "onBackgroundAction did not finish in time for action \(event.actionId)"))
            case .unhandled:
                report(SdkError(code: "BACKGROUND_ACTION_UNHANDLED", message: "Set NotificationDev.onBackgroundAction to handle action \(event.actionId)"))
            }
        }
    }
}

@MainActor
enum BackgroundActions {
    enum Outcome: Equatable { case completed, failed, timedOut, unhandled }

    private(set) static var handler: BackgroundActionHandler?
    private static var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    static func setHandler(_ handler: BackgroundActionHandler?) {
        self.handler = handler
        guard handler != nil else { return }
        let pending = waiters
        waiters = [:]
        for waiter in pending.values { waiter.resume() }
    }

    /// The handler, waiting for it to be set until `deadline`.
    static func waitForHandler(until deadline: Date) async -> BackgroundActionHandler? {
        if let handler { return handler }
        let delay = deadline.timeIntervalSinceNow
        guard delay > 0 else { return nil }
        let id = UUID()
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            waiters.removeValue(forKey: id)?.resume()
        }
        await withCheckedContinuation { waiters[id] = $0 }
        timer.cancel()
        return handler
    }

    /// Runs the handler until it returns or `deadline` passes; on timeout its task is cancelled.
    static func run(_ event: NotificationActionEvent, until deadline: Date) async -> Outcome {
        guard let handler = await waitForHandler(until: deadline) else { return .unhandled }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return .timedOut }
        return await withCheckedContinuation { continuation in
            let result = OutcomeOnce(continuation)
            let work = Task.detached {
                do {
                    try await handler(event)
                    result.resume(.completed)
                } catch is CancellationError {
                    // Wrappers that enforce their own deadline (Flutter, Expo) throw this on timeout.
                    result.resume(.timedOut)
                } catch { result.resume(.failed) }
            }
            result.setTimer(Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                if !Task.isCancelled, result.resume(.timedOut) { work.cancel() }
            })
        }
    }
}

/// Resumes once with the first outcome; a finished handler stops the timer.
private final class OutcomeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BackgroundActions.Outcome, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<BackgroundActions.Outcome, Never>) { self.continuation = continuation }

    func setTimer(_ task: Task<Void, Never>) {
        lock.lock()
        let finished = continuation == nil
        if !finished { timer = task }
        lock.unlock()
        if finished { task.cancel() }
    }

    @discardableResult
    func resume(_ outcome: BackgroundActions.Outcome) -> Bool {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        guard let continuation else { return false }
        if outcome != .timedOut { timer?.cancel() }
        continuation.resume(returning: outcome)
        return true
    }
}
