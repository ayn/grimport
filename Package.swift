// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GRImport",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GRImportCore", targets: ["GRImportCore"]),
        .executable(name: "grimport-diag", targets: ["grimport-diag"])
    ],
    targets: [
        .target(name: "GRImportCore"),
        .executableTarget(name: "grimport-diag", dependencies: ["GRImportCore"]),
        .testTarget(name: "GRImportCoreTests", dependencies: ["GRImportCore"])
    ]
)
