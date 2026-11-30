// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WattMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "WattMacCore", targets: ["WattMacCore"]),
        .executable(name: "WattMac", targets: ["WattMac"])
    ],
    targets: [
        .target(
            name: "WattMacCore",
            path: "Sources/WattMacCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .executableTarget(
            name: "WattMac",
            dependencies: ["WattMacCore"],
            path: "Sources/WattMac",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "WattMacCoreTests",
            dependencies: ["WattMacCore"],
            path: "Tests/WattMacCoreTests"
        )
    ]
)
