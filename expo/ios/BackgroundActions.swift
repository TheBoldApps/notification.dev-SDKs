import Foundation
import NotificationDev

/// Runs JavaScript `NotificationDev.onBackgroundAction` handlers for taps on buttons with
/// `opensApp: false`. iOS launches the app in the background for these taps, so React Native starts
/// as usual; taps are buffered until JavaScript reports `backgroundActionHandlerReady`, then emitted
/// as `backgroundAction` events. JavaScript answers with `completeBackgroundAction`.
@MainActor
enum BackgroundActionBridge {
  /// Just under the SDK's limit (`NotificationDev.backgroundActionTimeLimit`, 25 s from the tap),
  /// so this bridge always resumes even if the SDK abandons the handler.
  static let timeLimit: TimeInterval = NotificationDev.backgroundActionTimeLimit - 0.5

  private struct Request: Encodable {
    let id: String
    let json: String
    /// Epoch milliseconds until which JavaScript waits for a late handler registration.
    let deadline: Int64
  }

  private final class Pending {
    let request: String
    let continuation: CheckedContinuation<Void, Error>
    /// The module (JavaScript runtime) the request was emitted to; nil while buffered.
    var emittedTo: ObjectIdentifier?
    init(request: String, continuation: CheckedContinuation<Void, Error>) {
      self.request = request
      self.continuation = continuation
    }
  }

  private static var pending: [String: Pending] = [:]
  private static var order: [String] = []
  private static weak var module: NotificationDevModule?

  private static let enabledKey = "dev.notification.expo.backgroundActionHandlerEnabled"

  /// Called in `didFinishLaunching`: installs the SDK handler only if JavaScript registered one on an
  /// earlier launch, so apps that never use it don't hold a background task for every tap.
  static func installIfEnabled() {
    install(UserDefaults.standard.bool(forKey: enabledKey))
  }

  /// Called by JavaScript `onBackgroundAction`; remembered for the next cold start.
  static func setEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: enabledKey)
    install(enabled)
  }

  private static func install(_ enabled: Bool) {
    if enabled {
      NotificationDev.onBackgroundAction = { event in try await BackgroundActionBridge.handle(event) }
    } else {
      NotificationDev.onBackgroundAction = nil
    }
  }

  /// Set as `NotificationDev.onBackgroundAction` while JavaScript has a handler.
  static func handle(_ event: NotificationActionEvent) async throws {
    let id = UUID().uuidString
    let start = min(event.occurredAt, Date())
    let deadline = start.addingTimeInterval(timeLimit)
    let request = try encode(Request(
      id: id, json: try encode(event), deadline: Int64((deadline.timeIntervalSince1970 * 1000).rounded())))
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        pending[id] = Pending(request: request, continuation: continuation)
        order.append(id)
        flush()
        let delay = max(0, deadline.timeIntervalSinceNow)
        Task { @MainActor in
          try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
          finish(id, .failure(CancellationError())) // the SDK reports this as BACKGROUND_ACTION_TIMEOUT
        }
      }
    } onCancel: {
      // The SDK cancels the handler when its own limit passes.
      Task { @MainActor in finish(id, .failure(CancellationError())) }
    }
  }

  /// JavaScript listens for `backgroundAction` events in `module`'s runtime.
  static func ready(_ module: NotificationDevModule) {
    self.module = module
    flush()
  }

  static func detach(_ module: NotificationDevModule) {
    if self.module === module { self.module = nil }
  }

  /// JavaScript finished request `id`; `error` is nil on success. Unknown or late ids are ignored.
  static func complete(_ id: String, error: String?) {
    finish(id, error.map { .failure(BackgroundActionError.failed($0)) } ?? .success(()))
  }

  /// Emits requests not yet sent to the current runtime, including ones a reloaded runtime lost.
  private static func flush() {
    guard let module else { return }
    let target = ObjectIdentifier(module)
    for id in order {
      guard let request = pending[id], request.emittedTo != target else { continue }
      request.emittedTo = target
      module.emitBackgroundAction(request.request)
    }
  }

  private static func finish(_ id: String, _ result: Result<Void, Error>) {
    guard let request = pending.removeValue(forKey: id) else { return }
    order.removeAll { $0 == id }
    request.continuation.resume(with: result)
  }
}

enum BackgroundActionError: LocalizedError {
  case failed(String)

  var errorDescription: String? {
    switch self {
    case .failed(let message): return message
    }
  }
}
