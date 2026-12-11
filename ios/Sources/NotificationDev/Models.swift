import NotificationDevCommunication
import Foundation
@_exported import NotificationDevActivityKit

public enum ApnsEnvironment: String, Codable, Sendable {
    case sandbox, production
}

public struct SdkConfig: Equatable, Sendable {
    public let projectId: String
    public let baseURL: URL
    public var allowHTTP: Bool
    public var loggingEnabled: Bool
    public var displayInForeground: Bool
    public var apnsEnvironment: ApnsEnvironment?

    public init(
        projectId: String, baseURL: URL = URL(string: "https://app.notification.dev/")!,
        allowHTTP: Bool = false,
        loggingEnabled: Bool = false, displayInForeground: Bool = true,
        apnsEnvironment: ApnsEnvironment? = nil
    ) {
        self.projectId = projectId
        self.baseURL = baseURL
        self.allowHTTP = allowHTTP
        self.loggingEnabled = loggingEnabled
        self.displayInForeground = displayInForeground
        self.apnsEnvironment = apnsEnvironment
    }
}

public enum TagValue: Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case number(Double)

    var json: JSONValue {
        switch self {
        case .string(let v): return .string(v)
        case .bool(let v): return .bool(v)
        case .number(let v): return .number(v)
        }
    }
}

public struct SdkError: Error, Codable, Equatable, Sendable, LocalizedError {
    public let code: String
    public let message: String
    public var errorDescription: String? { message }
}

public struct EmailSubscription: Codable, Equatable, Sendable {
    public let address: String
    public let optedIn: Bool
    public let suppressed: Bool
}

public struct UserProperties: Codable, Equatable, Sendable {
    public let email: EmailSubscription?
    public let tags: [String: JSONValue]
}

public enum Availability: String, Codable, Sendable {
    case loading = "LOADING"
    case available = "AVAILABLE"
    case unavailable = "UNAVAILABLE"
}

public struct PushRegistration: Codable, Equatable, Sendable {
    public let status: String
    public let errorCode: String?
    public let updatedAt: String?
}

public struct PushPermissionStatus: Codable, Equatable, Sendable {
    public let areNotificationsEnabled: Bool
}

/// Returns the signed-in user's identity token for an external ID, or nil when there is none.
public typealias IdentityTokenProvider = @MainActor (String) async throws -> String?

public struct SdkState: Codable, Equatable, Sendable {
    public let availability: Availability
    public let user: UserProperties
    public let installationId: String?
    public let associationId: String?
    public let externalId: String?
    public let lastSyncedAt: Int64?
    public let syncing: Bool
    public let hasPendingChanges: Bool
    public let pushOptedIn: Bool
    public let pushRegistration: PushRegistration
    public let permission: PushPermissionStatus
    public let lastError: SdkError?
    public let identityChangePending: Bool
    public let pushTokenRegistered: Bool
    /// Whether the backend verified the current login: "none", "verified" or "asserted".
    public internal(set) var identityVerification: String?
}

public struct NotificationPayload: Codable, Equatable, Sendable {
    public let version: Int
    public let deliveryId: String
    public let associationId: String
    public let expiresAt: Int64
    public let title: String
    public let body: String
    public let data: [String: JSONValue]
    public let deepLink: String?
    public let collapseId: String?
    public let threadId: String?
    public let ttlSeconds: Int?
    public let priority: String?
    public let ios: IosNotificationOptions?
    public let android: AndroidNotificationOptions?
    public let communication: CommunicationMessage?
    public let imageUrl: String?
    public let contentAvailable: Bool?
    /// Buttons in display order (at most 4); empty when the push has none. Malformed entries are dropped.
    public let actions: [NotificationAction]
    enum CodingKeys: String, CodingKey { case version, deliveryId, associationId, expiresAt, title, body, data, deepLink, collapseId, threadId, ttlSeconds, priority, ios, android, communication, imageUrl, contentAvailable, actions }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        deliveryId = try values.decode(String.self, forKey: .deliveryId)
        associationId = try values.decode(String.self, forKey: .associationId)
        expiresAt = try values.decode(Int64.self, forKey: .expiresAt)
        title = try values.decode(String.self, forKey: .title)
        body = try values.decode(String.self, forKey: .body)
        data = try values.decode([String: JSONValue].self, forKey: .data)
        deepLink = try values.decodeIfPresent(String.self, forKey: .deepLink)
        collapseId = try values.decodeIfPresent(String.self, forKey: .collapseId)
        threadId = try values.decodeIfPresent(String.self, forKey: .threadId)
        ttlSeconds = try values.decodeIfPresent(Int.self, forKey: .ttlSeconds)
        priority = try values.decodeIfPresent(String.self, forKey: .priority)
        ios = try values.decodeIfPresent(IosNotificationOptions.self, forKey: .ios)
        android = try values.decodeIfPresent(AndroidNotificationOptions.self, forKey: .android)
        communication = try? values.decode(CommunicationMessage.self, forKey: .communication)
        imageUrl = try values.decodeIfPresent(String.self, forKey: .imageUrl)
        contentAvailable = try values.decodeIfPresent(Bool.self, forKey: .contentAvailable)
        let decoded = (try? values.decodeIfPresent([LossyAction].self, forKey: .actions))?.compactMap(\.value) ?? []
        let valid = Set(NotificationActionCategories.sanitized(decoded.map(\.categoryButton)).map(\.id))
        var seen = Set<String>()
        actions = decoded.filter { valid.contains($0.id) && seen.insert($0.id).inserted }
    }

    /// The button with this id, if the notification has one.
    public func action(_ id: String) -> NotificationAction? { actions.first { $0.id == id } }

}

