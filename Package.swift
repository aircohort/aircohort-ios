// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "AirCohort",
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [
    .library(name: "AirCohort", targets: ["AirCohort"]),
  ],
  targets: [
    .target(name: "AirCohort", resources: [.copy("PrivacyInfo.xcprivacy")]),
    .testTarget(name: "AirCohortTests", dependencies: ["AirCohort"]),
  ]
)
