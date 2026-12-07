// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MacXInput",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "MacXInputCore", targets: ["MacXInputCore"]),
    .library(name: "MacXInputUSB", targets: ["MacXInputUSB"]),
    .executable(name: "macxinput", targets: ["MacXInputCLI"]),
    .executable(name: "MacXInputApp", targets: ["MacXInputApp"]),
  ],
  targets: [
    .target(
      name: "MacXInputCore",
      path: "Sources/MacXInputCore"
    ),
    .target(
      name: "MacXInputUSB",
      dependencies: ["MacXInputCore"],
      path: "Sources/MacXInputUSB",
      linkerSettings: [
        .linkedFramework("CoreGraphics"),
        .linkedFramework("GameController"),
        .linkedFramework("IOKit"),
        .linkedFramework("IOUSBHost"),
      ]
    ),
    .executableTarget(
      name: "MacXInputCLI",
      dependencies: ["MacXInputCore", "MacXInputUSB"],
      path: "Sources/MacXInputCLI"
    ),
    .executableTarget(
      name: "MacXInputApp",
      dependencies: ["MacXInputCore", "MacXInputUSB"],
      path: "Sources/MacXInputApp",
      linkerSettings: [
        .linkedFramework("AppKit"),
        .linkedFramework("ApplicationServices"),
      ]
    ),
    .testTarget(
      name: "MacXInputCoreTests",
      dependencies: ["MacXInputCore", "MacXInputUSB"],
      path: "Tests/MacXInputCoreTests"
    ),
  ]
)
