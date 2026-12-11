import Intents
import UserNotifications
import XCTest

@testable import NotificationDev
@testable import NotificationDevCommunication
@testable import NotificationDevServiceExtension

private typealias Button = NotificationActionCategories.Button

private let actionsJSON = """
    [{"id":"track","title":"Track order","deepLink":"example://orders/1/tracking"},
     {"id":"cancel","title":"Cancel order","opensApp":false,"destructive":true,"requiresUnlock":true}]
    """

private func payloadJSON(actions: String? = actionsJSON) -> String {
    """
    {"version":1,"deliveryId":"delivery","associationId":"association","expiresAt":4102444800000,
    "title":"Title","body":"Body","data":{},"deepLink":"example://orders/1"\(actions.map { ",\"actions\":\($0)" } ?? "")}
    """
}

private func payloadValue(actions: String? = actionsJSON) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(payloadJSON(actions: actions).utf8))
}

private func userInfo(actions: [[String: Any]]? = nil) -> [AnyHashable: Any] {
    var envelope: [String: Any] = [
        "version": 1, "deliveryId": "delivery", "associationId": "association",
        "expiresAt": NSNumber(value: Int64(Date().timeIntervalSince1970 * 1000) + 600_000),
        "title": "Title", "body": "Body", "data": [String: Any](),
    ]
    if let actions { envelope["actions"] = actions }
    return ["notification_dev": envelope]
}

private let fixtureActions: [[String: Any]] = [
    ["id": "track", "title": "Track order"],
    ["id": "cancel", "title": "Cancel order", "opensApp": false, "destructive": true, "requiresUnlock": true],
]

final class NotificationActionModelTests: XCTestCase {
    func testPayloadDecodesActionsWithDefaults() throws {
        let payload = try JSONDecoder().decode(NotificationPayload.self, from: Data(payloadJSON().utf8))
        XCTAssertEqual(payload.actions.map(\.id), ["track", "cancel"])
        XCTAssertEqual(payload.actions[0], NotificationAction(id: "track", title: "Track order", deepLink: "example://orders/1/tracking"))
        XCTAssertTrue(payload.actions[0].opensApp)
        XCTAssertFalse(payload.actions[0].destructive)
        XCTAssertFalse(payload.actions[0].requiresUnlock)
        XCTAssertEqual(payload.action("cancel"), NotificationAction(
            id: "cancel", title: "Cancel order", opensApp: false, destructive: true, requiresUnlock: true))
        let encoded = try JSONEncoder().encode(payload)
        XCTAssertEqual(try JSONDecoder().decode(NotificationPayload.self, from: encoded), payload)
    }

    func testPayloadWithoutOrWithMalformedActionsStillDecodes() throws {
        XCTAssertEqual(try JSONDecoder().decode(NotificationPayload.self, from: Data(payloadJSON(actions: nil).utf8)).actions, [])
        XCTAssertEqual(try JSONDecoder().decode(NotificationPayload.self, from: Data(payloadJSON(actions: "\"bad\"").utf8)).actions, [])
        let mixed = """
            [{"id":"Bad Id","title":"x"},{"id":"a","title":" "},{"id":"b","title":"B","opensApp":"no"},{"title":"no id"},
             {"id":"c","title":"C"},{"id":"c","title":"Duplicate"},{"id":"d","title":"D"},{"id":"e","title":"E"},
             {"id":"f","title":"F"},{"id":"g","title":"G"}]
            """
        let payload = try JSONDecoder().decode(NotificationPayload.self, from: Data(payloadJSON(actions: mixed).utf8))
        XCTAssertEqual(payload.actions.map(\.id), ["c", "d", "e", "f"])
        XCTAssertEqual(payload.actions[0].title, "C")
    }

    func testOpensDecodeOptionalActionId() throws {
        let body = "{\"interactionId\":\"open:delivery\",\"openedAt\":1,\"notification\":\(payloadJSON())}"
        let button = "{\"interactionId\":\"action:delivery:track\",\"openedAt\":2,\"actionId\":\"track\",\"notification\":\(payloadJSON())}"
        let opens = try JSONDecoder().decode([NotificationOpen].self, from: Data("[\(body),\(button)]".utf8))
        XCTAssertNil(opens[0].actionId)
        XCTAssertNil(opens[0].action)
        XCTAssertEqual(opens[0].deepLink, "example://orders/1")
        XCTAssertEqual(opens[1].actionId, "track")
        XCTAssertEqual(opens[1].action?.title, "Track order")
        XCTAssertEqual(opens[1].deepLink, "example://orders/1/tracking")
    }

