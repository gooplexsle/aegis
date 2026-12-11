// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PetX",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "PetX", targets: ["PetX"])
    ],
    targets: [
        .target(name: "PetCore"),
        .target(name: "PetUI", dependencies: ["PetCore"]),
        .executableTarget(name: "PetX", dependencies: ["PetCore", "PetUI"]),
        .testTarget(name: "PetCoreTests", dependencies: ["PetCore"]),
        .testTarget(name: "PetUITests", dependencies: ["PetUI"])
    ]
)
