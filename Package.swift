// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OpenOatsExtras",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0")],
    targets: [.executableTarget(name: "OpenOatsExtras", dependencies: [.product(name: "Sparkle", package: "Sparkle")], path: "Sources/OpenOatsExtras",
                                // Sparkle.framework sits beside the binary in .build and in Contents/Frameworks in the app.
                                linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path",
                                                               "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])])]
)