    func testActionEventDecodesCoreJSON() throws {
        let json = "{\"actionId\":\"cancel\",\"deliveryId\":\"delivery\",\"notification\":\(payloadJSON()),\"occurredAt\":1765400000123}"
        let event = try JSONDecoder().decode(NotificationActionEvent.self, from: Data(json.utf8))
        XCTAssertEqual(event.actionId, "cancel")
        XCTAssertEqual(event.deliveryId, "delivery")
        XCTAssertEqual(event.occurredAt, Date(timeIntervalSince1970: 1_765_400_000.123))
        XCTAssertEqual(event.action?.opensApp, false)
        XCTAssertEqual(try JSONDecoder().decode(NotificationActionEvent.self, from: JSONEncoder().encode(event)), event)
        XCTAssertNil(try JSONDecoder().decode(NotificationActionEvent?.self, from: Data("null".utf8)))
    }
}

final class NotificationActionCategoryTests: XCTestCase {
    func testCategoryIdIsStableAndDependsOnEveryVisibleField() {
        let buttons = [Button(id: "track", title: "Track order"),
                       Button(id: "cancel", title: "Cancel order", opensApp: false, destructive: true, requiresUnlock: true)]
        // Pinned: the id must not change across launches, processes or SDK versions.
        XCTAssertEqual(NotificationActionCategories.identifier(for: buttons), "ndev.a15f8c2dacbe4bdfecced9cda8b5f3df")
        XCTAssertEqual(NotificationActionCategories.identifier(for: NotificationActionCategories.buttons(from: userInfo(actions: fixtureActions))),
                       "ndev.a15f8c2dacbe4bdfecced9cda8b5f3df")
        XCTAssertNil(NotificationActionCategories.identifier(for: []))
        let variants = [
            [buttons[1], buttons[0]],
            [Button(id: "track", title: "Track"), buttons[1]],
            [Button(id: "track", title: "Track order", destructive: true), buttons[1]],
            [Button(id: "track", title: "Track order", opensApp: false), buttons[1]],
            [Button(id: "track", title: "Track order", requiresUnlock: true), buttons[1]],
            [Button(id: "trac", title: "kTrack order"), buttons[1]],
        ]
        let ids = Set(variants.compactMap(NotificationActionCategories.identifier(for:)))
        XCTAssertEqual(ids.count, variants.count)
        XCTAssertFalse(ids.contains("ndev.a15f8c2dacbe4bdfecced9cda8b5f3df"))
    }

    func testOptionsMapping() {
        XCTAssertEqual(NotificationActionCategories.options(for: Button(id: "a", title: "A")), [.foreground])
        XCTAssertEqual(NotificationActionCategories.options(for: Button(id: "a", title: "A", opensApp: false)), [])
        XCTAssertEqual(NotificationActionCategories.options(for: Button(id: "a", title: "A", opensApp: false, destructive: true)), [.destructive])
        XCTAssertEqual(NotificationActionCategories.options(for: Button(id: "a", title: "A", opensApp: false, requiresUnlock: true)), [.authenticationRequired])
        XCTAssertEqual(NotificationActionCategories.options(for: Button(id: "a", title: "A", destructive: true, requiresUnlock: true)),
                       [.foreground, .destructive, .authenticationRequired])
        let category = NotificationActionCategories.category(for: NotificationActionCategories.buttons(from: userInfo(actions: fixtureActions)))
        XCTAssertEqual(category?.actions.map(\.identifier), ["track", "cancel"])
        XCTAssertEqual(category?.actions.map(\.title), ["Track order", "Cancel order"])
        XCTAssertEqual(category?.actions.map(\.options), [[.foreground], [.destructive, .authenticationRequired]])
    }

    func testButtonsFromUserInfoDropInvalidEntries() {
        let raw: [[String: Any]] = [
            ["id": "ok", "title": "OK", "opensApp": NSNull()], ["id": "num", "title": "N", "opensApp": 0],
            ["id": "UPPER", "title": "U"], ["id": "ok", "title": "Again"], ["id": "x", "title": "X"],
            ["id": "y", "title": "Y"], ["id": "z", "title": "Z"], ["id": "w", "title": "W"],
        ]
        XCTAssertEqual(NotificationActionCategories.buttons(from: userInfo(actions: raw)).map(\.id), ["ok", "x", "y", "z"])
        XCTAssertEqual(NotificationActionCategories.buttons(from: userInfo()), [])
        XCTAssertEqual(NotificationActionCategories.buttons(from: ["other": 1]), [])
    }

