// swift-tools-version: 6.0

import PackageDescription

/// Gracia's Gaussian-splat SDK for Apple platforms (v1).
///
/// Three libraries stacked on the C SDK, plus a macOS demo app:
///
///   GraciaSDK         C bindings, Metal wiring, scenes, camera, playback   Metal · simd · Foundation
///   GraciaView        macOS and iOS MTKView that plays scenes              AppKit/UIKit · MetalKit
///   GraciaRealityKit  RealityKit bridge and depth compositor               RealityKit · Metal · simd
///   mac-viewer        the macOS demo app: window, menu, HUD, CLI
///
/// `GraciaSDK` depends on no UI framework and runs on macOS, iOS, and visionOS.
let package = Package(
    name: "gracia-sdk",
    platforms: [.macOS(.v14), .iOS("16.4"), .visionOS("26.0")],
    products: [
        .library(name: "GraciaSDK", targets: ["GraciaSDK"]),
        .library(name: "GraciaView", targets: ["GraciaView"]),
        .library(name: "GraciaRealityKit", targets: ["GraciaRealityKit"]),
        .executable(name: "mac-viewer", targets: ["MacViewer"]),
    ],
    targets: [
        // SwiftPM unpacks the zip itself, so the framework needs no separate install step.
        .binaryTarget(name: "gracia_sdk", path: "gracia_sdk.xcframework.zip"),

        // Everything C-facing: handles, matrix conventions, scenes, camera, playback, Metal wiring.
        .target(name: "GraciaSDK", dependencies: ["gracia_sdk"]),

        // Cross-platform macOS and iOS MTKView layer.
        .target(name: "GraciaView", dependencies: ["GraciaSDK"]),

        // RealityKit integration: direct splat-pass depth compositing and ARView post-process.
        .target(name: "GraciaRealityKit", dependencies: ["GraciaSDK"]),

        // The macOS demo viewer: a window, a menu, a HUD and a CLI around `SplatsSceneView`.
        .executableTarget(name: "MacViewer", dependencies: ["GraciaView"]),

        .testTarget(name: "GraciaSDKTests", dependencies: ["GraciaSDK"]),
        .testTarget(name: "GraciaRealityKitTests", dependencies: ["GraciaRealityKit", "GraciaSDK"]),
        .testTarget(name: "GraciaViewTests", dependencies: ["GraciaView"]),
    ],
    swiftLanguageModes: [.v6]
)
