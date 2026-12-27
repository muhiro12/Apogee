// swift-tools-version: 6.2

import PackageDescription

// Swift Log 1.17 introduced @nonexhaustive, which requires Swift 6.2.3.
// A consumer resolves its own graph independently of our Package.resolved.
#if compiler(<6.2.3)
let swiftLogVersions: Range<Version> = "1.5.0"..<"1.17.0"
#else
let swiftLogVersions: Range<Version> = "1.5.0"..<"2.0.0"
#endif

let package = Package(
    name: "Apogee",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "ApogeeCore",
            targets: ["ApogeeCore"]
        ),
        .executable(
            name: "apogee",
            targets: ["apogee"]
        ),
        .plugin(
            name: "ApogeeCommandPlugin",
            targets: ["ApogeeCommandPlugin"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-crypto", "3.0.0"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-http-types", from: "1.0.2"),
        .package(url: "https://github.com/apple/swift-log.git", swiftLogVersions),
        .package(url: "https://github.com/apple/swift-openapi-runtime", from: "1.13.0"),
        .package(url: "https://github.com/apple/swift-openapi-urlsession", from: "1.0.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", .upToNextMinor(from: "0.12.1")),
    ],
    targets: [
        .target(
            name: "AppStoreConnectGenerated",
            dependencies: [
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
        .target(
            name: "ApogeeCore",
            dependencies: [
                "AppStoreConnectGenerated",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
        .executableTarget(
            name: "apogee",
            dependencies: [
                "ApogeeCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/ApogeeCLI",
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
            plugins: [.plugin(name: "ApogeeBuildInfo")]
        ),
        .plugin(
            name: "ApogeeBuildInfo",
            capability: .buildTool()
        ),
        .plugin(
            name: "ApogeeCommandPlugin",
            capability: .command(
                intent: .custom(
                    verb: "apogee",
                    description: "Run the Apogee release automation command line tool."
                ),
                permissions: [
                    .allowNetworkConnections(
                        scope: .all(),
                        reason: "Apogee reads and writes App Store Connect API resources."
                    ),
                ]
            ),
            dependencies: [
                "apogee",
            ]
        ),
        .testTarget(
            name: "ApogeeCoreTests",
            dependencies: [
                "ApogeeCore",
                "apogee",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            ],
            exclude: [
                "Fixtures",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
    ]
)