public struct NotificationEvent: Codable, Equatable, Sendable {
    public let notification: NotificationPayload
}

/// A tap awaiting app routing. Body taps have `interactionId` `open:<deliveryId>` and a nil `actionId`;
/// taps on buttons that open the app have `action:<deliveryId>:<actionId>`.
public struct NotificationOpen: Codable, Equatable, Sendable, Identifiable {
    public let interactionId: String
    public let notification: NotificationPayload
    public let openedAt: Int64
    /// The tapped button's id, or nil for a tap on the notification itself.
    public let actionId: String?
    public var id: String { interactionId }
    /// The tapped button, or nil for a tap on the notification itself.
    public var action: NotificationAction? { actionId.flatMap(notification.action) }
    /// Where to route: the tapped button's `deepLink` if it has one, otherwise the notification's.
    public var deepLink: String? { action?.deepLink ?? notification.deepLink }
}

/// A notification button. Titles are already localized by the backend.
public struct NotificationAction: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    /// Used only when `opensApp` is true.
    public let deepLink: String?
    /// True brings the app to the foreground and adds a pending open. False runs
    /// `NotificationDev.onBackgroundAction` without opening the app.
    public let opensApp: Bool
    /// Shown in red.
    public let destructive: Bool
    /// iOS asks the user to unlock the device before the action runs.
    public let requiresUnlock: Bool

    enum CodingKeys: String, CodingKey { case id, title, deepLink, opensApp, destructive, requiresUnlock }

    public init(
        id: String, title: String, deepLink: String? = nil, opensApp: Bool = true,
        destructive: Bool = false, requiresUnlock: Bool = false
    ) {
        self.id = id
        self.title = title
        self.deepLink = deepLink
        self.opensApp = opensApp
        self.destructive = destructive
        self.requiresUnlock = requiresUnlock
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        deepLink = try values.decodeIfPresent(String.self, forKey: .deepLink)
        opensApp = try values.decodeIfPresent(Bool.self, forKey: .opensApp) ?? true
        destructive = try values.decodeIfPresent(Bool.self, forKey: .destructive) ?? false
        requiresUnlock = try values.decodeIfPresent(Bool.self, forKey: .requiresUnlock) ?? false
    }

    var categoryButton: NotificationActionCategories.Button {
        .init(id: id, title: title, opensApp: opensApp, destructive: destructive, requiresUnlock: requiresUnlock)
    }
}

private struct LossyAction: Decodable {
    let value: NotificationAction?
    init(from decoder: Decoder) throws { value = try? NotificationAction(from: decoder) }
}

/// A recorded button tap, passed to `NotificationDev.onBackgroundAction` for buttons with `opensApp` false.
public struct NotificationActionEvent: Codable, Equatable, Sendable {
    /// Always one of `notification.actions`.
    public let actionId: String
    public let deliveryId: String
    public let notification: NotificationPayload
    /// When the SDK recorded the tap; encoded as epoch milliseconds, like the core.
    public let occurredAt: Date

    enum CodingKeys: String, CodingKey { case actionId, deliveryId, notification, occurredAt }

    public init(actionId: String, deliveryId: String, notification: NotificationPayload, occurredAt: Date) {
        self.actionId = actionId
        self.deliveryId = deliveryId
        self.notification = notification
        self.occurredAt = occurredAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        actionId = try values.decode(String.self, forKey: .actionId)
        deliveryId = try values.decode(String.self, forKey: .deliveryId)
        notification = try values.decode(NotificationPayload.self, forKey: .notification)
        occurredAt = Date(timeIntervalSince1970: TimeInterval(try values.decode(Int64.self, forKey: .occurredAt)) / 1000)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(actionId, forKey: .actionId)
        try values.encode(deliveryId, forKey: .deliveryId)
        try values.encode(notification, forKey: .notification)
        try values.encode(Int64((occurredAt.timeIntervalSince1970 * 1000).rounded()), forKey: .occurredAt)
    }

    /// The tapped button.
    public var action: NotificationAction? { notification.action(actionId) }
}

public struct IosNotificationOptions: Codable, Equatable, Sendable {
    public let hasSound: Bool

    enum CodingKeys: String, CodingKey {
        case sound, badge, interruptionLevel, mutableContent, subtitle
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hasSound = values.contains(.sound)
        sound = try values.decodeIfPresent(String.self, forKey: .sound)
        badge = try values.decodeIfPresent(Int.self, forKey: .badge)
        interruptionLevel = try values.decodeIfPresent(String.self, forKey: .interruptionLevel)
        mutableContent = try values.decodeIfPresent(Bool.self, forKey: .mutableContent)
        subtitle = try values.decodeIfPresent(String.self, forKey: .subtitle)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if hasSound {
            if let sound { try values.encode(sound, forKey: .sound) }
            else { try values.encodeNil(forKey: .sound) }
        }
        try values.encodeIfPresent(badge, forKey: .badge)
        try values.encodeIfPresent(interruptionLevel, forKey: .interruptionLevel)
        try values.encodeIfPresent(mutableContent, forKey: .mutableContent)
        try values.encodeIfPresent(subtitle, forKey: .subtitle)
    }

    public let sound: String?
    public let badge: Int?
    public let interruptionLevel: String?
    public let mutableContent: Bool?
    public let subtitle: String?
}

public struct AndroidNotificationOptions: Codable, Equatable, Sendable {
    public let channelId: String?
    public let groupKey: String?
    public let groupSummary: String?
}
