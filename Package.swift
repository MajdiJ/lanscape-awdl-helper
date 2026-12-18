// swift-tools-version:5.10
// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import PackageDescription

let package = Package(
    name: "lanscape-awdl-helper",
    platforms: [.macOS(.v13)],  // SMAppService
    products: [
        .library(name: "AWDLKit", targets: ["AWDLKit"]),
        .executable(name: "awdl-helper", targets: ["awdl-helper"]),
        .executable(name: "awdlctl", targets: ["awdlctl"]),
    ],
    targets: [
        // The XPC protocol and the code-signing requirements (as text), shared by the app side and the
        // helper. Nothing else, so the helper stays tiny.
        .target(name: "AWDLHelperProtocol"),
        // For apps: watching AWDL (no privileges), the smart / always-off policy, and the helper client.
        .target(name: "AWDLKit", dependencies: ["AWDLHelperProtocol"]),
        // The root helper (a launchd daemon registered with SMAppService). Only turns awdl0 down or up.
        .executableTarget(name: "awdl-helper", dependencies: ["AWDLHelperProtocol"]),
        // A small command-line app: an example of embedding AWDLKit, and the test bed.
        .executableTarget(name: "awdlctl", dependencies: ["AWDLKit"]),
        // Checks for the policy and the in-use rule (the Command Line Tools have no XCTest).
        .executableTarget(name: "awdlkit-selftest", dependencies: ["AWDLKit", "AWDLHelperProtocol"]),
    ]
)
