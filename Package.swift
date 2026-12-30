// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

// Each part of CI's swift-test job builds only the test targets it runs. bin/lib/swift-testing.sh sets the
// variable for a part.
let testTargets = Context.environment["SB_TEST_TARGETS"] ?? ""

// The test targets of CI's last part. The part before it runs the other unit test targets. Four of the seven targets
// that test only SwitchboardCore are here so that the two jobs take about the same time. bin/lib/shard-plan names those
// four too.
let lastPartTests = [
  "SwitchboardAppTests", "MacOnlyTests", "SwitchboardAgentTests", "SwitchboardDataTests", "SwitchboardForgeTests",
  "SwitchboardWaitsTests",
]

// The tests of SwitchboardCore, split because Swift writes a target's whole module file after each edit to one of its
// files. SwitchboardCoreTests holds the tests that fit none of these. No suite's name may be part of a name here, or
// `--filter` with that suite would match the whole target.
let coreTestTargets: [Target] = [
  "SwitchboardAgentTests", "SwitchboardDataTests", "SwitchboardForgeTests", "SwitchboardInboxTests",
  "SwitchboardNeedsYouTests", "SwitchboardWaitsTests",
].map {
  .testTarget(name: $0, dependencies: ["SwitchboardCore", "SwitchboardTestSupport"], swiftSettings: swift5)
}

// Imports IntegrationSupport into every file of the target with @testable, so its helpers need no `public` and the tests
// need no import. A re-export can't do that, because it passes on only public names.
let importsIntegrationSupport: [SwiftSetting] =
  swift5 + [.unsafeFlags(["-Xfrontend", "-testable-import-module", "-Xfrontend", "IntegrationSupport"])]

let package = Package(
  name: "Switchboard",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "sbd", targets: ["sbd"]),
    .executable(name: "sb", targets: ["sb"]),
    .executable(name: "Switchboard", targets: ["SwitchboardApp"]),
  ],
  dependencies: [
    .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.1"),
    .package(url: "https://github.com/swiftlang/swift-cmark.git", from: "0.9.0"),
  ],
  targets: [
    .target(
      name: "SwitchboardCore",
      dependencies: [
        .product(name: "cmark-gfm", package: "swift-cmark"),
        .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
      ],
      swiftSettings: swift5),
    .target(name: "SwitchboardService", dependencies: ["SwitchboardCore"], swiftSettings: swift5),
    .executableTarget(name: "sbd", dependencies: ["SwitchboardService"], swiftSettings: swift5),
    .executableTarget(name: "sb", dependencies: ["SwitchboardCore"], swiftSettings: swift5),
    .executableTarget(
      name: "SwitchboardApp",
      dependencies: ["SwitchboardCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
      swiftSettings: swift5),
    // Uses `@testable import`, so a release build of every target fails. Build products by name in release mode.
    .target(
      name: "SwitchboardTestSupport", dependencies: ["SwitchboardCore"], path: "Tests/SwitchboardTestSupport",
      swiftSettings: swift5),
    // The private homes of SwitchboardServiceTests and IntegrationSupport.
    .target(name: "TestHomes", dependencies: ["SwitchboardCore"], path: "Tests/TestHomes", swiftSettings: swift5),
    // The private sbd, the fakes, and the helpers that IntegrationTests and MacOnlyTests share.
    .target(
      name: "IntegrationSupport", dependencies: ["SwitchboardCore", "SwitchboardService", "TestHomes"],
      path: "Tests/IntegrationSupport", swiftSettings: swift5),
    .testTarget(
      name: "SwitchboardCoreTests", dependencies: ["SwitchboardCore", "SwitchboardTestSupport"], exclude: ["Fixtures"],
      swiftSettings: swift5),
  ] + coreTestTargets + [
    .testTarget(
      name: "SwitchboardServiceTests",
      dependencies: ["SwitchboardService", "SwitchboardCore", "SwitchboardTestSupport", "TestHomes"],
      swiftSettings: swift5),
    .testTarget(
      name: "SwitchboardAppTests", dependencies: ["SwitchboardApp", "SwitchboardCore", "SwitchboardTestSupport"],
      swiftSettings: swift5),
    .testTarget(
      name: "IntegrationTests",
      dependencies: ["IntegrationSupport", "SwitchboardCore", "SwitchboardService", "TestHomes", "sbd", "sb"],
      exclude: ["Fixtures"], swiftSettings: importsIntegrationSupport),
    // The tests that need macOS: its sandbox, its signed-code checks, its frameworks, or the Mac tools that bin/ runs.
    // They stay out of IntegrationTests, which also compiles on Linux.
    .testTarget(
      name: "MacOnlyTests",
      dependencies: ["IntegrationSupport", "SwitchboardCore", "SwitchboardService", "sbd", "sb"],
      swiftSettings: importsIntegrationSupport),
  ]
)

switch testTargets {
case "": break
case "integration": package.targets.removeAll { $0.type == .test && $0.name != "IntegrationTests" }
case "app":
  package.targets.removeAll { $0.type == .test && !lastPartTests.contains($0.name) }
case "core":
  let excluded = lastPartTests + ["IntegrationTests", "SwitchboardApp"]
  package.targets.removeAll { excluded.contains($0.name) }
  package.products.removeAll { $0.name == "Switchboard" }
default: fatalError("SB_TEST_TARGETS must be integration, core, app, or empty, not '\(testTargets)'")
}

// Linux builds only the sbd and sb products and the IntegrationTests target. Every target of macOS stays in the manifest
// there unless SB_TEST_TARGETS is integration, because CI reads the package on Linux to pick the macOS jobs
// (bin/lib/ci-jobs). The modules below stand in for Apple's modules of the same name. None may be named Darwin, because
// packages test canImport(Darwin).
#if os(Linux)
  package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"))
  package.targets += [
    .target(name: "os", path: "Sources/Linux/os", swiftSettings: swift5),
    .target(
      name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")],
      path: "Sources/Linux/CryptoKit", swiftSettings: swift5),
    .target(name: "CLinux", path: "Sources/Linux/CLinux"),
    .systemLibrary(name: "SQLite3", path: "Sources/Linux/SQLite3", providers: [.apt(["libsqlite3-dev"])]),
  ]
  // --build-tests builds every target, and the app can't build on Linux.
  if testTargets == "integration" {
    package.products.removeAll { $0.name == "Switchboard" }
    package.targets.removeAll { ["SwitchboardApp", "SwitchboardTestSupport"].contains($0.name) }
  }
  let ported = ["SwitchboardCore", "SwitchboardService", "TestHomes", "IntegrationSupport", "IntegrationTests"]
  for target in package.targets where ported.contains(target.name) {
    target.dependencies += ["os", "CryptoKit", "CLinux", "SQLite3"]
  }
#endif
