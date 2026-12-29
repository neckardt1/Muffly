// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LightingPAKE",
    products: [.library(name: "LightingPAKE", targets: ["LightingPAKE"])],
    targets: [
        .target(name: "LightingPAKE", cxxSettings: [
            // Argon2id needs a release-speed implementation in Debug builds too.
            .unsafeFlags(["-O2"], .when(configuration: .debug))
        ])
    ],
    cxxLanguageStandard: .cxx20
)
