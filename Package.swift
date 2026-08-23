// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Cadence",
    // macOS is here for the tests, not for a product: HealthKit and CMPedometer
    // are iOS-only, so the sensors are compiled out there and the part worth
    // testing — the model, the tuning and the tempo mapping — is platform-neutral
    // on purpose.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "Cadence", targets: ["Cadence"]),
    ],
    targets: [
        .target(name: "Cadence"),
        .testTarget(name: "CadenceTests", dependencies: ["Cadence"]),
    ]
)
