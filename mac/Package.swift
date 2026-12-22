// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WorkspaceCapture",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "WorkspaceCapture"),
        .testTarget(name: "WorkspaceCaptureTests", dependencies: ["WorkspaceCapture"]),
        .executableTarget(name: "WorkspaceSkydive"),
        .testTarget(name: "WorkspaceSkydiveTests", dependencies: ["WorkspaceSkydive"])
    ]
)
