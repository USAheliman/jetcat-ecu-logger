// swift-tools-version:5.9
// The iPhone app's flight store, backups and zip code as a package, so it can be unit-tested
// on a Mac with `swift test` (GitHub's macOS runner). The app compiles the same files.
import PackageDescription

let package = Package(
    name: "JetCatCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    targets: [
        .target(name: "JetCatCore", path: "Sources/JetCatCore"),
        .testTarget(name: "JetCatCoreTests", dependencies: ["JetCatCore"], path: "Tests/JetCatCoreTests"),
    ]
)
