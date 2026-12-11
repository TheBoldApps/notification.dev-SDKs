import Flutter
import Foundation
import NotificationDev

/// Runs the Dart `NotificationDev.onBackgroundAction` handler in a headless Flutter engine.
///
/// Dart stores two raw callback handles: the plugin's dispatcher entry point and the app's handler.
/// On a tap, the engine starts from the dispatcher (once per process, then reused), the dispatcher
/// calls `ready` on the background channel, and each tap is sent as `action` with `{handle, event}`;
/// the Dart reply finishes the tap. The native SDK records the tap first and runs this inside a UIKit
/// background task, waiting at most `backgroundActionTimeLimit` from the tap.
@MainActor
final class BackgroundActions {
    static let shared = BackgroundActions()

    static let channelName = "dev.notification/sdk/background"
    /// A margin under the SDK's limit, so this returns before the SDK abandons the handler.
    nonisolated static let timeLimit: TimeInterval = NotificationDev.backgroundActionTimeLimit - 1
    private static let dispatcherKey = "dev.notification.flutter.backgroundDispatcherHandle"
    private static let callbackKey = "dev.notification.flutter.backgroundCallbackHandle"

    /// Registers the app's plugins in the background engine; set from the AppDelegate.
    static var registrantCallback: FlutterPluginRegistrantCallback?
    /// True while plugins register in the background engine, so this plugin skips app-level setup.
    private(set) static var registeringBackgroundEngine = false

    struct Handles: Equatable {
        let dispatcher: Int64
        let callback: Int64
    }

    private var engine: FlutterEngine?
    private var channel: FlutterMethodChannel?
    private var engineDispatcher: Int64 = 0
    private var engineStartedAt = Date.distantPast
    private var ready = false
    private var waiters: [(Result<FlutterMethodChannel, Error>) -> Void] = []
    private var installed = false

    static func load() -> Handles? {
        let defaults = UserDefaults.standard
        guard let dispatcher = defaults.object(forKey: dispatcherKey) as? NSNumber,
            let callback = defaults.object(forKey: callbackKey) as? NSNumber
        else { return nil }
        return Handles(dispatcher: dispatcher.int64Value, callback: callback.int64Value)
    }

    /// Persists `handles` (nil removes them) and updates the native handler.
    func save(_ handles: Handles?) {
        let defaults = UserDefaults.standard
        if let handles {
            defaults.set(NSNumber(value: handles.dispatcher), forKey: Self.dispatcherKey)
            defaults.set(NSNumber(value: handles.callback), forKey: Self.callbackKey)
        } else {
            defaults.removeObject(forKey: Self.dispatcherKey)
            defaults.removeObject(forKey: Self.callbackKey)
        }
        install()
    }

    /// Sets the native SDK handler when Dart registered one. A handler the app sets itself
    /// after plugin registration replaces this one.
    func install() {
        if Self.load() != nil {
            NotificationDev.onBackgroundAction = { event in try await BackgroundActions.run(event) }
            installed = true
        } else if installed {
            NotificationDev.onBackgroundAction = nil
            installed = false
        }
    }

    nonisolated static func run(_ event: NotificationActionEvent) async throws {
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        // The SDK's limit counts from the tap; occurredAt is when the SDK recorded it.
        let deadline = min(event.occurredAt, Date()).addingTimeInterval(timeLimit)
        try await shared.perform(encoded, deadline: deadline)
    }

    private func perform(_ event: String, deadline: Date) async throws {
        guard let handles = Self.load() else { return }
        let once = Completion()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                once.attach(continuation)
                // The SDK cancels at its own limit, but abandons work that ignores cancellation:
                // enforce a deadline here too. Dart may keep running; its late reply is ignored.
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow)) {
                    // The SDK reports CancellationError as BACKGROUND_ACTION_TIMEOUT.
                    MainActor.assumeIsolated { once.finish(.failure(CancellationError())) }
                }
                whenReady(handles.dispatcher) { result in
                    switch result {
                    case .failure(let error): once.finish(.failure(error))
                    case .success(let channel):
                        guard !once.finished else { return }
                        channel.invokeMethod(
                            "action", arguments: ["handle": NSNumber(value: handles.callback), "event": event]
                        ) { value in
                            MainActor.assumeIsolated {
                                if let error = value as? FlutterError {
                                    once.finish(.failure(BackgroundActionFailure.dart(error.code)))
                                } else if (value as AnyObject?) === FlutterMethodNotImplemented {
                                    once.finish(.failure(BackgroundActionFailure.dart("NOT_IMPLEMENTED")))
                                } else {
                                    once.finish(.success(()))
                                }
                            }
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in once.finish(.failure(CancellationError())) }
        }
    }

    /// Gets or starts the background engine; `completion` runs when its Dart dispatcher is ready.
    private func whenReady(
        _ dispatcher: Int64, _ completion: @escaping (Result<FlutterMethodChannel, Error>) -> Void
    ) {
        if engine != nil, engineDispatcher == dispatcher {
            if ready, let channel { return completion(.success(channel)) }
            // A dispatcher that never reported ready (for example after a Dart error) is restarted.
            if Date().timeIntervalSince(engineStartedAt) < Self.timeLimit {
                waiters.append(completion)
                return
            }
        }
        stop()
        // Nil after an app update until the app runs again and re-registers the handler.
        guard let information = FlutterCallbackCache.lookupCallbackInformation(dispatcher) else {
            return completion(.failure(BackgroundActionFailure.dispatcherNotFound))
        }
        let engine = FlutterEngine(name: "dev.notification.background", project: nil, allowHeadlessExecution: true)
        guard engine.run(withEntrypoint: information.callbackName, libraryURI: information.callbackLibraryPath)
        else { return completion(.failure(BackgroundActionFailure.engineFailed)) }
        self.engine = engine
        engineDispatcher = dispatcher
        engineStartedAt = Date()
        Self.registeringBackgroundEngine = true
        Self.registrantCallback?(engine)
        if !engine.hasPlugin("NotificationDevPlugin"), let registrar = engine.registrar(forPlugin: "NotificationDevPlugin") {
            NotificationDevPlugin.register(with: registrar)
        }
        Self.registeringBackgroundEngine = false
        let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: engine.binaryMessenger)
        self.channel = channel
        waiters.append(completion)
        channel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "ready" else { return result(FlutterMethodNotImplemented) }
            result(nil)
            MainActor.assumeIsolated { self?.markReady(channel) }
        }
    }

    private func markReady(_ channel: FlutterMethodChannel) {
        guard channel === self.channel else { return }
        ready = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter(.success(channel)) }
    }

    private func stop() {
        channel?.setMethodCallHandler(nil)
        engine?.destroyContext()
        engine = nil
        channel = nil
        ready = false
        engineDispatcher = 0
        let pending = waiters
        waiters = []
        for waiter in pending { waiter(.failure(BackgroundActionFailure.engineFailed)) }
    }
}

enum BackgroundActionFailure: Error {
    case dispatcherNotFound, engineFailed, dart(String)
}

/// Resumes a continuation once with the first result, even one that arrives before it is attached.
@MainActor
private final class Completion {
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    var finished: Bool { result != nil }

    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        if let result { continuation.resume(with: result) } else { self.continuation = continuation }
    }

    func finish(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(with: result)
        continuation = nil
    }
}
