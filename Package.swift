// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MeetingShots",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "MeetingShots", path: "Sources/MeetingShots")]
)
