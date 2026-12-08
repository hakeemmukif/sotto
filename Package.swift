// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The Command Line Tools ship a swift-testing framework that has to be named explicitly, because
// there is no `xctest` runner without Xcode (see test.sh). With Xcode selected the opposite holds:
// Xcode brings a matching Testing.framework, and forcing the CLT copy (a 2024 build) makes every
// @Test macro expansion fail on missing `__TestContentRecord` types — measured 2026-12-07 with Xcode's
// Swift 6.2.3. test.sh sets SOTTO_CLT_TESTING=1 only when `xcode-select -p` is the CLT.
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let useCLTTesting = ProcessInfo.processInfo.environment["SOTTO_CLT_TESTING"] == "1"

let package = Package(
    name: "Sotto",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Sotto",
            path: "Sources/Sotto",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .testTarget(
            name: "SottoTests",
            dependencies: ["Sotto"],
            path: "Tests/SottoTests",
            swiftSettings: useCLTTesting ? [.unsafeFlags(["-F", cltFrameworks])] : [],
            linkerSettings: useCLTTesting ? [
                .unsafeFlags([
                    "-F", cltFrameworks,
                    "-Xlinker", "-rpath", "-Xlinker", cltFrameworks,
                    "-Xlinker", "-rpath", "-Xlinker", "/Library/Developer/CommandLineTools/Library/Developer/usr/lib",
                ])
            ] : []
        ),
    ]
)
