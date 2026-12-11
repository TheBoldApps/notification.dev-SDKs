// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NotificationDev",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "NotificationDev", targets: ["NotificationDev"]),
        .library(name: "NotificationDevActivityKit", targets: ["NotificationDevActivityKit"]),
        .library(name: "NotificationDevServiceExtension", targets: ["NotificationDevServiceExtension"]),
    ],
    targets: [
        .target(name: "NotificationDevCommunication", path: "ios/Sources/NotificationDevCommunication"),
        .target(name: "NotificationDevServiceExtension", dependencies: ["NotificationDevCommunication"], path: "ios/Sources/NotificationDevServiceExtension"),
        .target(name: "NotificationDevActivityKit", path: "ios/Sources/NotificationDevActivityKit"),
        .binaryTarget(
            name: "NotificationCore",
            url: "https://github.com/TheBoldApps/notification.dev-SDKs/releases/download/0.7.0/NotificationCore.xcframework.zip",
            checksum: "d15b3db38dd62ac8f1f960e66fec79f6308d6d1a798cbb90843b88dcacf06581"
        ),
        .target(
            name: "NotificationDev",
            dependencies: ["NotificationCore", "NotificationDevActivityKit", "NotificationDevCommunication"],
            path: "ios/Sources/NotificationDev"
        ),
        .testTarget(
            name: "NotificationDevTests",
            dependencies: ["NotificationDev", "NotificationDevServiceExtension"],
            path: "ios/Tests/NotificationDevTests"
        ),
    ]
)
