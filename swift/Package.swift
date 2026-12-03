// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Dictator",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Dictator", targets: ["Dictator"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.10.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "Dictator",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/Dictator",
            exclude: ["Info.plist"]
        ),
        .testTarget(
            name: "DictatorTests",
            dependencies: ["Dictator"],
            path: "Tests/DictatorTests"
        ),
    ]
)