    func testMergeKeepsAppCategoriesAndPrunesOldOnes() {
        func category(_ id: String) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id, actions: [], intentIdentifiers: [], options: [])
        }
        let app = [category("app.reply"), category("ndevlike")]
        let old = (0..<30).map { category(String(format: "ndev.%02d", $0)) }
        let adding = category("ndev.new")
        let merged = NotificationActionCategories.merge(
            existing: Set(app + old), adding: adding, inUse: ["ndev.29", "ndev.28"], limit: 20)
        let ids = Set(merged.map(\.identifier))
        XCTAssertTrue(ids.isSuperset(of: ["app.reply", "ndevlike", "ndev.new", "ndev.29", "ndev.28"]))
        XCTAssertEqual(ids.filter { $0.hasPrefix("ndev.") }.count, 20)
        // Replacing an existing category with the same id keeps one entry.
        let again = NotificationActionCategories.merge(existing: merged, adding: adding, inUse: [])
        XCTAssertEqual(again.filter { $0.identifier == "ndev.new" }.count, 1)
        XCTAssertTrue(Set(again.map(\.identifier)).isSuperset(of: ["app.reply", "ndevlike"]))
    }

    func testRegisterMergesReadsBackAndSkipsUnchangedWrites() async {
        let store = FakeCategoryStore()
        store.stored = [UNNotificationCategory(identifier: "app.reply", actions: [], intentIdentifiers: [], options: [])]
        let buttons = NotificationActionCategories.buttons(from: userInfo(actions: fixtureActions))
        let id = await NotificationActionCategories.register(buttons, store: store)
        XCTAssertEqual(id, "ndev.a15f8c2dacbe4bdfecced9cda8b5f3df")
        XCTAssertEqual(Set(store.stored.map(\.identifier)), ["app.reply", "ndev.a15f8c2dacbe4bdfecced9cda8b5f3df"])
        XCTAssertEqual(store.writes, 1)
        XCTAssertEqual(store.reads, 2)
        _ = await NotificationActionCategories.register(buttons, store: store)
        XCTAssertEqual(store.writes, 1)
        XCTAssertEqual(store.reads, 4)
        let none = await NotificationActionCategories.register([], store: store)
        XCTAssertNil(none)
    }

    func testRegisterCompletesAfterTimeoutWhenTheCenterHangs() async {
        let store = FakeCategoryStore()
        store.hang = true
        let started = Date()
        let id = await NotificationActionCategories.register([Button(id: "a", title: "A")], store: store, timeout: 0.2)
        XCTAssertNotNil(id)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}

final class NotificationActionExtensionTests: XCTestCase {
    private let expected = "ndev.a15f8c2dacbe4bdfecced9cda8b5f3df"

