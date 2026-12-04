// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Conductor",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "cond", targets: ["cond"]),
        .executable(name: "ConductorOffice", targets: ["ConductorOffice"]),
    ],
    targets: [
        .target(name: "ConductorCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "cond", dependencies: ["ConductorCore"]),
        .executableTarget(name: "ConductorOffice", dependencies: ["ConductorCore"]),
    ]
)
