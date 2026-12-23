// swift-tools-version:6.0
import Foundation
import PackageDescription

// A version tag resolves to the prebuilt XCFrameworks from that tag's GitHub release;
// `main` always builds from source. The release workflow fills this in on the tagged
// commit only, so it stays `nil` on every branch.
// Set PV_BUILD_FROM_SOURCE=1 to build a tagged version from source instead.
let binaryRelease: (version: String, checksums: [String: String])? = ("2.0.3", ["ContinuityKit": "0c0c362ca6b8e31f23cddb6292a14ab57e1a780a7b172986788a473b7aa5a593", "ContinuityKitTesting": "5a36617a6e887b9a1813965e063830b00993f21da415d258ebd5304c62e5ebdc", "ContinuityRemoteLibrary": "5585bf694c9cc9b11829ade2df3b09b5fc68e521743ac634dda5dcdcbd3b586b"])

let environment = ProcessInfo.processInfo.environment
let buildFromSource = binaryRelease == nil || environment["PV_BUILD_FROM_SOURCE"] != nil
// The release workflow builds the frameworks it publishes from dynamic products, one
// module at a time, and names the ones already built so later modules link them
// instead of compiling them in again.
let buildingRelease = environment["PV_XCFRAMEWORK_BUILD"] != nil
let libraryType: Product.Library.LibraryType? = buildingRelease ? .dynamic : nil
let prebuilt = Set((environment["PV_XCFRAMEWORK_PREBUILT"] ?? "").split(separator: " ").map(String.init))

let module: (Target) -> Target = { source in
    prebuilt.contains(source.name)
        ? .binaryTarget(name: source.name, path: ".xcframework-build/\(source.name).xcframework")
        : source
}
// A product made only of a prebuilt framework cannot ask for a linkage type.
let libraryTypeFor: (String) -> Product.Library.LibraryType? = { module in
    prebuilt.contains(module) ? nil : libraryType
}

let remoteLibrary: Target.Dependency = .product(name: "PVRemoteLibrary", package: "PVRemoteLibrary")
let systems: Target.Dependency = .product(name: "PVSystems", package: "PVSystems")

let sourceTargets: [Target] = [
    // ZIPFoundation is an `internal import`: it is linked inside ContinuityKit's framework
    // and stays out of its Swift interface, so a release needs no ZIPFoundation package.
    module(.target(
        name: "ContinuityKit",
        dependencies: [
            .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            .product(name: "SRP", package: "swift-srp"),
            .product(name: "X509", package: "swift-certificates")
        ]
    )),
    module(.target(
        name: "ContinuityKitTesting",
        dependencies: ["ContinuityKit"]
    )),
    // A nearby peer as one more source in the shared PVRemoteLibrary browser.
    module(.target(
        name: "ContinuityRemoteLibrary",
        dependencies: ["ContinuityKit", remoteLibrary, systems]
    ))
] + (buildingRelease ? [] : [
    .testTarget(
        name: "ContinuityKitTests",
        dependencies: ["ContinuityKit", "ContinuityKitTesting"]
    ),
    .testTarget(
        name: "ContinuityRemoteLibraryTests",
        dependencies: ["ContinuityRemoteLibrary", "ContinuityKit", remoteLibrary, systems]
    )
])

let binaryTargets: [Target] = binaryRelease.map { release in
    release.checksums.sorted { $0.key < $1.key }.map { module, checksum in
        .binaryTarget(
            name: module,
            url: "https://github.com/Provenance-Emu/ContinuityKit/releases/download/\(release.version)/\(module).xcframework.zip",
            checksum: checksum
        )
    } + [
        // A binary target cannot declare dependencies: this carries the packages the
        // prebuilt ContinuityRemoteLibrary framework links against.
        .target(name: "ContinuityRemoteLibraryDependencies", dependencies: [remoteLibrary, systems],
                path: "Sources/RemoteLibraryBinaryDependencies")
    ]
} ?? []

let package = Package(
    name: "ContinuityKit",
    platforms: [
        // 2.0 follows PVRemoteLibrary and PVSystems, which need iOS and tvOS 17.
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .macOS(.v14),
        .macCatalyst(.v17),
        .visionOS(.v1)
    ],
    // Product names are the same in both modes, so consumers never change.
    products: buildFromSource ? [
        .library(name: "ContinuityKit", type: libraryTypeFor("ContinuityKit"), targets: ["ContinuityKit"]),
        .library(name: "ContinuityKitTesting", type: libraryTypeFor("ContinuityKitTesting"), targets: ["ContinuityKitTesting"]),
        .library(name: "ContinuityRemoteLibrary", type: libraryTypeFor("ContinuityRemoteLibrary"),
                 targets: ["ContinuityRemoteLibrary"])
    ] : [
        .library(name: "ContinuityKit", targets: ["ContinuityKit"]),
        .library(name: "ContinuityKitTesting", targets: ["ContinuityKitTesting", "ContinuityKit"]),
        .library(name: "ContinuityRemoteLibrary",
                 targets: ["ContinuityRemoteLibrary", "ContinuityKit", "ContinuityRemoteLibraryDependencies"])
    ],
    dependencies: [
        // Versioned releases with prebuilt frameworks, needed in both modes.
        .package(url: "https://github.com/Provenance-Emu/PVRemoteLibrary.git", from: "0.3.5"),
        .package(url: "https://github.com/Provenance-Emu/PVSystems.git", from: "1.0.4")
    ] + (buildFromSource ? [
        // .iflypkg archives (share-sheet / AirDrop transport). Same pin as the app.
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", .upToNextMajor(from: "0.9.20")),
        .package(url: "https://github.com/adam-fowler/swift-srp.git", exact: "2.4.1"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.10.0")
    ] : []),
    targets: buildFromSource ? sourceTargets : binaryTargets,
    swiftLanguageModes: [.v6]
)