    private func service(_ store: FakeCategoryStore, protocols: [AnyClass] = []) -> NotificationDevServiceExtension.NotificationService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = protocols
        let service = NotificationDevServiceExtension.NotificationService(configuration: configuration)
        service.categoryStore = store
        return service
    }

    private func request(image: String? = nil, actions: [[String: Any]]? = fixtureActions) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Title"
        var info = userInfo(actions: actions)
        if let image, var envelope = info["notification_dev"] as? [String: Any] {
            envelope["imageUrl"] = image
            info["notification_dev"] = envelope
        }
        content.userInfo = info
        return UNNotificationRequest(identifier: "request", content: content, trigger: nil)
    }

    func testNoImageRegistersCategoryBeforeDelivering() async {
        let store = FakeCategoryStore()
        let done = expectation(description: "delivered")
        service(store).didReceive(request()) { [expected] content in
            XCTAssertEqual(content.categoryIdentifier, expected)
            XCTAssertTrue(store.stored.contains { $0.identifier == expected })
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }

    func testImageFailureStillSetsCategory() async {
        let store = FakeCategoryStore()
        let done = expectation(description: "delivered")
        let extensionService = service(store, protocols: [FailingImageProtocol.self])
        extensionService.didReceive(request(image: "https://failing.test/image.png")) { [expected] content in
            XCTAssertEqual(content.categoryIdentifier, expected)
            XCTAssertTrue(content.attachments.isEmpty)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }

    func testExpiryDeliversOnceWithCategoryEvenWhileRegistrationHangs() {
        for image in [nil, "https://stalled.test/image.png"] {
            let store = FakeCategoryStore()
            store.hang = true
            let extensionService = service(store, protocols: [StalledProtocol.self])
            extensionService.categoryTimeout = 60
            var results: [UNNotificationContent] = []
            extensionService.didReceive(request(image: image)) { results.append($0) }
            extensionService.serviceExtensionTimeWillExpire()
            extensionService.serviceExtensionTimeWillExpire()
            XCTAssertEqual(results.count, 1, "image: \(image ?? "none")")
            XCTAssertEqual(results.first?.categoryIdentifier, expected)
        }
    }

    func testRegistrationTimeoutStillDeliversWithCategory() async {
        let store = FakeCategoryStore()
        store.hang = true
        let extensionService = service(store)
        extensionService.categoryTimeout = 0.2
        let done = expectation(description: "delivered")
        extensionService.didReceive(request()) { [expected] content in
            XCTAssertEqual(content.categoryIdentifier, expected)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }

    func testWithoutActionsNothingIsRegistered() async {
        let store = FakeCategoryStore()
        let done = expectation(description: "delivered")
        service(store).didReceive(request(actions: nil)) { content in
            XCTAssertEqual(content.categoryIdentifier, "")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(store.reads, 0)
    }

    func testCommunicationEnrichmentKeepsCategory() {
        let original = UNMutableNotificationContent()
        original.body = "Hi"
        original.categoryIdentifier = expected
        original.userInfo = ["notification_dev": [
            "deliveryId": "d", "associationId": "a", "expiresAt": Int64(Date().timeIntervalSince1970 * 1000) + 600_000,
            "communication": ["sender": ["id": "p", "name": "Anna"], "conversationId": "t"],
        ]]
        var results: [UNNotificationContent] = []
        let operation = CommunicationEnrichment(content: original) { results.append($0) }
        operation.isCurrentAssociation = { _ in true }
        operation.donateInteraction = { _, completion in completion(nil) }
        operation.updateContent = { content, _ in
            let copy = content.mutableCopy() as! UNMutableNotificationContent
            copy.categoryIdentifier = ""
            return copy
        }
        operation.start()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.userInfo[CommunicationEnrichment.marker] as? Bool, true)
        XCTAssertEqual(results.first?.categoryIdentifier, expected)
    }
}

@MainActor
final class NotificationResponseRoutingTests: XCTestCase {
    override func tearDown() async throws {
        await MainActor.run { NotificationDev.onBackgroundAction = nil }
    }

    private func event(_ actionId: String) throws -> NotificationActionEvent {
        try JSONDecoder().decode(NotificationActionEvent.self, from: Data(
            "{\"actionId\":\"\(actionId)\",\"deliveryId\":\"delivery\",\"notification\":\(payloadJSON()),\"occurredAt\":1}".utf8))
    }

    func testRoutes() throws {
        let payload = try payloadValue()
        XCTAssertEqual(NotificationResponseRoute.route(actionIdentifier: UNNotificationDismissActionIdentifier, payload: payload), .dismiss)
        XCTAssertEqual(NotificationResponseRoute.route(actionIdentifier: UNNotificationDefaultActionIdentifier, payload: payload), .open)
        guard case .action(let track) = NotificationResponseRoute.route(actionIdentifier: "track", payload: payload) else {
            return XCTFail("Expected an action")
        }
        XCTAssertTrue(track.opensApp)
        guard case .action(let cancel) = NotificationResponseRoute.route(actionIdentifier: "cancel", payload: payload) else {
            return XCTFail("Expected an action")
        }
        XCTAssertFalse(cancel.opensApp)
        XCTAssertEqual(NotificationResponseRoute.route(actionIdentifier: "unknown", payload: payload), .open)
        XCTAssertEqual(NotificationResponseRoute.route(actionIdentifier: "track", payload: .null), .open)
        XCTAssertTrue(NotificationDev.isBackgroundAction(actionIdentifier: "cancel", userInfo: userInfo(actions: fixtureActions)))
        XCTAssertFalse(NotificationDev.isBackgroundAction(actionIdentifier: "track", userInfo: userInfo(actions: fixtureActions)))
        XCTAssertFalse(NotificationDev.isBackgroundAction(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: userInfo(actions: fixtureActions)))
    }

    private func respond(
        _ identifier: String, event: NotificationActionEvent?, outcome: BackgroundActions.Outcome = .completed
    ) async throws -> (calls: [String], background: [String], errors: [String]) {
        var calls: [String] = []
        var background: [String] = []
        var errors: [String] = []
        let route = NotificationResponseRoute.route(actionIdentifier: identifier, payload: try payloadValue())
        await NotificationResponses.respond(
            route, deadline: Date().addingTimeInterval(5),
            open: { calls.append("open") },
            action: { calls.append("action:\($0)"); return event },
            runBackground: { event, _ in background.append(event.actionId); return outcome },
            report: { errors.append(($0 as? SdkError)?.code ?? "?") })
        return (calls, background, errors)
    }

    func testDefaultOpensAndDismissDoesNothing() async throws {
        let opened = try await respond(UNNotificationDefaultActionIdentifier, event: nil)
        XCTAssertEqual(opened.calls, ["open"])
        XCTAssertEqual(opened.background, [])
        let dismissed = try await respond(UNNotificationDismissActionIdentifier, event: nil)
        XCTAssertEqual(dismissed.calls, [])
    }

    func testBackgroundButtonRecordsThenRunsHandler() async throws {
        let result = try await respond("cancel", event: try event("cancel"))
        XCTAssertEqual(result.calls, ["action:cancel"])
        XCTAssertEqual(result.background, ["cancel"])
        XCTAssertEqual(result.errors, [])
        let failed = try await respond("cancel", event: try event("cancel"), outcome: .failed)
        XCTAssertEqual(failed.errors, ["BACKGROUND_ACTION_FAILED"])
        let late = try await respond("cancel", event: try event("cancel"), outcome: .timedOut)
        XCTAssertEqual(late.errors, ["BACKGROUND_ACTION_TIMEOUT"])
        let unset = try await respond("cancel", event: try event("cancel"), outcome: .unhandled)
        XCTAssertEqual(unset.errors, ["BACKGROUND_ACTION_UNHANDLED"])
    }

    func testForegroundButtonAndRepeatTapDoNotRunHandler() async throws {
        let foreground = try await respond("track", event: try event("track"))
        XCTAssertEqual(foreground.calls, ["action:track"])
        XCTAssertEqual(foreground.background, [])
        let repeated = try await respond("cancel", event: nil)
        XCTAssertEqual(repeated.calls, ["action:cancel"])
        XCTAssertEqual(repeated.background, [])
    }

    func testHandlerSetLaterIsAwaited() async throws {
        let tap = try event("cancel")
        let received = ActionRecorder()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            NotificationDev.onBackgroundAction = { await received.append($0.actionId) }
        }
        let outcome = await BackgroundActions.run(tap, until: Date().addingTimeInterval(5))
        XCTAssertEqual(outcome, .completed)
        let ids = await received.ids
        XCTAssertEqual(ids, ["cancel"])
    }

    func testHandlerOutcomes() async throws {
        let tap = try event("cancel")
        let unhandled = await BackgroundActions.run(tap, until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(unhandled, .unhandled)
        NotificationDev.onBackgroundAction = { _ in throw URLError(.badServerResponse) }
        let failed = await BackgroundActions.run(tap, until: Date().addingTimeInterval(5))
        XCTAssertEqual(failed, .failed)
        NotificationDev.onBackgroundAction = { _ in throw CancellationError() }
        let ownDeadline = await BackgroundActions.run(tap, until: Date().addingTimeInterval(5))
        XCTAssertEqual(ownDeadline, .timedOut)
        let cancelled = ActionRecorder()
        NotificationDev.onBackgroundAction = { _ in
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { await cancelled.append("cancelled") }
        }
        let started = Date()
        let timedOut = await BackgroundActions.run(tap, until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(timedOut, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        let ids = await cancelled.ids
        XCTAssertEqual(ids, ["cancelled"])
    }
}

private actor ActionRecorder {
    private(set) var ids: [String] = []
    func append(_ id: String) { ids.append(id) }
}

final class FakeCategoryStore: NotificationCategoryStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _stored: Set<UNNotificationCategory> = []
    private(set) var reads = 0
    private(set) var writes = 0
    var hang = false
    var delivered: Set<String> = []

    var stored: Set<UNNotificationCategory> {
        get { lock.lock(); defer { lock.unlock() }; return _stored }
        set { lock.lock(); _stored = newValue; lock.unlock() }
    }

    func categories(_ completion: @escaping @Sendable (Set<UNNotificationCategory>) -> Void) {
        lock.lock(); reads += 1; let value = _stored; let hang = hang; lock.unlock()
        if !hang { DispatchQueue.global().async { completion(value) } }
    }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        lock.lock(); writes += 1; _stored = categories; lock.unlock()
    }

    func deliveredCategoryIdentifiers(_ completion: @escaping @Sendable (Set<String>) -> Void) {
        lock.lock(); let value = delivered; let hang = hang; lock.unlock()
        if !hang { DispatchQueue.global().async { completion(value) } }
    }
}

private final class FailingImageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "failing.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class StalledProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stalled.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
