// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Luot",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LuotCore", targets: ["LuotCore"]),
        .executable(name: "luot", targets: ["luot"]),
        .executable(name: "luot-host", targets: ["luot-host"]),
    ],
    targets: [
        .target(name: "LuotCore"),
        .executableTarget(name: "luot", dependencies: ["LuotCore"]),
        .executableTarget(name: "luot-host", dependencies: ["LuotCore"]),
        .testTarget(name: "LuotCoreTests", dependencies: ["LuotCore"]),
    ]
)
